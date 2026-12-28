import AVFoundation
import Accelerate
import Foundation

/// Offline only. Copy integer offsets exactly. Other positions use a
/// Blackman-windowed sinc filter with one phase shared by all channels.
struct SampleProjection {
  private let phases = 1024
  let radius: Int
  private let weights: [Float]

  init(step: Double, first: Double) throws {
    guard (0.04...25).contains(step), first.isFinite, abs(first) < 1e12
    else { throw Failure("Unsupported clock ratio or start position.") }
    if abs(first.rounded() - first) < 0.000001 && step == 1 {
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
  var end: Double { start + Double(file.length) / measuredRate }

  init(
    _ url: URL, start: Double = 0, rate measured: Double? = nil, advance: Double = 0,
    invert: Bool = false
  ) throws {
    self.url = url
    file = try AVAudioFile(forReading: url)
    rate = file.processingFormat.sampleRate
    channels = Int(file.processingFormat.channelCount)
    measuredRate = measured ?? rate
    self.start = start - advance / measuredRate
    self.invert = invert
    guard (1...8).contains(channels), (8000...192000).contains(rate), file.length > 0,
      file.length < 4_200_000_000, abs(measuredRate / rate - 1) < 0.01,
      self.start.isFinite, abs(self.start) <= 86400
    else { throw Failure("Choose audio with 1–8 channels and a valid sample clock.") }
  }

  func render(to target: URL, from time: Double, frames: Int, outputRate: Double, clockRate: Double)
    throws
  {
    guard frames > 0, frames <= 1_040_000_000 / channels else {
      throw Failure("No usable overlap, or the export exceeds the WAV size limit.")
    }
    let step = measuredRate / clockRate
    let first = max(0, (time - start) * measuredRate)
    let kernel = try SampleProjection(step: step, first: first)
    let margin = kernel.radius + 1
    let writer = try Writer(url: target, rate: outputRate, channels: channels)
    defer { writer.close() }
    let page = 8192
    let capacity = Int(ceil(Double(page) * step)) + 2 * margin + 4
    guard
      let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(capacity)),
      let data = pcm.floatChannelData
    else { throw Failure("Cannot allocate a sync buffer.") }
    var block = [Float](repeating: 0, count: page * channels)
    var padded = [Float](repeating: 0, count: capacity)
    for index in stride(from: 0, to: frames, by: page) {
      try Task.checkCancellation()
      let count = min(page, frames - index)
      let pos = first + Double(index) * step
      let left = Int(floor(pos)) - margin
      let right = Int(ceil(pos + Double(count - 1) * step)) + margin + 1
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
          let start = Int(pos.rounded()) - lo
          guard start >= 0, start + count <= hi - lo else {
            throw Failure("Incomplete trim boundary.")
          }
          for j in 0..<count { block[j * channels + c] = data[c][start + j] }
        } else {
          padded.withUnsafeMutableBufferPointer { buf in
            buf.update(repeating: 0)
            (buf.baseAddress! + (lo - left)).update(from: data[c], count: hi - lo)
            for j in 0..<count {
              let x = pos - Double(left) + Double(j) * step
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
