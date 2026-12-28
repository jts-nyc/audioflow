import AVFoundation
import AppKit
import CoreAudio
import Foundation
import Ring

struct Job: Codable {
  enum Phase: String, Codable { case starting, live, finalizing, finished, discarded, failed }
  var id: UUID
  let routing: Bool
  var targets: [Target]
  let input: InputSpec?
  var parentID: UUID?
  var latestSave: UUID?
  var warning: String?
  let seconds: Int
  let bufferSeconds: Int
  var phase = Phase.starting
  var worker: Int32?
  var workerBirth: UInt64?
  var bufferBytes: Int?
  var began: Date?
  var tracks = [Track]()
  var error: String?
  var active: Bool { [.starting, .live, .finalizing].contains(phase) }

  static var root: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Audioflow/Takes", isDirectory: true)
  }

  var folder: URL { Self.root.appendingPathComponent(id.uuidString, isDirectory: true) }

  func store() throws {
    try JSONEncoder().encode(self).write(
      to: folder.appendingPathComponent("session.json"), options: .atomic)
  }

  static func load(_ id: String) throws -> Job {
    guard let uuid = UUID(uuidString: id) else { throw Failure("Expected a session UUID.") }
    let url = root.appendingPathComponent(uuid.uuidString).appendingPathComponent("session.json")
    guard var job = try? JSONDecoder().decode(Job.self, from: Data(contentsOf: url)),
      job.id == uuid
    else { throw Failure("Unknown session.") }
    if job.active, let pid = job.worker, let birth = job.workerBirth, af_birth(pid) != birth {
      job.phase = .failed
      job.error = "Worker exited unexpectedly. Check the session folder for partial audio."
    }
    return job
  }

  static func activeJobs() throws -> [Job] {
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: root.path)
      .compactMap { try? load($0) }.filter { $0.active }
  }

  static func validate(pids: [Int32], mic: Bool, seconds: Int, buffer: Int, routing: Bool) throws {
    guard (1...7200).contains(seconds), (0...600).contains(buffer), buffer <= seconds else {
      throw Failure("Use 1–7200 seconds and a buffer up to 600 seconds within that duration.")
    }
    guard pids.count <= 4, pids.allSatisfy({ $0 > 0 }), Set(pids).count == pids.count else {
      throw Failure("Select up to four unique positive PIDs.")
    }
    guard !pids.isEmpty || mic else {
      throw Failure("Choose at least one PID or explicitly request the mic.")
    }
    guard !routing || (!mic && buffer == 0) else { throw Failure("Routes only accept app PIDs.") }
  }

  static func launch(
    pids: [Int32], mic: Bool, seconds: Int, buffer: Int, routing: Bool, device: String?,
    channels: [Int]
  ) throws -> Job {
    guard !(mic && device != nil), channels.isEmpty || mic || device != nil else {
      throw Failure("Choose either --mic or --input NAME when selecting channels.")
    }
    let needsInput = mic || device != nil
    try validate(pids: pids, mic: needsInput, seconds: seconds, buffer: buffer, routing: routing)
    let job = Job(
      id: UUID(), routing: routing, targets: try pids.map(Target.resolve),
      input: needsInput ? try InputSpec.select(name: device, channels: channels) : nil,
      seconds: seconds, bufferSeconds: buffer)
    guard let executable = Bundle.main.executableURL,
      Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") != nil
    else {
      throw Failure("Use the app executable produced by scripts/build.sh for capture permissions.")
    }
    try FileManager.default.createDirectory(
      at: job.folder, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try job.store()
    let child = Process()
    child.executableURL = executable
    child.arguments = ["_worker", job.id.uuidString]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    do { try child.run() } catch {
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

  func request(_ verb: String, targets: [Target] = []) throws -> Job {
    guard phase == .live || phase == .starting else { throw Failure("Session is not active.") }
    if verb == "switch" {
      guard routing, phase == .live, !targets.isEmpty else {
        throw Failure("Expected an active route.")
      }
    } else if verb == "save" {
      guard phase == .live, bufferSeconds > 0 else {
        throw Failure("Save only applies to an armed rolling buffer.")
      }
    } else if verb != "stop" {
      throw Failure("Invalid action.")
    }
    try JSONEncoder().encode(targets).write(
      to: folder.appendingPathComponent(verb), options: .atomic)
    let result = try wait {
      !$0.active || (verb == "switch" && $0.targets == targets)
        || (verb == "save" && $0.latestSave != latestSave)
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

private final class Indicator: NSObject {
  let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  var action: String?
  let meter = NSMenuItem()
  init(_ job: Job) {
    super.init()
    let menu = NSMenu()
    func add(_ title: String, _ selector: Selector? = nil) {
      let row = NSMenuItem(title: title, action: selector, keyEquivalent: "")
      row.target = self
      menu.addItem(row)
    }
    add(
      job.routing
        ? "Audioflow Input • Public" : "Audioflow • " + String(job.id.uuidString.prefix(8)))
    menu.addItem(meter)
    menu.addItem(.separator())
    if job.bufferSeconds > 0 { add("Save last \(job.bufferSeconds)s", #selector(save)) }
    add(job.bufferSeconds > 0 ? "Discard unsaved audio and stop" : "Stop", #selector(stop))
    item.menu = menu
    update(job, elapsed: 0, peak: 0)
  }
  @objc func stop() { action = "stop" }
  @objc func save() { action = "save" }
  func update(_ job: Job, elapsed: Int, peak: Float) {
    let label = job.routing ? "Route" : (job.bufferSeconds > 0 ? "Buffer" : "Rec")
    let names =
      job.targets.map { ($0.bundle ?? "").isEmpty ? "PID \($0.pid)" : $0.bundle! }
      + (job.input.map { [$0.name] } ?? [])
    item.button?.title = String(format: "● %@ %02d:%02d", label, elapsed / 60, elapsed % 60)
    item.button?.toolTip = names.joined(separator: ", ")
    let level = peak > 0 ? String(format: "%.1f dBFS", 20 * log10(peak)) : "Silent"
    meter.title = names.joined(separator: ", ") + (job.routing ? "" : " • \(level)")
  }
}

final class Worker {
  private var job: Job
  private var taps = [Tap]()
  private var inputs = [TrackInput]()
  private var start: UInt64 = 0
  private var origin = ProcessInfo.processInfo.systemUptime
  private var indicator: Indicator?
  private var signals = [DispatchSourceSignal]()
  private let pending = DispatchGroup()
  private var lastCheck = -1

  init(_ job: Job) { self.job = job }

  func run() throws {
    guard job.phase == .starting, job.worker == nil else {
      throw Failure("Session already started.")
    }
    let lock = open(job.folder.appendingPathComponent("worker.lock").path, O_CREAT | O_RDWR, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure("Session locked.") }
    defer { close(lock) }
    job.worker = getpid()
    job.workerBirth = af_birth(getpid())
    try job.store()
    do {
      let app = NSApplication.shared
      app.setActivationPolicy(.accessory)
      app.finishLaunching()
      indicator = Indicator(job)
      for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { [weak self] in self?.indicator?.stop() }
        source.resume()
        signals.append(source)
      }
      if let input = job.input {
        let alert = NSAlert()
        alert.messageText = "Arm \(input.name) for Audioflow?"
        let mode =
          job.bufferSeconds > 0
          ? "a \(job.bufferSeconds)-second rolling buffer" : "a local WAV file"
        alert.informativeText =
          "Capture channels \(input.channels) for up to \(job.seconds) seconds into \(mode). An agent with the session ID can request a save and transcript."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Arm input")
        app.activate(ignoringOtherApps: true)
        let deadline = Date().addingTimeInterval(90)
        let cancel = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
          if Date() > deadline || self?.requested("stop") == true { NSApp.abortModal() }
        }
        RunLoop.main.add(cancel, forMode: .modalPanel)
        let decision = alert.runModal()
        cancel.invalidate()
        guard decision == .alertSecondButtonReturn else {
          throw Failure("Input capture cancelled.")
        }
        let gate = DispatchSemaphore(value: 0)
        AVCaptureDevice.requestAccess(for: .audio) { _ in gate.signal() }
        guard gate.wait(timeout: .now() + 60) == .success,
          AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        else {
          throw Failure(
            "Microphone permission required. Check System Settings → Privacy & Security.")
        }
      }
      if job.routing {
        taps.append(try Tap(targets: job.targets, publish: true, id: job.id.uuidString))
      } else {
        for target in job.targets {
          let tap = try Tap(targets: [target], publish: false, id: job.id.uuidString)
          taps.append(tap)
          try add(tap.device, file: "app-\(target.pid).wav")
        }
        if let input = job.input {
          try add(input.pinnedDevice(), file: "input.wav", selection: input.channels)
        }
      }
      if requested("stop") {
        for tap in taps { try tap.close() }
        job.phase = .discarded
        try job.store()
        return
      }
      if job.bufferSeconds > 0 {
        job.bufferBytes = inputs.reduce(0) {
          $0 + Int($1.rate) * $1.channels * 4 * job.bufferSeconds
        }
      }
      start = mach_absolute_time()
      origin = ProcessInfo.processInfo.systemUptime
      job.began = Date()
      try inputs.forEach { try $0.start() }
      job.phase = .live
      try job.store()
      let timer = Timer(timeInterval: 0.05, repeats: true) { [self] _ in
        do { try tick() } catch { fail(error) }
        if !job.active {
          app.stop(nil)
          if let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            subtype: 0, data1: 0, data2: 0)
          {
            app.postEvent(event, atStart: true)
          }
        }
      }
      RunLoop.main.add(timer, forMode: .common)
      app.run()
      timer.invalidate()
      if job.active { try finish() }
    } catch { fail(error) }
  }

  private func add(_ device: AudioHardwareDevice, file: String, selection: [Int] = []) throws {
    inputs.append(
      try TrackInput(
        device, url: job.folder.appendingPathComponent(file),
        buffer: job.bufferSeconds, seconds: job.seconds, selection: selection))
  }

  private func requested(_ action: String) -> Bool {
    indicator?.action == action
      || FileManager.default.fileExists(atPath: job.folder.appendingPathComponent(action).path)
  }

  private func tick() throws {
    let elapsed = Int(
      max(ProcessInfo.processInfo.systemUptime - origin, -(job.began?.timeIntervalSinceNow ?? 0)))
    try inputs.forEach { try $0.drain() }
    if requested("stop") || elapsed >= job.seconds {
      try finish()
      return
    }
    if job.bufferSeconds > 0 && requested("save") {
      if indicator?.action == "save" { indicator?.action = nil }
      let url = job.folder.appendingPathComponent("save")
      if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
      }
      do { try snapshot() } catch {
        job.warning = error.localizedDescription
        try job.store()
      }
    }
    if job.routing && requested("switch") {
      let url = job.folder.appendingPathComponent("switch")
      let next = try JSONDecoder().decode([Target].self, from: Data(contentsOf: url))
      try FileManager.default.removeItem(at: url)
      try taps[0].change(to: next)
      job.targets = next
      try job.store()
    }
    if lastCheck != elapsed {
      lastCheck = elapsed
      indicator?.update(job, elapsed: elapsed, peak: inputs.map(\.peak).max() ?? 0)
      do { try job.targets.forEach { try $0.verify() } } catch {
        job.warning = error.localizedDescription
        try finish()
        return
      }
      for input in inputs {
        if (try? input.device.isAlive) != true
          || (try? input.device.nominalSampleRate) != input.rate
        {
          job.warning =
            "Audio device disconnected or sample rate changed. Stopped without switching devices."
          try finish()
          return
        }
      }
    }
  }

  private func snapshot() throws {
    guard pending.wait(timeout: .now()) == .success else {
      throw Failure("Previous save still in progress.")
    }
    let captures = try inputs.map { try $0.snapshot(start: start) }
    var saved = job
    saved.id = UUID()
    saved.parentID = job.id
    saved.warning = nil
    saved.latestSave = nil
    saved.phase = .finalizing
    try FileManager.default.createDirectory(
      at: saved.folder, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    try saved.store()
    job.latestSave = saved.id
    job.warning = nil
    try job.store()
    DispatchQueue.global(qos: .userInitiated).async(group: pending) { [saved] in
      var result = saved
      do {
        result.tracks = try captures.map { try $0.write(to: saved.folder) }
        result.phase = .finished
      } catch {
        result.phase = .failed
        result.error = error.localizedDescription
      }
      try? result.store()
    }
  }

  private func finish() throws {
    inputs.forEach { $0.stop() }
    job.phase = .finalizing
    try job.store()
    for tap in taps { try tap.close() }
    for input in inputs {
      if let track = try input.finish(start: start) { job.tracks.append(track) }
    }
    pending.wait()
    job.phase = job.bufferSeconds > 0 ? .discarded : .finished
    try job.store()
  }

  private func fail(_ error: Error) {
    inputs.forEach { $0.stop() }
    for tap in taps { try? tap.close() }
    pending.wait()
    job.phase = .failed
    job.error = error.localizedDescription
    try? job.store()
  }
}
