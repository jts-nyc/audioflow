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

  static func measure(
    _ a: [Float], _ b: [Float], rate: Int, first: Int,
    count: Int, radius: Int, expected: Int = 0
  ) throws -> Match {
    let scores = try curve(
      a, b, rate: rate, first: first, count: count, radius: radius, expected: expected)
    let peak = scores.indices.max { abs(scores[$0]) < abs(scores[$1]) }!
    let atLimit = peak == 0 || peak == scores.count - 1
    let v = scores[peak]
    var delta = 0.0
    if !atLimit {
      let l = scores[peak - 1]
      let r = scores[peak + 1]
      let second = l - 2 * v + r
      if abs(second) > 1e-12 { delta = min(0.5, max(-0.5, 0.5 * (l - r) / second)) }
    }
    let margin = max(3, rate / 6000)
    var other = 0.0
    for i in scores.indices where abs(i - peak) > margin { other = max(other, abs(scores[i])) }
    return Match(
      seconds: Double(first) / Double(rate), lag: Double(peak - radius + expected) + delta,
      coefficient: v, competitor: other, atLimit: atLimit)
  }
}
