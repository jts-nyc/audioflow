import CoreAudio
import Foundation
import Ring
import Testing

@testable import Audioflow

@Test func ringSelectsOnlyRequestedChannelsAndPreservesOrder() throws {
  let ring = try #require(af_create(2, 3))
  defer { af_destroy(ring) }
  af_select(ring, 4, [3, 1])
  var audio: [Float] = [1, 2, 3, 4, 5, 6, 7, 8]
  func feed() {
    audio.withUnsafeMutableBytes { bytes in
      var list = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
          mNumberChannels: 4,
          mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
      _ = af_input(0, nil, &list, nil, nil, nil, UnsafeMutableRawPointer(ring))
    }
  }
  feed()
  feed()
  #expect(af_drops(ring) == 2)
  var result = [Float](repeating: 0, count: 6)
  #expect(af_read(ring, &result, 1) == 1)
  #expect(Array(result.prefix(2)) == [4, 2])
  feed()
  #expect(af_read(ring, &result, 3) == 3)
  #expect(result == [8, 6, 4, 2, 8, 6])
}

@Test func boundedHistoryAndIndependentSave() {
  var history = History(capacity: 5)
  history.append([1, 2, 3])
  let saved = history.ordered
  history.append([4, 5, 6])
  #expect(history.ordered.flatMap { $0 } == [2, 3, 4, 5, 6])
  history.append([7, 8, 9, 10, 11, 12, 13])
  #expect(history.ordered.flatMap { $0 } == [9, 10, 11, 12, 13])
  #expect(saved.flatMap { $0 } == [1, 2, 3])
  for i in 1...2500 { history.append([Float(i)]) }
  #expect(history.ordered.flatMap { $0 } == [2496, 2497, 2498, 2499, 2500])
}

@Test func channelPolicy() throws {
  #expect(try InputSpec.channelSelection([], available: 2) == [1, 2])
  #expect(try InputSpec.channelSelection([8, 1], available: 16) == [8, 1])
  for selection in [[], [0], [2, 2], [9]] {
    #expect(throws: Failure.self) { try InputSpec.channelSelection(selection, available: 8) }
  }
}

@Test func rejectImplicitOrUnboundedCapture() throws {
  for (pids, mic, seconds, buffer, routing) in [
    ([Int32](), false, 30, 0, false), ([], true, 30, 0, true), ([1, 1], false, 30, 0, false),
    ([1], false, 0, 0, false), ([1], false, 7201, 0, false), ([1], false, 10, 20, false),
    ([1], false, 3600, 601, false), ([1], false, 60, 10, true),
  ] {
    #expect(throws: Failure.self) {
      try Job.validate(pids: pids, mic: mic, seconds: seconds, buffer: buffer, routing: routing)
    }
  }
  try Job.validate(pids: [3, 5], mic: true, seconds: 3600, buffer: 600, routing: false)
}

@Test func cliAndMcpShareOptions() throws {
  let args = try CLI.parse(
    [
      "--seconds", "10", "--pid", "1", "--pid", "2", "--input", "Interface", "--channel", "3",
      "--channel", "4",
    ], positional: false)
  let start = try #require(Command.catalog.first { $0.name == "start" })
  try start.validate(args)
  #expect(args["pids"] as? [Int] == [1, 2])
  #expect(args["channels"] as? [Int] == [3, 4])
  #expect(args["mic"] == nil)
  #expect(throws: Failure.self) { try CLI.parse(["--mic", "--mic"], positional: false) }
  #expect(throws: Failure.self) { try CLI.parse(["--pids", "0"], positional: false) }
  #expect(throws: Failure.self) { try Job.load("../../invalid-id") }
}

@Test func rejectMalformedArguments() throws {
  let start = try #require(Command.catalog.first { $0.name == "start" })
  for json in [
    #"{"seconds":true}"#, #"{"seconds":1,"mic":1}"#, #"{"seconds":1,"pids":[false]}"#,
    #"{"seconds":1,"pids":[1.25]}"#, #"{"seconds":2,"pids":[2147483648]}"#,
    #"{"seconds":1,"pids":[]}"#, #"{"seconds":1,"path":"/tmp/foo"}"#,
  ] {
    let args = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! JSON
    #expect(throws: Failure.self) { try start.validate(args) }
  }
}

@Test func wavRoundTrip() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: dir) }
  let samples: [Float] = [0, 0, 1, 0, -1.25, 0, 0.5, 0]
  let capture = Snapshot(
    file: "app-1.wav", rate: 48000, channels: 2, blocks: [samples[...]], offset: 0.1, dropped: 27)
  let track = try capture.write(to: dir)
  #expect(track.report.peaks == [1.25, 0])
  #expect(track.report.fullScaleSamples == [2, 0])
  #expect(track.report.silentChannels == [2])
  #expect(track.report.seconds == 4.0 / 48000)
  #expect(track.report.droppedFrames == 27)
}

@Test func transcriptOrderEscapingAndPaging() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dir) }
  _ = try SpeechFiles.export(
    [
      Cue(start: 60.003, end: 61, source: "call", text: String(repeating: "🎙️", count: 8100)),
      Cue(start: 0, end: 2, source: "input", text: "A < B & C"),
    ], folder: dir)
  let captions = try String(
    contentsOf: dir.appendingPathComponent("transcript.vtt"), encoding: .utf8)
  #expect(captions.contains("A &lt; B &amp; C"))
  #expect(captions.contains("00:01:00.003"))
  let page = try SpeechFiles.page(folder: dir, offset: 0)
  #expect(page["nextOffset"] as? Int == 8000)
  let last = try SpeechFiles.page(folder: dir, offset: 8000)
  #expect(last["nextOffset"] == nil)
  #expect((page["text"] as? String)?.hasPrefix("[00:00:00.000] input") == true)
}

@Test func mcpDoesNotExecuteNotifications() async throws {
  var server = MCP()
  let hello = await server.reply(
    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
  #expect((hello?["result"] as? JSON)?["protocolVersion"] as? String == "2025-06-18")
  let response = await server.reply(
    #"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"audioflow_start","arguments":{"seconds":10}}}"#
  )
  #expect(response == nil)
  let bad = await server.reply(
    #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"audioflow_start","arguments":{"seconds":0}}}"#
  )
  #expect((bad?["result"] as? JSON)?["isError"] as? Bool == true)
  #expect(
    Set(MCP.tools.compactMap { $0["name"] as? String }).count == Command.catalog.count
      + Listening.tools.count)
}
