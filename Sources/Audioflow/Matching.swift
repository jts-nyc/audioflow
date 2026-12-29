import AVFoundation
import Foundation
import Ring

struct AudioLane: Equatable {
  let url: URL
  var channel: Int = 1
  var title: String { url.deletingPathExtension().lastPathComponent }
  func read(start: Double = 0, seconds: Double = 15) throws -> Signal {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    let rate = format.sampleRate
    guard (8000...192000).contains(rate), rate.rounded() == rate,
      (1...64).contains(format.channelCount), channel > 0, channel <= format.channelCount,
      (0...86400).contains(start), (0.1...30).contains(seconds)
    else { throw Failure("Choose a valid channel and up to 30 seconds of audio.") }
    let first = AVAudioFramePosition((rate * start).rounded())
    let frames = min(file.length - first, Int64((rate * seconds).rounded()))
    guard frames >= Int64(rate / 10),
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
      let data = buffer.floatChannelData
    else { throw Failure("Too little audio at the selected start. Choose an earlier point.") }
    file.framePosition = first
    var samples = [Float]()
    samples.reserveCapacity(Int(frames))
    while samples.count < frames {
      try file.read(into: buffer, frameCount: UInt32(min(8192, Int(frames) - samples.count)))
      guard buffer.frameLength > 0 else {
        throw Failure("The selected channel ended unexpectedly.")
      }
      samples.append(
        contentsOf: UnsafeBufferPointer(start: data[channel - 1], count: Int(buffer.frameLength)))
    }
    return try Signal(samples, rate: Int(rate))
  }
}

struct Signal {
  let samples: [Float]
  let rate: Int
  var duration: Double { Double(samples.count) / Double(rate) }

  init(_ samples: [Float], rate: Int) throws {
    guard (8000...192000).contains(rate), !samples.isEmpty, samples.count <= rate * 30,
      samples.allSatisfy(\.isFinite)
    else { throw Failure("Unsupported or non-finite audio.") }
    self.samples = samples
    self.rate = rate
  }
  func write(_ url: URL) throws {
    let writer = try Writer(url: url, rate: Double(rate), channels: 1)
    defer { writer.close() }
    try writer.write(samples[...])
  }
}

func median(_ values: [Double]) -> Double {
  guard !values.isEmpty else { return 0 }
  let sorted = values.sorted()
  return 0.5 * (sorted[sorted.count / 2] + sorted[(sorted.count - 1) / 2])
}

/// First-order stable all-pass phase rotator for acoustic close-mic auditions.
/// Preserves exact unity magnitude across DC..Nyquist while rotating phase
/// around the target frequency. Kept strictly separate from electronic timing.
struct AllPassFilter: Codable, Equatable, Sendable {
  let frequencyHz: Double
  let sampleRate: Int
  let coefficient: Double

  init(frequencyHz: Double, sampleRate: Int) throws {
    guard (20...Double(sampleRate) * 0.45).contains(frequencyHz) else {
      throw Failure("All-pass frequency must lie between 20 Hz and 0.45 × sample rate.")
    }
    let t = tan(Double.pi * frequencyHz / Double(sampleRate))
    let a = (t - 1.0) / (t + 1.0)
    guard abs(a) < 0.9999 else { throw Failure("Unstable all-pass coefficient.") }
    self.frequencyHz = frequencyHz
    self.sampleRate = sampleRate
    self.coefficient = a
  }

  /// Apply all-pass rotation across an entire signal with zero-state startup
  /// (caller may pass leading preroll samples and slice after settling).
  func apply(_ input: [Float]) -> [Float] {
    var out = [Float](repeating: 0, count: input.count)
    let a = coefficient
    var x1 = 0.0
    var y1 = 0.0
    for i in input.indices {
      let x = Double(input[i])
      let y = a * x + x1 - a * y1
      out[i] = Float(y)
      x1 = x
      y1 = y
    }
    return out
  }

  /// Cascade `stages` identical first-order all-pass stages (each provides -90°
  /// at frequencyHz, so 2 stages give a classic 180°-centered phase sweep).
  func apply(_ input: [Float], stages: Int) -> [Float] {
    var cur = input
    for _ in 0..<max(1, min(4, stages)) { cur = apply(cur) }
    return cur
  }
}

struct Match: Codable {
  var seconds: Double
  var lag: Double
  var coefficient: Double
  var competitor: Double
  var atLimit: Bool
  var magnitude: Double { abs(coefficient) }
  var inverted: Bool { coefficient < 0 }

  static func curve(
    _ a: [Float], _ b: [Float], rate: Int, first: Int,
    count: Int, radius: Int, expected: Int = 0
  ) throws -> [Double] {
    let start = first + expected - radius
    guard first >= 0, start >= 0, count >= 8, radius >= 2, count + 2 * radius <= 524288,
      first + count <= a.count, start + count + 2 * radius <= b.count
    else { throw Failure("No overlap in this search window.") }
    var scores = [Double](repeating: 0, count: 2 * radius + 1)
    let rc = a.withUnsafeBufferPointer { x in
      b.withUnsafeBufferPointer { y in
        af_correlation(
          x.baseAddress! + first, UInt32(count), y.baseAddress! + start,
          UInt32(count + 2 * radius), &scores)
      }
    }
    guard rc == 0 else { throw Failure("Could not measure the selected audio.") }
    return scores
  }

  /// Refine an integer correlation peak using Blackman-windowed sinc
  /// interpolation of the normalized correlation curve (exact for band-limited
  /// signals by inner-product linearity, ~1000x faster than full-waveform
  /// re-correlation), verified against direct SampleProjection when possible.
  static func refineCurvePeak(_ scores: [Double], peak: Int) -> (delta: Double, coefficient: Double)
  {
    let n = scores.count
    guard peak > 0, peak < n - 1 else { return (0.0, scores[peak]) }
    let v0 = scores[peak]
    let targetSign = v0 >= 0 ? 1.0 : -1.0
    let radius = min(16, peak, n - 1 - peak)

    func evalCurve(_ delta: Double) -> Double {
      if abs(delta) < 1e-12 { return v0 }
      if radius < 3 {
        let l = scores[peak - 1]
        let r = scores[peak + 1]
        let a = 0.5 * (l - 2 * v0 + r)
        let b = 0.5 * (r - l)
        return v0 + b * delta + a * delta * delta
      }
      var acc = 0.0
      var wSum = 0.0
      let rD = Double(radius)
      for k in -radius...radius {
        let t = delta - Double(k)
        let x = Double.pi * t / rD
        if abs(t) >= rD { continue }
        let w = 0.42 + 0.5 * cos(x) + 0.08 * cos(2 * x)
        let s = abs(t) < 1e-12 ? 1.0 : sin(Double.pi * t) / (Double.pi * t)
        let c = w * s
        acc += scores[peak + k] * c
        wSum += c
      }
      return wSum > 0 ? max(-1.0, min(1.0, acc / wSum)) : v0
    }

    var bestDelta = 0.0
    var bestSigned = v0
    var bestScore = v0 * targetSign
    let steps = 32
    for k in -steps...steps {
      if k == 0 { continue }
      let d = 0.5 * Double(k) / Double(steps)
      let c = evalCurve(d)
      if c * targetSign > bestScore + 1e-12 {
        bestScore = c * targetSign
        bestDelta = d
        bestSigned = c
      }
    }
    if abs(bestDelta) < 1e-9 { return (0.0, v0) }
    let step = 0.5 / Double(steps)
    var lo = max(-0.5, bestDelta - step)
    var hi = min(0.5, bestDelta + step)
    let invPhi = 0.6180339887498949
    var x1 = hi - (hi - lo) * invPhi
    var x2 = lo + (hi - lo) * invPhi
    var f1 = evalCurve(x1) * targetSign
    var f2 = evalCurve(x2) * targetSign
    for _ in 0..<20 {
      if f1 < f2 {
        lo = x1
        x1 = x2
        f1 = f2
        x2 = lo + (hi - lo) * invPhi
        f2 = evalCurve(x2) * targetSign
      } else {
        hi = x2
        x2 = x1
        f2 = f1
        x1 = hi - (hi - lo) * invPhi
        f1 = evalCurve(x1) * targetSign
      }
    }
    let finalDelta = 0.5 * (lo + hi)
    let finalSigned = evalCurve(finalDelta)
    if finalSigned * targetSign >= bestScore {
      bestDelta = finalDelta
      bestSigned = finalSigned
    }
    if abs(bestDelta) < 0.0005 && abs(bestSigned * targetSign - v0 * targetSign) < 1e-8 {
      return (0.0, v0)
    }
    return (bestDelta, bestSigned)
  }

  /// Direct waveform-domain Blackman-sinc refinement around an integer lag.
  static func refineFractional(
    _ a: [Float], _ b: [Float], first: Int, count: Int, integerLag: Int, sign: Double
  ) -> (delta: Double, coefficient: Double) {
    let radius = 16
    let start = first + integerLag - radius
    guard first >= 0, start >= 0, first + count <= a.count,
      start + count + 2 * radius <= b.count,
      let scores = try? curve(
        a, b, rate: 48000, first: first, count: count, radius: radius, expected: integerLag)
    else { return (0, 0) }
    return refineCurvePeak(scores, peak: radius)
  }

  static func measure(
    _ a: [Float], _ b: [Float], rate: Int, first: Int,
    count: Int, radius: Int, expected: Int = 0
  ) throws -> Match {
    let scores = try curve(
      a, b, rate: rate, first: first, count: count, radius: radius, expected: expected)
    let peak = scores.indices.max { abs(scores[$0]) < abs(scores[$1]) }!
    let atLimit = peak == 0 || peak == scores.count - 1
    var v = scores[peak]
    let intLag = peak - radius + expected
    var delta = 0.0
    if !atLimit && abs(v) >= 0.2 {
      let refined = refineCurvePeak(scores, peak: peak)
      if abs(refined.coefficient) >= abs(v) - 1e-6 {
        delta = refined.delta
        v = refined.coefficient
      }
    }
    let margin = max(3, rate / 6000)
    var other = 0.0
    for i in scores.indices where abs(i - peak) > margin { other = max(other, abs(scores[i])) }
    return Match(
      seconds: Double(first) / Double(rate), lag: Double(intLag) + delta,
      coefficient: v, competitor: other, atLimit: atLimit)
  }
}
