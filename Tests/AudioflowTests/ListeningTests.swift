import Foundation
import Testing

@testable import Audioflow

private func sine(rate: Int = 48000, scale: Double = 0.1, inverted: Bool = false) throws -> Clip {
  var data = [Float]()
  for i in 0..<rate {
    let x = Float(scale * sin(2 * Double.pi * 1000 * Double(i) / Double(rate)))
    data.append(x)
    if inverted { data.append(-x) }
  }
  return try Clip(rate: rate, channels: inverted ? 2 : 1, start: 0, drops: 0, samples: data)
}

@Test func measurementsAndPolarity() throws {
  let analysis = try Analysis(sine(inverted: true))
  #expect(abs(analysis.correlation! + 1) < 0.00001)
  #expect(abs(Analysis.db(analysis.peak) + 20) < 0.001)
  #expect(abs(Analysis.db(analysis.rms) + 23.0103) < 0.001)
  #expect(abs(analysis.lufs! + 20) < 0.1)
  let peaks = try #require(analysis.spectrum["dominantHz"] as? [Double])
  #expect(abs(peaks[0] - 1000) < 1)
  let bands = try #require(analysis.spectrum["bands"] as? [JSON])
  #expect((bands[2]["fraction"] as? Double ?? 0) > 0.99)
}

@Test func matchClipsWithoutBoostOrMutation() throws {
  let a = try sine()
  let b = try sine(scale: 0.05)
  let result = try Analysis.match(a, b)
  #expect(result.method == "gated LUFS")
  #expect(abs(result.gains[0] - 0.5) < 0.0001)
  #expect(result.gains[1] == 1)
  #expect(a.pcm16(gain: result.gains[0]) == b.pcm16(gain: 1))
  let silence = try sine(scale: 0)
  #expect(try Analysis(silence).lufs == nil)
  #expect(throws: Failure.self) { try Analysis.match(a, silence) }
}

@Test func pcmWireAndRateConversion() throws {
  let orig = try sine(rate: 96000, inverted: true)
  let wire = try ExcerptPipe.encode(.success(orig))
  let read = try ExcerptPipe.decode(wire)
  #expect(read.samples == orig.samples)
  #expect(throws: Failure.self) { try ExcerptPipe.decode(wire.dropLast()) }
  let preview = try read.converted(to: 48000)
  let wav = preview.pcm16(gain: 1)
  #expect(wav.count == 44 + 48000 * 4)
  #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
  #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
  #expect(throws: Failure.self) {
    try Clip(rate: 48000, channels: 1, start: 0, drops: 0, samples: [.infinity])
  }
}

@Test func historicalWindowAcrossBlocks() throws {
  var history = History(capacity: 32000)
  for n in 0..<5 {
    var samples = [Float]()
    for _ in 0..<4000 {
      samples.append(Float(n))
      samples.append(Float(-n))
    }
    history.append(samples[...])
  }
  let snapshot = Snapshot(
    file: "test", rate: 8000, channels: 2, blocks: history.ordered, offset: 10, dropped: 0)
  let window = RecallWindow(seconds: 1, ago: 0.25, track: 1, channel: 2)
  let clip = try window.render([snapshot])
  #expect(clip.start == 10.75 && clip.duration == 1)
  #expect(clip.samples[0] == -2 && clip.samples[2000] == -3 && clip.samples[7999] == -4)
  let again = try RecallWindow(seconds: 1, sessionStart: clip.start, track: 1, channel: 1).render([
    snapshot
  ])
  #expect(again.samples == clip.samples.map { -$0 })
  #expect(throws: Failure.self) { try RecallWindow(seconds: 1, ago: 1.1).render([snapshot]) }
  #expect(throws: Failure.self) {
    try RecallWindow(seconds: 1, ago: 0, sessionStart: 10).validate()
  }
  #expect(throws: Failure.self) { try RecallWindow(seconds: 1, track: 1, mix: true).validate() }
}

@Test func mixUsesSharedTimeAndPreservesStereo() throws {
  let mono = Snapshot(
    file: "mono", rate: 8000, channels: 1,
    blocks: [Array(repeating: Float(0.5), count: 16000)[...]], offset: 0, dropped: 2)
  let stereo = Snapshot(
    file: "stereo", rate: 16000, channels: 2,
    blocks: [Array(repeating: Float(0), count: 48000)[...]], offset: 0.25, dropped: 0)
  let mix = try RecallWindow(seconds: 1, mix: true).render([mono, stereo])
  #expect(mix.channels == 2 && mix.rate == 16000 && mix.drops == 2)
  #expect(mix.start == 0.75)
  #expect(abs(mix.samples[400] - 0.25) < 0.001)
  #expect(mix.samples[400] == mix.samples[401])
}

@Test func isolateOriginalChannelAndRefuseReplacedFile() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let original = try sine(inverted: true)
  let track = try Snapshot(
    file: "stereo.wav", rate: 48000, channels: 2, blocks: [original.samples[...]], offset: 1,
    dropped: 0
  ).write(to: dir)
  let clip = try Clip.read(track: track, folder: dir, start: 0.25, seconds: 0.5, channel: 2)
  #expect(clip.start == 1.25 && clip.frames == 24000 && clip.channels == 1)
  #expect(clip.samples[17] == original.samples[2 * (12000 + 17) + 1])
  #expect(throws: Failure.self) {
    try Clip.read(track: track, folder: dir, start: 0.6, seconds: 0.5, channel: nil)
  }
  #expect(throws: Failure.self) { try Clip.indices(nil, count: 8) }
  let link = dir.appendingPathComponent("link.wav")
  try FileManager.default.createSymbolicLink(
    at: link, withDestinationURL: dir.appendingPathComponent(track.file))
  let invalid = Track(file: "link.wav", offset: 0, report: track.report)
  #expect(throws: Failure.self) {
    try Clip.read(track: invalid, folder: dir, start: 0, seconds: 0.5, channel: nil)
  }
}

@Test func rejectUnsafeAudioRequests() throws {
  let id = UUID().uuidString
  let ref: JSON = ["id": id, "track": 1]
  let inputs: [(String, JSON)] = [
    ("listen", ["seconds": 16, "pid": 1]), ("listen", ["seconds": true, "pid": 1]),
    ("listen", ["seconds": 1, "pid": 0]), ("listen", ["seconds": 1, "channels": [1, 2, 3]]),
    ("recall", ["seconds": 0, "id": id]), ("recall", ["seconds": 1, "id": id, "ago": -1]),
    ("recall", ["seconds": 1, "id": id, "mix": 1]), ("inspect", ["seconds": 1, "id": "../"]),
    ("isolate", ["id": id, "seconds": 2, "track": 1, "path": "unrelated"]),
    ("compare", ["a": ref, "b": ["id": id, "track": false] as JSON, "seconds": 1]),
    ("compare", ["a": ref, "b": ["track": 2], "seconds": 1]),
  ]
  for (name, args) in inputs {
    let schema = try #require(
      Listening.tools.first { $0["name"] as? String == "audioflow_" + name }?["inputSchema"]
        as? JSON)
    #expect(throws: Failure.self) { try Listening.validate(args, schema: schema) }
  }
  #expect(throws: Failure.self) { try Listening.authorize(false) }
}

@Test func inspectionIsTextOnly() throws {
  let result = try Listening.response([sine()], metadata: [:], measurementsOnly: true)
  let content = try #require(result["content"] as? [JSON])
  #expect(content.count == 1 && content[0]["type"] as? String == "text")
  #expect(content[0]["data"] == nil)
}
