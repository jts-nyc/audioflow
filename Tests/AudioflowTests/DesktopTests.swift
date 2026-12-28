import AVFoundation
import Foundation
import Testing

@testable import Audioflow

@Test func outputReservation() throws {
  let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: parent) }
  var rule = SaveRule(directory: parent.path, title: "../Standup:notes", pattern: .custom)
  #expect(try rule.reserve().lastPathComponent == "Standup notes")
  #expect(try rule.reserve().lastPathComponent == "Standup notes (2)")
  rule.pattern = .both
  #expect(rule.base(Date()).hasPrefix("Standup notes · "))
  rule.pattern = .date
  #expect(rule.base(Date()).count == 19)
}

@Test func m4aRoundTrip() throws {
  for rate in [44100.0, 48000.0, 96000.0] {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try Writer(url: url, rate: rate, channels: 2)
    for _ in 0..<30 { try writer.write(Array(repeating: Float(0.02), count: Int(rate) / 15)[...]) }
    writer.close()
    let report = try Report.analyze(url)
    #expect(abs(report.seconds - 1) < 0.1)
    #expect(report.peaks.count == 2)
  }
}

@Test func liveSpeechNoRecording() async throws {
  guard let path = ProcessInfo.processInfo.environment["AUDIOFLOW_SPEECH_FIXTURE"],
    #available(macOS 26, *)
  else { return }
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
  _ = try await SpeechFiles.module("en-US", install: true)
  let group = LiveSpeech(folder: dir)
  let sink = try group.input(
    label: "Guest", rate: audio.processingFormat.sampleRate, channels: 1, language: "en-US")
  let buffer = try #require(
    AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 2048))
  while audio.framePosition < audio.length {
    try audio.read(into: buffer)
    try sink.send(
      Array(
        UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))[
          ...], offset: 0)
  }
  sink.end()
  #expect(try group.finish() == nil)
  let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
  #expect(Set(names) == ["transcript.json", "transcript.txt", "transcript.vtt"])
  let text = try String(contentsOf: dir.appendingPathComponent("transcript.txt"), encoding: .utf8)
  #expect(text.contains("Guest:") && text.count > 25)
}

@Test func reusedFolderCannotBeReadByOldSession() throws {
  let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: parent) }
  let rule = SaveRule(directory: parent.path, title: "Standup", pattern: .custom)
  var old = Job(id: UUID(), routing: false, targets: [], input: nil, seconds: 10, bufferSeconds: 0)
  old.destination = try rule.reserve(id: old.id)
  #expect(old.ownsDestination)
  try FileManager.default.moveItem(at: old.mediaFolder, to: parent.appendingPathComponent("moved"))
  let new = try rule.reserve()
  #expect(new == old.mediaFolder)
  #expect(throws: Failure.self) { try old.checkedMediaFolder() }
  old.desktop = DesktopPlan(workspace: .meeting)
  #expect(!old.visibleToAgents)
}

@Test func staleWorkerIsDetected() {
  var job = Job(id: UUID(), routing: false, targets: [], input: nil, seconds: 10, bufferSeconds: 0)
  #expect(!job.unclaimed)
  job.createdAt = Date().addingTimeInterval(-60)
  #expect(job.unclaimed)
}

@Test func meetingWriteFailureSurfacesWhileLive() async throws {
  guard let path = ProcessInfo.processInfo.environment["AUDIOFLOW_SPEECH_FIXTURE"],
    #available(macOS 26, *)
  else { return }
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
  _ = try await SpeechFiles.module("en-US", install: true)
  let group = LiveSpeech(folder: dir, takeID: UUID())
  let sink = try group.input(
    label: "Guest", rate: audio.processingFormat.sampleRate, channels: 1, language: "en-US")
  defer { sink.end() }
  let buffer = try #require(
    AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 2048))
  for _ in 0..<3 {
    audio.framePosition = 0
    while audio.framePosition < audio.length {
      try audio.read(into: buffer)
      try sink.send(
        Array(
          UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))[
            ...], offset: 0)
    }
  }
  for _ in 0..<100 {
    do { try group.check() } catch { return }
    try await Task.sleep(for: .milliseconds(50))
  }
  Issue.record("Speech result errors must surface before stop")
}

@Test @MainActor func workspaceChoicesAndNamesAreIndependent() throws {
  let model = Studio(preview: true)
  let other = UUID()
  model.nameDevice(other, name: "Interview")
  #expect(model.profile.name == "Interview")
  let app = Source(pid: -2, name: "Browser", bundleID: nil, outputActive: true)
  model.apps = [app]
  model.addApp(app)
  #expect(model.picks.enabled.count == 1)
  model.page = .meeting
  #expect(model.picks.apps.isEmpty)
  #expect(!model.prefs.keepAudio && !model.prefs.allowAgents)
  model.output.title = "Client session"
  model.page = .buffer
  #expect(model.output.title != "Client session")
  model.page = .route
  #expect(model.picks.enabled.count == 1)
  model.removeDevice()
  #expect(model.prefs.devices.count == 1 && model.picks.apps.isEmpty)
}

@Test func localNotesWhenSupported() async throws {
  guard ProcessInfo.processInfo.environment["AUDIOFLOW_NOTES_TEST"] == "1" else { return }
  guard MeetingNotes.supported else {
    print("Local summaries unavailable on this Mac")
    return
  }
  let response = try await MeetingNotes.generate(
    "[00:00] Mira: Let's finish the storyboard today.\n[00:05] River: I'll send it to the producer by Friday.\n[00:15] Mira: Agreed."
  )
  #expect(!response.isEmpty)
}
