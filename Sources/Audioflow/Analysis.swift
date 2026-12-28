import Accelerate
import Foundation

private struct Filter {
  let b0, b1, b2, a1, a2: Double
  var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
  mutating func next(_ v: Double) -> Double {
    let y = b0 * v + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
    x2 = x1
    x1 = v
    y2 = y1
    y1 = y
    return y
  }
}

struct Analysis {
  var channels = [JSON]()
  let lufs: Double?
  let rms: Double
  let correlation: Double?
  let peak: Double
  let peakTime: Double
  let shortWindowRange: Double?
  let spectrum: JSON

  static func db(_ linear: Double) -> Double { 20 * log10(max(linear, 1e-8)) }

  // ITU-R BS.1770 mono/stereo K weighting at 48 kHz, 400 ms blocks, 75% overlap.
  // A short excerpt's gated loudness does not describe the entire programme.
  static func loudness(_ clip: Clip) throws -> Double? {
    guard clip.duration >= 0.4 else { return nil }
    let src = try clip.converted(to: 48000)
    var bins = [Double](repeating: 0, count: src.frames / 4800)
    guard bins.count >= 4 else { return nil }
    for c in 0..<src.channels {
      var shelf = Filter(
        b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
        a1: -1.69065929318241, a2: 0.73248077421585)
      var high = Filter(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
      for i in 0..<(bins.count * 4800) {
        let v = high.next(shelf.next(Double(src.samples[i * src.channels + c])))
        bins[i / 4800] += v * v
      }
    }
    let absolute = pow(10.0, (-70 + 0.691) / 10)
    var energies = [Double]()
    for i in 3..<bins.count {
      let e = bins[(i - 3)...i].reduce(0, +) / 19200
      if e > absolute { energies.append(e) }
    }
    guard !energies.isEmpty else { return nil }
    let threshold = energies.reduce(0, +) / Double(energies.count) * 0.1
    let retained = energies.filter { $0 > threshold }
    return -0.691 + 10 * log10(retained.reduce(0, +) / Double(retained.count))
  }

  init(_ src: Clip) throws {
    var sums = [Double](repeating: 0, count: src.channels)
    var maxima = sums
    var energy = sums
    var full = [Int](repeating: 0, count: src.channels)
    var cross = 0.0
    var maxSample = 0.0
    var peakFrame = 0
    var window = 0.0
    var levels = [Double]()
    let hop = max(1, src.rate / 10)
    for i in 0..<src.frames {
      let base = i * src.channels
      for c in 0..<src.channels {
        let v = Double(src.samples[base + c])
        sums[c] += v
        energy[c] += v * v
        window += v * v
        maxima[c] = max(maxima[c], abs(v))
        if abs(v) > maxSample {
          maxSample = abs(v)
          peakFrame = i
        }
        if abs(v) >= 1 { full[c] += 1 }
      }
      if src.channels == 2 { cross += Double(src.samples[base]) * Double(src.samples[base + 1]) }
      if (i + 1) % hop == 0 {
        levels.append(Self.db(sqrt(window / Double(hop * src.channels))))
        window = 0
      }
    }
    let n = Double(src.frames)
    peak = maxSample
    peakTime = Double(peakFrame) / Double(src.rate)
    rms = sqrt(energy.reduce(0, +) / Double(src.samples.count))
    lufs = try Self.loudness(src)
    for c in 0..<src.channels {
      let mean = sums[c] / n
      let r = sqrt(energy[c] / n)
      channels.append([
        "peakDBFS": Self.db(maxima[c]), "rmsDBFS": Self.db(r),
        "fullScaleSamples": full[c], "dcOffset": mean, "silent": maxima[c] < 0.00001,
      ])
    }
    var coefficient: Double?
    if src.channels == 2 {
      let covariance = cross - sums[0] * sums[1] / n
      let left = energy[0] - sums[0] * sums[0] / n
      let right = energy[1] - sums[1] * sums[1] / n
      if left > 1e-12 && right > 1e-12 {
        coefficient = max(-1, min(1, covariance / sqrt(left * right)))
      }
    }
    correlation = coefficient
    levels.sort()
    let last = levels.count - 1
    shortWindowRange =
      last > 0 ? levels[(last * 95 + 50) / 100] - levels[(last * 5 + 50) / 100] : nil
    spectrum = try Self.analyzeSpectrum(src)
  }

  var result: JSON {
    var data: JSON = [
      "channels": channels, "samplePeakDBFS": Self.db(peak), "peakAtSeconds": peakTime,
      "rmsDBFS": Self.db(rms), "spectrum": spectrum, "floorDBFS": -160,
    ]
    if rms > 0 { data["crestDB"] = Self.db(peak / rms) }
    if let lufs { data["integratedLUFS"] = lufs }
    if let correlation { data["stereoCorrelation"] = correlation }
    if let shortWindowRange { data["rmsRange100msP95P05DB"] = shortWindowRange }
    return data
  }

  // Average channel powers, never summed waveforms: an inverted channel still
  // contributes its spectrum. Bounded sampling keeps analysis out of the HAL path.
  static func analyzeSpectrum(_ src: Clip) throws -> JSON {
    let power = min(15, Int(log2(Double(src.frames))))
    guard power >= 4,
      let fft = vDSP.FFT(log2n: vDSP_Length(power), radix: .radix2, ofType: DSPSplitComplex.self)
    else { throw Failure("Audio is too short for a spectrum.") }
    let size = 1 << power
    let half = size / 2
    var powers = [Double](repeating: 0, count: half)
    let count = min(64, 1 + (src.frames - size) / half)
    let window = [Float](unsafeUninitializedCapacity: size) { ptr, initialized in
      vDSP_hann_window(ptr.baseAddress!, vDSP_Length(size), Int32(vDSP_HANN_NORM))
      initialized = size
    }
    var even = [Float](repeating: 0, count: half)
    var odd = even
    var real = even
    var imag = even
    for b in 0..<count {
      let start = count == 1 ? 0 : (src.frames - size) * b / (count - 1)
      for c in 0..<src.channels {
        for i in 0..<half {
          let index = (start + 2 * i) * src.channels + c
          even[i] = window[2 * i] * src.samples[index]
          odd[i] = window[2 * i + 1] * src.samples[index + src.channels]
        }
        even.withUnsafeMutableBufferPointer { p in
          odd.withUnsafeMutableBufferPointer { q in
            real.withUnsafeMutableBufferPointer { r in
              imag.withUnsafeMutableBufferPointer { s in
                let input = DSPSplitComplex(realp: p.baseAddress!, imagp: q.baseAddress!)
                var output = DSPSplitComplex(realp: r.baseAddress!, imagp: s.baseAddress!)
                fft.forward(input: input, output: &output)
              }
            }
          }
        }
        for i in 1..<half {
          powers[i] += Double(real[i]) * Double(real[i]) + Double(imag[i]) * Double(imag[i])
        }
      }
    }
    let binHz = Double(src.rate) / Double(size)
    let sum = powers.reduce(0, +)
    let ranges = [0, 80, 250, 2000, 6000, src.rate / 2].filter { $0 <= src.rate / 2 }
    var bands = [JSON]()
    for (lo, hi) in zip(ranges, ranges.dropFirst()) where hi > lo {
      let first = Int(ceil(Double(lo) / binHz))
      let last = min(half, Int(ceil(Double(hi) / binHz)))
      let part = powers[first..<last].reduce(0, +)
      bands.append(["fromHz": lo, "toHz": hi, "fraction": sum > 0 ? part / sum : 0])
    }
    var peaks = [Int]()
    for i in 1..<(half - 1)
    where powers[i] > sum * 1e-5 && powers[i] > powers[i - 1] && powers[i] >= powers[i + 1] {
      peaks.append(i)
    }
    let freqs = peaks.sorted { powers[$0] > powers[$1] }.prefix(5).map { Double($0) * binHz }
    return ["binHz": binHz, "windows": count, "dominantHz": freqs, "bands": bands]
  }

  static func match(_ a: Clip, _ b: Clip) throws -> (gains: [Double], method: String) {
    try match(Analysis(a), Analysis(b))
  }

  static func match(_ x: Analysis, _ y: Analysis, allowNull: Bool = false) throws -> (
    gains: [Double], method: String
  ) {
    guard x.rms > 1e-7, y.rms > 1e-7 else {
      guard allowNull else { throw Failure("Cannot level-match silent audio.") }
      // A null cannot be level-matched without muting the audible side.
      let gain = min(1, 0.98 / max(x.peak, y.peak, 1e-7))
      return ([gain, gain], "Common gain • one side cancels")
    }
    let useLU = x.lufs != nil && y.lufs != nil
    let levels = useLU ? [x.lufs!, y.lufs!] : [db(x.rms), db(y.rms)]
    let gains = levels.map { pow(10.0, (min(levels[0], levels[1]) - $0) / 20) }
    let factor = min(1, 0.98 / max(x.peak * gains[0], y.peak * gains[1]))
    return (gains.map { $0 * factor }, useLU ? "gated LUFS" : "RMS")
  }
}
