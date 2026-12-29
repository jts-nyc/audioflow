import CoreAudio
import Foundation
import Ring

/// Governs what connected MCP agents are allowed to initiate or access.
/// All three capabilities (desktop session visibility, agent-initiated capture,
/// and short audio clip sharing) default to OFF.
enum AgentPolicy {
  static let appCaptureKey = "agentAppCapture"
  static let confirmAppCaptureKey = "agentConfirmAppCapture"
  static let approvedBundlesKey = "agentApprovedBundles"

  static var appCaptureEnabled: Bool {
    UserDefaults.standard.bool(forKey: appCaptureKey)
  }

  /// Defaults to true so enabling agent app capture still prompts once per app
  /// unless the user explicitly disables confirmation or remembers the app.
  static var confirmAppCapture: Bool {
    if UserDefaults.standard.object(forKey: confirmAppCaptureKey) == nil {
      return true
    }
    return UserDefaults.standard.bool(forKey: confirmAppCaptureKey)
  }

  static var approvedBundles: Set<String> {
    Set(UserDefaults.standard.stringArray(forKey: approvedBundlesKey) ?? [])
  }

  static func approveBundles(_ bundles: [String]) {
    let clean = bundles.filter { !$0.isEmpty }
    guard !clean.isEmpty else { return }
    var updated = approvedBundles
    updated.formUnion(clean)
    UserDefaults.standard.set(updated.sorted(), forKey: approvedBundlesKey)
  }

  static func clearApprovedBundles() {
    UserDefaults.standard.removeObject(forKey: approvedBundlesKey)
  }

  static func authorizeCapture(allowed: Bool = appCaptureEnabled) throws {
    guard allowed else {
      throw Failure(
        "Agent-initiated capture is off. Enable “Allow connected agents to start new captures and routes” in Audioflow → Settings, or start the session directly in Audioflow or the CLI."
      )
    }
  }

  static func needsConfirmation(
    for targets: [Target],
    confirmEnabled: Bool = confirmAppCapture,
    approved: Set<String> = approvedBundles
  ) -> Bool {
    guard confirmEnabled, !targets.isEmpty else { return false }
    return targets.contains { target in
      guard let bundle = target.bundle, !bundle.isEmpty else { return true }
      return !approved.contains(bundle)
    }
  }
}

struct Job: Codable {
  enum Phase: String, Codable {
    case starting, live, finalizing, finished, discarded, failed
  }

  static let maxActiveSessions = 4
  static let maxTotalBufferBytes = 2 * 1024 * 1024 * 1024  // 2 GiB aggregate rolling RAM cap
  static let minFreeDiskBytes: Int64 = 512 * 1024 * 1024   // 512 MiB minimum free disk space

  var id: UUID
  let routing: Bool
  var targets: [Target]
  let input: InputSpec?
  var listening: Bool?
  var agentInitiated: Bool?
  var desktop: DesktopPlan?
  var destination: URL?
  var createdAt: Date? = Date()
  var parentID: UUID?
  var latestSave: UUID?
  var warning: String?
  let seconds: Int
  let bufferSeconds: Int
  var phase = Phase.starting
  var worker: Int32?
  var workerBirth: UInt64?
  var bufferBytes: Int?
  var peaks: [Float]?
  var captureClocks: [TrackClock]?
  var timingNotice: String?
  var splitOutput: Bool?
  var ioFrames: Int?
  var sharedAppClock: Bool?
  var routeTiming: RouteTiming?
  var rejectedSwitch: UUID?
  var began: Date?
  var tracks = [Track]()
  var error: String?

  var mediaFolder: URL { destination ?? folder }
  var routeName: String { desktop?.route?.name ?? Tap.routeName }
  var visibleToAgents: Bool { desktop?.allowAgents ?? true }
  var isSplit: Bool { desktop?.route?.split ?? splitOutput ?? false }
  var active: Bool { [.starting, .live, .finalizing].contains(phase) }

  var ownsDestination: Bool {
    guard let destination else { return true }
    let marker = destination.appendingPathComponent(".audioflow-id")
    return (try? Data(contentsOf: marker)) == Data(id.uuidString.utf8)
  }

  func checkedMediaFolder() throws -> URL {
    guard ownsDestination else {
      throw Failure("The original save folder has moved or been replaced.")
    }
    return mediaFolder
  }

  var unclaimed: Bool {
    guard phase == .starting, worker == nil, let createdAt, -createdAt.timeIntervalSinceNow > 30
    else { return false }
    let fd = open(folder.appendingPathComponent("worker.lock").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return errno == ENOENT }
    defer { close(fd) }
    return flock(fd, LOCK_EX | LOCK_NB) == 0
  }

  static var root: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Audioflow/Takes", isDirectory: true)
  }

  var folder: URL {
    Self.root.appendingPathComponent(id.uuidString, isDirectory: true)
  }

  func store() throws {
    let url = folder.appendingPathComponent("session.json")
    try JSONEncoder().encode(self).write(to: url, options: .atomic)
    SessionCache.shared.record(self, at: url)
  }

  static func load(_ id: String) throws -> Job {
    try SessionCache.shared.load(id, root: root)
  }

  static func history() throws -> [Job] {
    try SessionCache.shared.history(root: root)
  }

  static func activeJobs() throws -> [Job] {
    try SessionCache.shared.activeJobs(root: root)
  }

  static func estimatedBufferBytes(
    appCount: Int,
    inputChannels: Int,
    bufferSeconds: Int,
    rateHz: Int = 96_000
  ) -> Int {
    guard bufferSeconds > 0 else { return 0 }
    let totalChannels = max(0, appCount) * 2 + max(0, inputChannels)
    let perSecond = totalChannels * rateHz * MemoryLayout<Float>.size
    let (bytes, overflow) = perSecond.multipliedReportingOverflow(by: bufferSeconds)
    return overflow ? Int.max : bytes
  }

  static func checkQuotas(
    active: [Job],
    estimatedBufferBytes: Int,
    needsDisk: Bool,
    directory: URL,
    freeDiskBytes: Int64? = nil
  ) throws {
    guard active.count < maxActiveSessions else {
      throw Failure(
        "Too many active Audioflow sessions (\(active.count)/\(maxActiveSessions)). Stop an active session before starting another."
      )
    }
    let existingBuffer = active.reduce(0) { sum, job in
      let used = job.bufferBytes
        ?? Self.estimatedBufferBytes(
          appCount: job.targets.count,
          inputChannels: job.input?.channels.count ?? 0,
          bufferSeconds: job.bufferSeconds)
      return sum + min(used, maxTotalBufferBytes)
    }
    if estimatedBufferBytes > 0 {
      let (projected, overflow) = existingBuffer.addingReportingOverflow(estimatedBufferBytes)
      guard !overflow, projected <= maxTotalBufferBytes else {
        let limitMiB = maxTotalBufferBytes / (1024 * 1024)
        throw Failure(
          "Rolling buffer memory limit (\(limitMiB) MiB across active sessions) would be exceeded. Use a shorter buffer or stop an active buffer."
        )
      }
    }
    if needsDisk {
      let available: Int64?
      if let freeDiskBytes {
        available = freeDiskBytes
      } else {
        let probeURL = FileManager.default.fileExists(atPath: directory.path)
          ? directory
          : FileManager.default.homeDirectoryForCurrentUser
        let values = try? probeURL.resourceValues(forKeys: [
          .volumeAvailableCapacityForImportantUsageKey,
          .volumeAvailableCapacityKey,
        ])
        available =
          values?.volumeAvailableCapacityForImportantUsage
          ?? values?.volumeAvailableCapacity.map(Int64.init)
      }
      if let available, available < minFreeDiskBytes {
        throw Failure(
          "Not enough free disk space to start recording (at least \(minFreeDiskBytes / (1024 * 1024)) MiB required)."
        )
      }
    }
  }

  static func validate(
    pids: [Int32],
    mic: Bool,
    seconds: Int,
    buffer: Int,
    routing: Bool
  ) throws {
    guard (1...7200).contains(seconds), (0...600).contains(buffer), buffer <= seconds else {
      throw Failure("Use 1–7200 seconds and a buffer up to 600 seconds within that duration.")
    }
    guard pids.count <= 4, pids.allSatisfy({ $0 > 0 }), Set(pids).count == pids.count else {
      throw Failure("Select up to four unique positive PIDs.")
    }
    guard !pids.isEmpty || mic else {
      throw Failure("Choose at least one PID or explicitly request the mic.")
    }
    guard !routing || (!mic && buffer == 0) else {
      throw Failure("Routes only accept app PIDs.")
    }
  }

  static func launch(
    pids: [Int32],
    mic: Bool,
    seconds: Int,
    buffer: Int,
    routing: Bool,
    device: String?,
    channels: [Int],
    desktop: DesktopPlan? = nil,
    inputUID: String? = nil,
    audition: Pipe? = nil,
    split: Bool = false,
    ioFrames: Int? = nil,
    agentInitiated: Bool = false
  ) throws -> Job {
    guard !(mic && device != nil), channels.isEmpty || mic || device != nil else {
      throw Failure("Choose either --mic or --input NAME when selecting channels.")
    }
    if let ioFrames {
      guard (14...4096).contains(ioFrames) else {
        throw Failure("Use an I/O buffer size from 14 to 4096 frames.")
      }
    }
    let needsInput = mic || device != nil
    try validate(
      pids: pids,
      mic: needsInput,
      seconds: seconds,
      buffer: buffer,
      routing: routing && desktop?.route == nil)

    let active = (try? activeJobs()) ?? []
    let estimatedMem = estimatedBufferBytes(
      appCount: pids.count,
      inputChannels: needsInput ? max(channels.count, 2) : 0,
      bufferSeconds: buffer)
    let destDir = desktop?.save.map { URL(fileURLWithPath: $0.directory, isDirectory: true) } ?? root
    try checkQuotas(
      active: active,
      estimatedBufferBytes: estimatedMem,
      needsDisk: !routing && buffer == 0 && audition == nil,
      directory: destDir)

    var job = Job(
      id: UUID(),
      routing: routing,
      targets: try pids.map(Target.resolve),
      input: needsInput
        ? try InputSpec.select(name: device, channels: channels, uid: inputUID) : nil,
      seconds: seconds,
      bufferSeconds: buffer)
    job.ioFrames = ioFrames ?? desktop?.route?.ioFrames
    if agentInitiated { job.agentInitiated = true }
    if audition != nil {
      guard !routing, seconds == buffer, seconds <= 15, pids.count + (needsInput ? 1 : 0) == 1,
        (job.input?.channels.count ?? 0) <= 2
      else {
        throw Failure("Choose one app or one input with one or two channels.")
      }
      job.listening = true
    }
    guard !split || (routing && pids.count > 1) else {
      throw Failure("Select at least two app outputs for a split route.")
    }
    if split { job.splitOutput = true }
    job.desktop = desktop

    guard let executable = Bundle.main.executableURL,
      Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") != nil
    else {
      throw Failure("Use the app executable produced by scripts/build.sh for capture permissions.")
    }

    try FileManager.default.createDirectory(
      at: job.folder,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try job.store()

    let child = Process()
    child.executableURL = executable
    child.arguments = ["_worker", job.id.uuidString]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = audition ?? FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    do {
      try child.run()
    } catch {
      var failed = job
      failed.phase = .failed
      failed.error = error.localizedDescription
      try failed.store()
      throw error
    }
    return try job.wait { $0.phase != .starting }
  }

  func wait(_ done: (Job) -> Bool) throws -> Job {
    for _ in 0..<80 {
      let latest = try Job.load(id.uuidString)
      if done(latest) { return latest }
      Thread.sleep(forTimeInterval: 0.05)
    }
    return try Job.load(id.uuidString)
  }

  func request(_ verb: String, targets: [Target] = [], fromAgent: Bool = false) throws -> Job {
    guard phase == .live || phase == .starting else {
      throw Failure("Session is not active.")
    }
    if verb == "switch" {
      guard routing, !isSplit, !self.targets.isEmpty, phase == .live, !targets.isEmpty else {
        throw Failure("Expected an active route.")
      }
    } else if verb == "save" {
      guard listening != true, phase == .live, bufferSeconds > 0 else {
        throw Failure("Save only applies to an armed rolling buffer.")
      }
    } else if verb != "stop" {
      throw Failure("Invalid action.")
    }

    // Primary path: instant authenticated Unix domain socket control channel.
    let req = ControlRequest(verb: verb, targets: targets, fromAgent: fromAgent)
    if let reply = try SessionIPC.send(to: id, request: req) {
      if reply.incompatibleRoute == true {
        throw IncompatibleRouteChange()
      }
      if let message = reply.error {
        throw Failure(message)
      }
      if verb == "save", let savedID = reply.savedID {
        return try Job.load(savedID.uuidString).wait { !$0.active }
      }
      if let updated = reply.job {
        return updated
      }
      return try Job.load(id.uuidString)
    }

    // Fallback when worker is still in `.starting` (e.g., modal confirmation alert
    // open before ControlServer started listening): drop atomic control file.
    try JSONEncoder().encode(targets).write(
      to: folder.appendingPathComponent(verb),
      options: .atomic)
    let result = try wait {
      !$0.active
        || (verb == "switch" && ($0.targets == targets || $0.rejectedSwitch != rejectedSwitch))
        || (verb == "save" && $0.latestSave != latestSave)
    }
    if verb == "switch", result.rejectedSwitch != rejectedSwitch {
      throw IncompatibleRouteChange()
    }
    if verb == "save" {
      guard let saved = result.latestSave, saved != latestSave else {
        throw Failure("Save not confirmed. Check status for latestSave.")
      }
      return try Job.load(saved.uuidString).wait { !$0.active }
    }
    return result
  }
}
