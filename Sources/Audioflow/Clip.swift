import AVFoundation
import Foundation

/// Short, interleaved PCM. start is relative to the start of the session.
struct Clip {
  let rate: Int
  let channels: Int
  let start: Double
  let drops: UInt64
  var samples: [Float]
  var frames: Int { samples.count / channels }
  var duration: Double { Double(frames) / Double(rate) }
  var peak: Float { samples.reduce(0) { max($0, abs($1)) } }

  init(rate: Int, channels: Int, start: Double, drops: UInt64, samples: [Float]) throws {
    guard (8000...192000).contains(rate), (1...2).contains(channels),
      start.isFinite, start >= 0, !samples.isEmpty,
      samples.count <= 15 * rate * channels, samples.count % channels == 0,
      samples.allSatisfy({ $0.isFinite })
    else { throw Failure("Invalid or unsupported PCM excerpt.") }
    self.rate = rate
    self.channels = channels
    self.start = start
    self.drops = drops
    self.samples = samples
  }

  static func indices(_ channel: Int?, count: Int) throws -> [Int] {
    if let channel {
      guard channel > 0, channel <= count else {
        throw Failure("Channel is outside the selected track.")
      }
      return [channel - 1]
    }
    guard (1...2).contains(count) else {
      throw Failure("Select a single channel for tracks with more than two channels.")
    }
    return Array(0..<count)
  }

  static func read(track: Track, folder: URL, start: Double, seconds: Double, channel: Int?) throws
    -> Clip
  {
    let url = try track.original(in: folder)
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    let rate = format.sampleRate
    guard (8000...192000).contains(rate), (1...8).contains(format.channelCount),
      (0...7201).contains(start), (0.1...15).contains(seconds)
    else { throw Failure("Unsupported source or range.") }
    let selected = try indices(channel, count: Int(format.channelCount))
    let offset = Int64((start * rate).rounded())
    let count = Int64((seconds * rate).rounded())
    guard offset + count <= file.length else {
      throw Failure("Requested excerpt exceeds the track. Check status for its duration.")
    }
    file.framePosition = offset
    guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
      let data = pcm.floatChannelData
    else { throw Failure("Cannot decode the selected audio.") }
    var samples = [Float]()
    samples.reserveCapacity(Int(count) * selected.count)
    var remaining = Int(count)
    while remaining > 0 {
      try file.read(into: pcm, frameCount: UInt32(min(8192, remaining)))
      guard pcm.frameLength > 0 else { throw Failure("Recording ends before the requested time.") }
      for i in 0..<Int(pcm.frameLength) {
        for c in selected { samples.append(data[c][i]) }
      }
      remaining -= Int(pcm.frameLength)
    }
    return try Clip(
      rate: Int(rate), channels: selected.count, start: track.offset + start,
      drops: track.report.droppedFrames, samples: samples)
  }

  func converted(to hz: Int) throws -> Clip {
    if hz == rate { return self }
    let count = Int((duration * Double(hz)).rounded())
    guard
      let src = AVAudioFormat(
        standardFormatWithSampleRate: Double(rate), channels: UInt32(channels)),
      let dst = AVAudioFormat(standardFormatWithSampleRate: Double(hz), channels: UInt32(channels)),
      let input = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: UInt32(frames)),
      let output = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: UInt32(count + 512)),
      let converter = AVAudioConverter(from: src, to: dst),
      let x = input.floatChannelData, let y = output.floatChannelData
    else { throw Failure("Could not configure audio conversion.") }
    input.frameLength = UInt32(frames)
    for i in 0..<frames { for ch in 0..<channels { x[ch][i] = samples[i * channels + ch] } }
    var used = false
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, state in
      if used {
        state.pointee = .endOfStream
        return nil
      }
      used = true
      state.pointee = .haveData
      return input
    }
    if let error { throw error }
    guard status != .error, Int(output.frameLength) >= count - 1 else {
      throw Failure("Audio conversion was incomplete.")
    }
    var result = [Float](repeating: 0, count: count * channels)
    for i in 0..<min(count, Int(output.frameLength)) {
      for ch in 0..<channels { result[i * channels + ch] = y[ch][i] }
    }
    return try Clip(rate: hz, channels: channels, start: start, drops: drops, samples: result)
  }

  /// Downmix only on explicit request. Never collapse channels within a stereo pair.
  static func mix(_ tracks: [Clip]) throws -> Clip {
    guard let first = tracks.first else { throw Failure("No tracks in mix.") }
    let hz = min(48000, tracks.map(\.rate).max()!)
    var out = [Float](repeating: 0, count: Int((first.duration * Double(hz)).rounded()) * 2)
    for track in tracks {
      let clip = try track.converted(to: hz)
      guard abs(clip.frames - out.count / 2) <= 2 else { throw Failure("Clip lengths differ.") }
      for i in 0..<min(clip.frames, out.count / 2) {
        for ch in 0..<2 {
          out[2 * i + ch] +=
            clip.samples[i * clip.channels + ch % clip.channels] / Float(tracks.count)
        }
      }
    }
    return try Clip(
      rate: hz, channels: 2, start: first.start, drops: tracks.reduce(0) { $0 + $1.drops },
      samples: out)
  }

  func pcm16(gain: Double) -> Data {
    var data = Data(capacity: 44 + samples.count * 2)
    func tag(_ name: String) { data.append(contentsOf: name.utf8) }
    func word(_ value: Int) {
      var v = UInt16(value).littleEndian
      withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    func dword(_ value: Int) {
      var v = UInt32(value).littleEndian
      withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    tag("RIFF")
    dword(36 + samples.count * 2)
    tag("WAVE")
    tag("fmt ")
    dword(16)
    word(1)
    word(channels)
    dword(rate)
    dword(rate * 2 * channels)
    word(2 * channels)
    word(16)
    tag("data")
    dword(samples.count * 2)
    let pcm = samples.map { sample in
      Int16(max(-32768, min(32767, (Double(sample) * gain * 32768).rounded()))).littleEndian
    }
    pcm.withUnsafeBytes { data.append(contentsOf: $0) }
    return data
  }
}

extension Snapshot {
  var end: Double { offset + Double(blocks.reduce(0) { $0 + $1.count } / channels) / rate }

  func excerpt(start: Double, seconds: Double, channel: Int?) throws -> Clip {
    let indices = try Clip.indices(channel, count: channels)
    guard start.isFinite, start >= 0, abs(start) < 86400, (0.1...15.000001).contains(seconds) else {
      throw Failure("The requested time is not buffered.")
    }
    let first = Int(((start - offset) * rate).rounded())
    let n = Int((seconds * rate).rounded())
    let available = blocks.reduce(0) { $0 + $1.count } / channels
    guard first >= 0, first + n <= available else {
      throw Failure(
        "Outside retained history. Available session seconds: \(offset) through \(end).")
    }
    var result = [Float]()
    result.reserveCapacity(n * indices.count)
    var cursor = 0
    for block in blocks {
      let stop = cursor + block.count / channels
      let lo = max(first, cursor)
      let hi = min(first + n, stop)
      if lo < hi {
        for frame in lo..<hi {
          for c in indices {
            result.append(block[block.startIndex + (frame - cursor) * channels + c])
          }
        }
      }
      cursor = stop
      if cursor >= first + n { break }
    }
    return try Clip(
      rate: Int(rate), channels: indices.count, start: offset + Double(first) / rate,
      drops: dropped, samples: result)
  }
}

extension Track {
  func original(in folder: URL) throws -> URL {
    let url = folder.appendingPathComponent(file)
    guard file == url.lastPathComponent, ["wav", "m4a"].contains(url.pathExtension),
      url.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path
        == folder.resolvingSymlinksInPath().standardizedFileURL.path,
      (try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).isRegularFile
        == true,
      (try url.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true
    else { throw Failure("Expected an original Audioflow track in the session folder.") }
    return url
  }
}
