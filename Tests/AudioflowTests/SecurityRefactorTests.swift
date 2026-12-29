import Darwin
import Foundation
import Testing

@testable import Audioflow

@Test func agentCaptureConsentPolicyAndMcpEnforcement() async throws {
  #expect(throws: Failure.self) {
    try AgentPolicy.authorizeCapture(allowed: false)
  }
  try AgentPolicy.authorizeCapture(allowed: true)

  let zoom = Target(pid: 101, birth: 1, bundle: "us.zoom.xos")
  let chrome = Target(pid: 102, birth: 2, bundle: "com.google.Chrome")
  let anonymous = Target(pid: 103, birth: 3, bundle: nil)

  #expect(AgentPolicy.needsConfirmation(for: [zoom], confirmEnabled: true, approved: []))
  #expect(!AgentPolicy.needsConfirmation(for: [zoom], confirmEnabled: true, approved: ["us.zoom.xos"]))
  #expect(AgentPolicy.needsConfirmation(for: [zoom, chrome], confirmEnabled: true, approved: ["us.zoom.xos"]))
  #expect(AgentPolicy.needsConfirmation(for: [anonymous], confirmEnabled: true, approved: ["us.zoom.xos"]))
  #expect(!AgentPolicy.needsConfirmation(for: [chrome, anonymous], confirmEnabled: false, approved: []))

  // Verify MCP blocks start/route by default when agentAppCapture is false.
  if !AgentPolicy.appCaptureEnabled {
    var server = MCP()
    _ = await server.reply(
      #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
    let startResp = await server.reply(
      #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"audioflow_start","arguments":{"seconds":5,"pids":[1]}}}"#
    )
    let startRes = try #require(startResp?["result"] as? JSON)
    #expect(startRes["isError"] as? Bool == true)
    let text = try #require((startRes["content"] as? [JSON])?.first?["text"] as? String)
    #expect(text.contains("Agent-initiated capture is off"))

    let routeResp = await server.reply(
      #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"audioflow_route","arguments":{"seconds":5,"pids":[1]}}}"#
    )
    let routeRes = try #require(routeResp?["result"] as? JSON)
    #expect(routeRes["isError"] as? Bool == true)
  }
}

@Test func jobQuotasEnforceSessionMemoryAndDiskLimits() throws {
  let tmp = FileManager.default.temporaryDirectory
  let makeActive: (Int) -> Job = { bufBytes in
    var j = Job(id: UUID(), routing: false, targets: [], input: nil, seconds: 60, bufferSeconds: 30)
    j.phase = .live
    j.bufferBytes = bufBytes
    return j
  }

  // Max concurrent active sessions (4)
  let four = (0..<Job.maxActiveSessions).map { _ in makeActive(1024) }
  #expect(throws: Failure.self) {
    try Job.checkQuotas(
      active: four, estimatedBufferBytes: 0, needsDisk: false, directory: tmp,
      freeDiskBytes: 10 * 1024 * 1024 * 1024)
  }

  // Aggregate rolling buffer memory ceiling (2 GiB)
  let heavy = [makeActive(1_500 * 1024 * 1024)]
  #expect(throws: Failure.self) {
    try Job.checkQuotas(
      active: heavy, estimatedBufferBytes: 700 * 1024 * 1024, needsDisk: false, directory: tmp,
      freeDiskBytes: 10 * 1024 * 1024 * 1024)
  }
  try Job.checkQuotas(
    active: heavy, estimatedBufferBytes: 256 * 1024 * 1024, needsDisk: false, directory: tmp,
    freeDiskBytes: 10 * 1024 * 1024 * 1024)

  // Disk space floor for continuous disk recording (512 MiB)
  #expect(throws: Failure.self) {
    try Job.checkQuotas(
      active: [], estimatedBufferBytes: 0, needsDisk: true, directory: tmp,
      freeDiskBytes: 128 * 1024 * 1024)
  }
  // Memory-only / routing sessions do not fail on low disk space
  try Job.checkQuotas(
    active: [], estimatedBufferBytes: 1024, needsDisk: false, directory: tmp,
    freeDiskBytes: 128 * 1024 * 1024)
}

@Test func sessionCacheSkipsRedecodingUnchangedFinishedSessionsAndRejectsSymlinks() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "af-cache-" + UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  let cache = SessionCache()
  var finishedIDs = [UUID]()
  for i in 0..<5 {
    let id = UUID()
    finishedIDs.append(id)
    let dir = root.appendingPathComponent(id.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var job = Job(id: id, routing: false, targets: [], input: nil, seconds: 10, bufferSeconds: 0)
    job.phase = .finished
    job.began = Date().addingTimeInterval(Double(-100 + i))
    try JSONEncoder().encode(job).write(to: dir.appendingPathComponent("session.json"))
  }

  let activeID = UUID()
  let activeDir = root.appendingPathComponent(activeID.uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: activeDir, withIntermediateDirectories: true)
  var activeJob = Job(
    id: activeID, routing: false, targets: [], input: nil, seconds: 60, bufferSeconds: 0)
  activeJob.phase = .live
  activeJob.began = Date()
  try JSONEncoder().encode(activeJob).write(to: activeDir.appendingPathComponent("session.json"))

  // Symlinked session.json must be ignored/rejected.
  let symID = UUID()
  let symDir = root.appendingPathComponent(symID.uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: symDir, withIntermediateDirectories: true)
  try FileManager.default.createSymbolicLink(
    at: symDir.appendingPathComponent("session.json"),
    withDestinationURL: activeDir.appendingPathComponent("session.json"))

  let first = try cache.history(root: root)
  #expect(first.count == 6)
  #expect(cache.decodeCount == 6)
  #expect(throws: Failure.self) { try cache.load(symID.uuidString, root: root) }

  // Second scan must reuse all 5 unchanged finished takes (only re-decoding the 1 active job).
  let second = try cache.history(root: root)
  #expect(second.count == 6)
  #expect(cache.decodeCount == 7)
}

@Test func sessionIPCSocketAuthenticatesRoundTripAndCleansUp() throws {
  let id = UUID()
  let queue = DispatchQueue(label: "test.session.ipc")
  let savedChild = UUID()

  let server = try SessionIPC.ControlServer(id: id, queue: queue) { req in
    switch req.verb {
    case "save":
      return ControlResponse(savedID: savedChild)
    case "switch":
      return ControlResponse(error: "Different output", incompatibleRoute: true)
    case "stop":
      var j = Job(id: id, routing: false, targets: [], input: nil, seconds: 10, bufferSeconds: 0)
      j.phase = .finished
      return ControlResponse(job: j)
    default:
      return ControlResponse(error: "Unknown")
    }
  }

  let sockPath = try SessionIPC.socketPath(for: id)
  #expect(sockPath.utf8.count < 103)
  var info = stat()
  #expect(lstat(sockPath, &info) == 0)
  #expect((info.st_mode & S_IFMT) == S_IFSOCK)
  #expect((info.st_mode & 0o777) == 0o600)

  let saveResp = try #require(
    try SessionIPC.send(to: id, request: ControlRequest(verb: "save")))
  #expect(saveResp.savedID == savedChild)

  let switchResp = try #require(
    try SessionIPC.send(to: id, request: ControlRequest(verb: "switch", fromAgent: true)))
  #expect(switchResp.incompatibleRoute == true)

  let stopResp = try #require(
    try SessionIPC.send(to: id, request: ControlRequest(verb: "stop")))
  #expect(stopResp.job?.phase == .finished)

  server.close()
  #expect(lstat(sockPath, &info) != 0)
  #expect(try SessionIPC.send(to: id, request: ControlRequest(verb: "stop")) == nil)
}

@Test func transcribeWorkspacePreservesPersistedRawValue() {
  #expect(Workspace.meeting.rawValue == "meeting")
  #expect(Workspace.meeting.title == "Transcribe")
  #expect(Workspace(rawValue: "meeting") == .meeting)
}

@Test func meetingNotesChunkingHandlesNewlinesAndLongLines() {
  #expect(MeetingNotes.chunks(of: "   \n\t  ", maxChars: 50).isEmpty)

  let lines = (1...6).map { "[00:0\($0)] Speaker: Line number \($0) with detail." }
  let text = lines.joined(separator: "\n")
  let chunks = MeetingNotes.chunks(of: text, maxChars: 110)
  #expect(chunks.count == 3)
  #expect(chunks.allSatisfy { $0.count <= 110 })
  // Splits occur on line boundaries, so no line is broken mid-sentence.
  for line in lines {
    #expect(chunks.contains { $0.contains(line) })
  }

  // A single line longer than maxChars makes forward progress without hanging.
  let longLine = String(repeating: "a", count: 125)
  let splitLong = MeetingNotes.chunks(of: longLine, maxChars: 50)
  #expect(splitLong.map(\.count) == [50, 50, 25])
}

@Test func meetingNotesMapReduceConsolidatesLongTranscripts() async throws {
  final class Counter: @unchecked Sendable {
    let lock = NSLock()
    var mapInputs = [String]()
    var reduceInputs = [String]()
    func recordMap(_ s: String) { lock.withLock { mapInputs.append(s) } }
    func recordReduce(_ s: String) { lock.withLock { reduceInputs.append(s) } }
  }

  // 1. Single-chunk transcript runs Pass 1 only (no redundant reduce call).
  let single = Counter()
  let shortOut = try await MeetingNotes.summarize(
    "[00:00] Host: Quick sync.",
    maxChars: 200,
    map: {
      single.recordMap($0)
      return "Short summary"
    },
    reduce: {
      single.recordReduce($0)
      return "Should not run"
    }
  )
  #expect(shortOut == "Short summary")
  #expect(single.mapInputs.count == 1)
  #expect(single.reduceInputs.isEmpty)

  // 2. Multi-chunk transcript maps each chronological segment, then runs Pass 2 reduce once.
  let multi = Counter()
  let transcript = (1...6).map { "[00:0\($0)] Lecture point \($0): core concept explained." }
    .joined(separator: "\n")
  let unified = try await MeetingNotes.summarize(
    transcript,
    maxChars: 110,
    map: { chunk in
      multi.recordMap(chunk)
      return "Map(\(chunk.split(separator: "\n").count) lines)"
    },
    reduce: { combined in
      multi.recordReduce(combined)
      return "Unified[\(combined.components(separatedBy: "Section ").count - 1) sections]"
    }
  )
  #expect(multi.mapInputs.count == 3)
  #expect(multi.reduceInputs.count == 1)
  #expect(multi.reduceInputs[0].contains("Section 1:"))
  #expect(multi.reduceInputs[0].contains("Section 3:"))
  #expect(unified == "Unified[3 sections]")

  // 3. Very long multi-level reduction converges across batched reduce passes.
  let deep = Counter()
  let huge = (1...12).map { "[00:\(String(format: "%02d", $0))] Segment \($0) content line here." }
    .joined(separator: "\n")
  let converged = try await MeetingNotes.summarize(
    huge,
    maxChars: 90,
    maxDepth: 3,
    map: { chunk in
      deep.recordMap(chunk)
      return "S:\(chunk.prefix(18))"
    },
    reduce: { batch in
      deep.recordReduce(batch)
      return "Merged(\(batch.components(separatedBy: "Section ").count - 1))"
    }
  )
  #expect(deep.mapInputs.count >= 6)
  #expect(deep.reduceInputs.count >= 2)
  #expect(converged.hasPrefix("Merged("))

  // 4. Pathological non-shrinking reducer stops cleanly at maxDepth without looping.
  let bounded = Counter()
  let fallback = try await MeetingNotes.summarize(
    huge,
    maxChars: 90,
    maxDepth: 2,
    map: { chunk in
      bounded.recordMap(chunk)
      return String(repeating: "X", count: 80)
    },
    reduce: { batch in
      bounded.recordReduce(batch)
      return String(repeating: "Y", count: 80)
    }
  )
  #expect(!fallback.isEmpty)
  #expect(bounded.reduceInputs.count < 20)
}
