import Foundation
import Testing

@testable import Audioflow

@Test func routeAndSyncArgumentsAreExplicit() throws {
  let route = try #require(Command.catalog.first { $0.name == "route" })
  let flags = try CLI.parse(
    ["--pid", "23", "--pid", "79", "--seconds", "40", "--split"], positional: false)
  try route.validate(flags)
  #expect(flags["split"] as? Bool == true)
  #expect(throws: Failure.self) {
    try route.validate(["seconds": 10, "pids": [1, 2], "split": 1])
  }
  let capture = try #require(Command.catalog.first { $0.name == "start" })
  #expect(throws: Failure.self) { try capture.validate(flags) }
  let sync = try #require(Command.catalog.first { $0.name == "sync" })
  #expect(!sync.readOnly)
  #expect(throws: Failure.self) { try sync.validate(["id": UUID().uuidString, "folder": "/tmp"]) }
}

@Test func timingMCPValidatesChannelsEnumsAndSharing() throws {
  func tool(_ name: String) throws -> JSON {
    try #require(Listening.tools.first { $0["name"] as? String == "audioflow_" + name })
  }
  let inspect = try tool("phase")
  let schema = try #require(inspect["inputSchema"] as? JSON)
  let args: JSON = [
    "id": UUID().uuidString, "referenceTrack": 1, "targetTrack": 2,
    "referenceChannel": 1, "targetChannel": 2, "seconds": 4, "mode": "drums",
  ]
  try Listening.validate(args, schema: schema)
  for (key, v) in [
    "mode": "unexpected", "referenceTrack": 0, "targetChannel": 9, "seconds": 15.1, "rangeMS": 501,
    "profile": "reference.json", "path": "/tmp/a.wav", "preserveTarget": 1,
  ] as JSON {
    var invalid = args
    invalid[key] = v
    #expect(throws: Failure.self) { try Listening.validate(invalid, schema: schema) }
  }
  let preview = try tool("phase_preview")
  let withChoice = try #require(preview["inputSchema"] as? JSON)
  #expect(throws: Failure.self) { try Listening.validate(args, schema: withChoice) }
  #expect(throws: Failure.self) { try Listening.authorize(false) }
}

@Test func nullAuditionKeepsTheAudibleSide() throws {
  let a = try Clip(
    rate: 16000, channels: 1, start: 0, drops: 0, samples: Array(repeating: 0, count: 16000))
  let b = try Clip(
    rate: 16000, channels: 1, start: 0, drops: 0,
    samples: (0..<16000).map { Float(sin(Double($0) * 0.06) * 0.2) })
  let match = try Analysis.match(Analysis(a), Analysis(b), allowNull: true)
  #expect(match.gains == [1, 1])
  #expect(a.pcm16(gain: match.gains[0]) != b.pcm16(gain: match.gains[1]))
}

@Test func shortProbeAndInvalidRangeDoNotWrite() throws {
  let temp = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: temp) }
  #expect(throws: Failure.self) { try TimingCLI.run("probe", args: [temp.path, "--rate", "0"]) }
  #expect(throws: Failure.self) {
    try TimingCLI.run("phase", args: ["a", "b", "--unknown", "anything"])
  }
  #expect(throws: Failure.self) {
    try TimingCLI.run("calibrate", args: ["a", "b", "--range-ms", "nan"])
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path).isEmpty)
}

@Test func timingIsBackwardsCompatibleWithEarlierSessions() throws {
  let old = """
    {"id":"49EF8EF4-DC43-4F1D-B84A-B695B18A2151","targets":[],"routing":false,"seconds":10,
     "bufferSeconds":0,"phase":"finished","tracks":[{"file":"input.wav","offset":0,
     "report":{"seconds":1,"sampleRate":48000,"peaks":[0.1],"fullScaleSamples":[0],
      "silentChannels":[],"droppedFrames":0}}]}
    """
  let session = try JSONDecoder().decode(Job.self, from: Data(old.utf8))
  #expect(session.tracks.first?.timing == nil)
  #expect(session.routeTiming == nil)
  #expect(throws: Failure.self) { try SyncExport.session(session) }
}

@Test func clockGapPreventsAFalsePass() {
  var job = Job(id: UUID(), routing: false, targets: [], input: nil, seconds: 30, bufferSeconds: 5)
  var clock = TrackClock()
  clock.blocks = 100
  clock.estimatedRate = 44100
  clock.nominalRate = 44100
  clock.sampleOverlaps = 1
  job.phase = .live
  job.captureClocks = [clock]
  job.checkClocks()
  #expect(job.timingNotice?.contains("repeated") == true)
  clock.sampleOverlaps = 0
  clock.lost = 2
  job.captureClocks = [clock]
  job.checkClocks()
  #expect(job.timingNotice?.contains("timestamps") == true)
}

@Test func sharedClockAlignmentUsesSamplesAndNeverOverwrites() throws {
  let dir = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: dir) }
  let id = UUID()
  var job = Job(
    id: id, routing: false, targets: [1, 2].map { Target(pid: $0, birth: 1, bundle: nil) },
    input: nil, seconds: 2, bufferSeconds: 0)
  job.destination = dir
  try Data(id.uuidString.utf8).write(to: dir.appendingPathComponent(".audioflow-id"))
  job.phase = .finished
  job.sharedAppClock = true
  for delay in [0, 100] {
    let url = dir.appendingPathComponent("track-" + String(delay) + ".wav")
    let writer = try Writer(url: url, rate: 44100, channels: 1)
    let pcm = (0..<44100).map { Float(sin(Double($0 + delay) * 0.017) * 0.05) }
    try writer.write(pcm[...])
    writer.close()
    var clock = TrackClock()
    clock.blocks = 90
    clock.nominalRate = 44100
    clock.firstSample = Double(delay) + 123456
    clock.firstHostOffset = Double(delay) / 44100
    clock.offset = Double(delay) / 44100
    clock.estimatedRate = 44099.982
    job.tracks.append(
      Track(file: url.lastPathComponent, offset: 0, report: try Report.analyze(url), timing: clock))
  }
  job.checkClocks()
  let aligned = try SyncExport.session(job)
  #expect(aligned.frames == 44000)
  let waves = try aligned.files.map {
    try AudioLane(url: aligned.folder.appendingPathComponent($0)).read().samples
  }
  #expect(waves[0] == waves[1])
  #expect(try SyncExport.session(job).folder != aligned.folder)
  job.tracks[1].timing?.sampleGaps = 1
  #expect(throws: Failure.self) { try SyncExport.session(job) }
}
