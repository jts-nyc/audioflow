import AVFoundation
import Accelerate
import Foundation

/// Offline only. Copy integer offsets exactly. Other positions use a
/// Blackman-windowed sinc filter with one phase shared by all channels.
struct SampleProjection {
  private let phases = 1024
  let radius: Int
  private let weights: [Float]

  init(step: Double, first: Double, forceSinc: Bool = false) throws {
    guard (0.04...25).contains(step), first.isFinite, abs(first) < 1e12
    else { throw Failure("Unsupported clock ratio or start position.") }
    if !forceSinc && abs(first.rounded() - first) < 0.000001 && step == 1 {
      radius = 0
      weights = []
      return
    }
    let width = Int(ceil(32 * max(step, 1)))
    let cutoff = min(1.0, 1 / step)
    radius = width
    var table = [Float]()
    table.reserveCapacity((phases + 1) * width * 2)
    for phase in 0...phases {
      let f = Double(phase) / Double(phases)
      var row = [Double]()
      for tap in (1 - width)...width {
        let t = Double(tap) - f
        let angle = Double.pi * t
        let x = angle / Double(width)
        let w = 0.42 + 0.5 * cos(x) + 0.08 * cos(2 * x)
        row.append(t == 0 ? cutoff : w * sin(angle * cutoff) / angle)
      }
      let sum = row.reduce(0, +)
      table.append(contentsOf: row.map { Float($0 / sum) })
    }
    weights = table
  }

  // Supply radius guard samples on both sides for every fractional read.
  func sample(_ source: UnsafePointer<Float>, at point: Double) -> Float {
    if radius == 0 { return source[Int(point.rounded())] }
    let center = Int(floor(point))
    let phase = Int(((point - Double(center)) * Double(phases)).rounded())
    return weights.withUnsafeBufferPointer { taps in
      var out: Float = 0
      let coefficients = taps.baseAddress! + phase * 2 * radius
      vDSP_dotpr(source + center + 1 - radius, 1, coefficients, 1, &out, vDSP_Length(radius * 2))
      return out
    }
  }
}

struct PlacedAudio {
  let url: URL
  let file: AVAudioFile
  let rate: Double
  let channels: Int
  let start: Double
  let measuredRate: Double
  let invert: Bool
  let clockMap: ClockMap?
  let mapFrameOffset: Double
  private let mappedEndHost: Double?
  var end: Double {
    if let mappedEndHost { return mappedEndHost }
    if let clockMap {
      let endOnMap = Double(file.length) - mapFrameOffset
      if endOnMap <= 0 { return start }
      if endOnMap <= Double(clockMap.totalFrames) {
        return clockMap.hostSeconds(atFrame: endOnMap)
      }
      let extra = endOnMap - Double(clockMap.totalFrames)
      return clockMap.endHostSeconds + extra / measuredRate
    }
    return start + Double(file.length) / measuredRate
  }

  init(
    _ url: URL, start: Double = 0, rate measured: Double? = nil, advance: Double = 0,
    invert: Bool = false, clockMap: ClockMap? = nil, ownBounds: (start: Double, end: Double)? = nil
  ) throws {
    self.url = url
    file = try AVAudioFile(forReading: url)
    rate = file.processingFormat.sampleRate
    channels = Int(file.processingFormat.channelCount)
    measuredRate = measured ?? rate
    self.clockMap = clockMap
    self.mapFrameOffset = advance
    if let clockMap {
      let startOnMap = -advance
      let computedStart: Double
      if startOnMap >= 0 && startOnMap <= Double(clockMap.totalFrames) {
        computedStart = clockMap.hostSeconds(atFrame: startOnMap)
      } else {
        computedStart = clockMap.startHostSeconds + startOnMap / measuredRate
      }
      let endOnMap = Double(file.length) - advance
      let computedEnd: Double
      if endOnMap >= 0 && endOnMap <= Double(clockMap.totalFrames) {
        computedEnd = clockMap.hostSeconds(atFrame: endOnMap)
      } else {
        computedEnd = clockMap.endHostSeconds + (endOnMap - Double(clockMap.totalFrames)) / measuredRate
      }
      if let ownBounds {
        self.start = max(computedStart, ownBounds.start)
        self.mappedEndHost = min(computedEnd, ownBounds.end)
      } else {
        self.start = computedStart
        self.mappedEndHost = computedEnd
      }
    } else {
      self.start = start - advance / measuredRate
      self.mappedEndHost = nil
    }
    self.invert = invert
    guard (1...8).contains(channels), (8000...192000).contains(rate), file.length > 0,
      abs(measuredRate / rate - 1) < 0.01,
      self.start.isFinite, abs(self.start) <= 86400
    else { throw Failure("Choose audio with 1–8 channels and a valid sample clock.") }
  }

  func render(
    to target: URL, from time: Double, frames: Int, outputRate: Double, clockRate: Double,
    referenceMap: ClockMap? = nil
  ) throws {
    guard frames > 0 else {
      throw Failure("No usable overlap.")
    }
    let estimatedBytes = Int64(frames) * Int64(channels) * 4
    let useRF64 = estimatedBytes >= Writer.rf64ThresholdBytes
    let nonlinear = clockMap != nil || referenceMap != nil
    let step = measuredRate / clockRate
    let maxStep =
      nonlinear
      ? max(step, (clockMap?.maxDownsampleRatio ?? 1.0) * (rate / outputRate) * 1.002)
      : step
    let first: Double
    if let clockMap {
      first = max(0, clockMap.frame(atHostSeconds: time) + mapFrameOffset)
    } else {
      first = max(0, (time - start) * measuredRate)
    }
    let kernel = try SampleProjection(
      step: maxStep, first: first, forceSinc: nonlinear)
    let margin = kernel.radius + 1
    let writer = try Writer(url: target, rate: outputRate, channels: channels, rf64: useRF64)
    defer { writer.close() }
    let page = 8192
    let capacity = Int(ceil(Double(page) * maxStep)) + 2 * margin + 16
    guard
      let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(capacity)),
      let data = pcm.floatChannelData
    else { throw Failure("Cannot allocate a sync buffer.") }
    var block = [Float](repeating: 0, count: page * channels)
    var padded = [Float](repeating: 0, count: capacity)
    var positions = nonlinear ? [Double](repeating: 0, count: page) : []

    let refStartFrame = referenceMap?.frame(atHostSeconds: time) ?? 0
    for index in stride(from: 0, to: frames, by: page) {
      try Task.checkCancellation()
      let count = min(page, frames - index)
      let left: Int
      let right: Int
      var linearPos = 0.0
      if nonlinear {
        var minPos = Double.infinity
        var maxPos = -Double.infinity
        for j in 0..<count {
          let hostTime: Double
          if let referenceMap {
            hostTime = referenceMap.hostSeconds(atFrame: refStartFrame + Double(index + j))
          } else {
            hostTime = time + Double(index + j) / clockRate
          }
          let p: Double
          if let clockMap {
            p = clockMap.frame(atHostSeconds: hostTime) + mapFrameOffset
          } else {
            p = (hostTime - start) * measuredRate
          }
          positions[j] = p
          minPos = min(minPos, p)
          maxPos = max(maxPos, p)
        }
        left = Int(floor(minPos)) - margin
        right = Int(ceil(maxPos)) + margin + 1
      } else {
        linearPos = first + Double(index) * step
        left = Int(floor(linearPos)) - margin
        right = Int(ceil(linearPos + Double(count - 1) * step)) + margin + 1
      }
      let lo = max(0, left)
      let hi = min(Int(file.length), right)
      guard hi > lo, right - left <= capacity else {
        throw Failure("Audio ended before the aligned interval.")
      }
      if file.framePosition != AVAudioFramePosition(lo) {
        file.framePosition = AVAudioFramePosition(lo)
      }
      try file.read(into: pcm, frameCount: UInt32(hi - lo))
      guard pcm.frameLength == UInt32(hi - lo) else { throw Failure("Incomplete audio read.") }
      for c in 0..<channels {
        if kernel.radius == 0 {
          let startIdx = Int(linearPos.rounded()) - lo
          guard startIdx >= 0, startIdx + count <= hi - lo else {
            throw Failure("Incomplete trim boundary.")
          }
          for j in 0..<count { block[j * channels + c] = data[c][startIdx + j] }
        } else {
          padded.withUnsafeMutableBufferPointer { buf in
            buf.update(repeating: 0)
            (buf.baseAddress! + (lo - left)).update(from: data[c], count: hi - lo)
            for j in 0..<count {
              let x = (nonlinear ? positions[j] : linearPos + Double(j) * step) - Double(left)
              block[j * channels + c] = kernel.sample(buf.baseAddress!, at: x)
            }
          }
        }
      }
      if invert { for k in 0..<(count * channels) { block[k] = -block[k] } }
      guard block.prefix(count * channels).allSatisfy(\.isFinite) else {
        throw Failure("Non-finite audio in aligned copy.")
      }
      try writer.write(block.prefix(count * channels))
    }
  }
}
