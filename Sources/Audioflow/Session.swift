import AVFoundation
import AppKit
import CoreAudio
import Foundation
import Ring
import os

struct Job: Codable {
  enum Phase: String, Codable { case starting, live, finalizing, finished, discarded, failed }
  var id: UUID
  let routing: Bool
  var targets: [Target]
  let input: InputSpec?
  var listening: Bool?
  var desktop: DesktopPlan?
  var destination: URL?
  var mediaFolder: URL { destination ?? folder }
  var routeName: String { desktop?.route?.name ?? Tap.routeName }
  var visibleToAgents: Bool { desktop?.allowAgents ?? true }
  var createdAt: Date? = Date()
  var parentID: UUID?
  var ownsDestination: Bool {
    guard let destination else { return true }
    return (try? Data(contentsOf: destination.appendingPathComponent(".audioflow-id")))
      == Data(id.uuidString.utf8)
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
    let fd = open(folder.appendingPathComponent("worker.lock").path, O_RDONLY)
    guard fd >= 0 else { return errno == ENOENT }
    defer { close(fd) }
    return flock(fd, LOCK_EX | LOCK_NB) == 0
  }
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
  var isSplit: Bool { desktop?.route?.split ?? splitOutput ?? false }
  var sharedAppClock: Bool?
  var routeTiming: RouteTiming?
  var rejectedSwitch: UUID?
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
    if job.unclaimed {
      job.phase = .failed
      job.error = "Audioflow did not start. Try again."
    }
    if job.active, let pid = job.worker, let birth = job.workerBirth, af_birth(pid) != birth {
      job.phase = .failed
      job.error = "Worker exited unexpectedly. Check the session folder for partial audio."
    }
    return job
  }

  static func history() throws -> [Job] {
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: root.path).compactMap {
      try? load($0)
    }
    .sorted { ($0.began ?? .distantPast) > ($1.began ?? .distantPast) }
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
    channels: [Int], desktop: DesktopPlan? = nil, inputUID: String? = nil, audition: Pipe? = nil,
    split: Bool = false, ioFrames: Int? = nil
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
      pids: pids, mic: needsInput, seconds: seconds, buffer: buffer,
      routing: routing && desktop?.route == nil)
    var job = Job(
      id: UUID(), routing: routing, targets: try pids.map(Target.resolve),
      input: needsInput
        ? try InputSpec.select(name: device, channels: channels, uid: inputUID) : nil,
      seconds: seconds, bufferSeconds: buffer)
    job.ioFrames = ioFrames ?? desktop?.route?.ioFrames
    if audition != nil {
      guard !routing, seconds == buffer, seconds <= 15, pids.count + (needsInput ? 1 : 0) == 1,
        (job.input?.channels.count ?? 0) <= 2
      else { throw Failure("Choose one app or one input with one or two channels.") }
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
      at: job.folder, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try job.store()
    let child = Process()
    child.executableURL = executable
    child.arguments = ["_worker", job.id.uuidString]
    child.standardInput = FileHandle.nullDevice
    if let audition {
      child.standardOutput = audition
    } else {
      child.standardOutput = FileHandle.nullDevice
    }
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
      guard routing, !isSplit, !self.targets.isEmpty, phase == .live,
        !targets.isEmpty
      else {
        throw Failure("Expected an active route.")
      }
    } else if verb == "save" {
      guard listening != true, phase == .live, bufferSeconds > 0 else {
        throw Failure("Save only applies to an armed rolling buffer.")
      }
    } else if verb != "stop" {
      throw Failure("Invalid action.")
    }
    try JSONEncoder().encode(targets).write(
      to: folder.appendingPathComponent(verb), options: .atomic)
    let result = try wait {
      !$0.active
        || (verb == "switch" && ($0.targets == targets || $0.rejectedSwitch != rejectedSwitch))
        || (verb == "save" && $0.latestSave != latestSave)
    }
    if verb == "switch", result.rejectedSwitch != rejectedSwitch { throw IncompatibleRouteChange() }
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
  private var displayedTargets = [Target]()
  private var names = ""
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
        ? job.routeName + " • Public" : job.desktop?.workspace.title ?? "Audioflow")
    add("Open Audioflow", #selector(reopen))
    menu.addItem(meter)
    menu.addItem(.separator())
    if job.listening == true {
      add("Cancel listening", #selector(stop))
    } else if job.bufferSeconds > 0 {
      add("Save last " + timeLabel(job.bufferSeconds), #selector(save))
      menu.addItem(.separator())
      let discard = NSMenuItem(title: "Stop buffering", action: nil, keyEquivalent: "")
      let submenu = NSMenu()
      let confirm = NSMenuItem(
        title: "Discard unsaved audio and stop", action: #selector(stop), keyEquivalent: "")
      confirm.target = self
      submenu.addItem(confirm)
      discard.submenu = submenu
      menu.addItem(discard)
    } else {
      add("Stop", #selector(stop))
    }
    item.menu = menu
    update(job, elapsed: 0, peak: 0)
  }
  @objc func reopen() {
    if let bundle = Bundle.main.bundleIdentifier,
      let gui = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first(
        where: { $0.activationPolicy == .regular })
    {
      gui.unhide()
      gui.activate(options: [.activateAllWindows])
    } else if let url = Bundle.main.executableURL {
      let process = Process()
      process.executableURL = url
      process.arguments = ["gui"]
      try? process.run()
    }
  }
  @objc func stop() { action = "stop" }
  @objc func save() { action = "save" }
  func update(_ job: Job, elapsed: Int, peak: Float) {
    let label =
      job.routing
      ? "Route"
      : job.listening == true
        ? "Listen"
        : (job.desktop?.locale != nil ? "Notes" : job.bufferSeconds > 0 ? "Buffer" : "Rec")
    if displayedTargets != job.targets || names.isEmpty {
      displayedTargets = job.targets
      var labels = job.targets.map { target in
        NSRunningApplication(processIdentifier: target.pid)?.localizedName
          ?? "Process \(target.pid)"
      }
      if let input = job.input { labels.append(job.desktop?.labels.last ?? input.name) }
      names = labels.joined(separator: ", ")
      item.button?.toolTip = names
    }
    item.button?.title = String(format: "● %@ %02d:%02d", label, elapsed / 60, elapsed % 60)
    let level = peak > 0 ? String(format: "%.1f dBFS", 20 * log10(peak)) : "Silent"
    meter.title = names + (job.routing ? "" : " • \(level)")
  }
}

final class Worker {
  private struct CaptureState {
    var peaks: [Float] = []
    var error: Error?
  }

  private var job: Job
  private var taps = [Tap]()
  private var inputs = [TrackInput]()
  private var start: UInt64 = 0
  private var origin = ProcessInfo.processInfo.systemUptime
  private var live: SpeechGroup?
  private var indicator: Indicator?
  private var signals = [DispatchSourceSignal]()
  private let captureQueue = DispatchQueue(
    label: "io.github.jts-nyc.audioflow.capture", qos: .userInteractive)
  private var captureTimer: DispatchSourceTimer?
  private let captureState = OSAllocatedUnfairLock(initialState: CaptureState())
  private let pending = DispatchGroup()
  private let serving = DispatchSemaphore(value: 1)
  private var deliver = false
  private var lastCheck = -1

  private let requests: [String: String]

  init(_ job: Job) {
    self.job = job
    let folder = job.folder
    requests = Dictionary(
      uniqueKeysWithValues: ["stop", "preview-request", "save", "switch"].map {
        ($0, folder.appendingPathComponent($0).path)
      })
  }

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
        alert.messageText = "Use \(job.desktop?.labels.last ?? input.name) for Audioflow?"
        let mode: String
        if job.routing {
          mode = "a public device called " + job.routeName + " available to other Mac apps"
        } else if job.listening == true {
          mode = "a short audio clip shared with the connected agent and potentially its provider"
        } else if job.bufferSeconds > 0 {
          mode = "a rolling buffer of " + timeLabel(job.bufferSeconds)
        } else if job.desktop?.locale != nil {
          mode =
            job.desktop?.keepAudio == true
            ? "a local transcript and M4A audio" : "a local transcript without saving audio"
        } else {
          mode = "a local WAV file"
        }
        alert.informativeText =
          "Capture from \(input.name) on channel\(input.channels.count == 1 ? "" : "s") \(input.channels.map(String.init).joined(separator: ", ")) for up to \(timeLabel(job.seconds)) into \(mode)."
          + (job.visibleToAgents ? " Connected agents may control this session." : "")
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
          job.phase = .discarded
          try job.store()
          return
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
        taps.append(
          try Tap(
            targets: job.targets, publish: true, id: job.id.uuidString, plan: job.desktop?.route,
            hardware: job.input, split: job.isSplit, ioFrames: job.ioFrames))
        job.routeTiming = try RouteTiming(tap: taps[0])
      } else {
        if let save = job.desktop?.save, job.bufferSeconds == 0 {
          job.destination = try save.reserve(id: job.id)
          try job.store()
        }
        if job.desktop?.locale != nil {
          guard #available(macOS 26, *) else { throw SpeechFiles.unsupported }
          live = LiveSpeech(folder: job.mediaFolder, takeID: job.id)
        }
        for target in job.targets {
          let tap = try Tap(
            targets: [target], publish: false, id: job.id.uuidString,
            followOutputClock: job.desktop?.locale == nil && job.listening != true,
            ioFrames: job.ioFrames)
          taps.append(tap)
          try add(tap.device, file: "app-\(target.pid).wav")
        }
        if let first = taps.first?.sourceDevice {
          job.sharedAppClock = taps.allSatisfy { $0.sourceDevice == first }
        } else if !taps.isEmpty {
          job.sharedAppClock = false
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
      captureState.withLock { $0.peaks = Array(repeating: 0, count: inputs.count) }
      try inputs.forEach {
        $0.sessionStart = start
        try $0.start()
      }
      if !inputs.isEmpty { startCaptureLoop() }
      if job.routing { job.checkClocks() }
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
    let number = inputs.count
    let labels = job.desktop?.labels ?? []
    let label = labels.indices.contains(number) ? labels[number] : file
    let suffix = job.desktop?.locale == nil ? "wav" : "m4a"
    let filename = job.desktop == nil ? file : "\(number+1) · \(SaveRule.clean(label)).\(suffix)"
    let input = try TrackInput(
      device, url: job.mediaFolder.appendingPathComponent(filename),
      buffer: job.bufferSeconds, seconds: job.seconds, selection: selection,
      keepAudio: job.desktop?.keepAudio ?? true)
    if let live, let locale = job.desktop?.locale {
      input.speech = try live.input(
        label: label, rate: input.rate, channels: input.channels, language: locale)
    }
    inputs.append(input)
  }

  private func requested(_ action: String) -> Bool {
    indicator?.action == action
      || requests[action].map { access($0, F_OK) == 0 } == true
  }

  private func startCaptureLoop() {
    let source = DispatchSource.makeTimerSource(queue: captureQueue)
    source.schedule(deadline: .now() + .milliseconds(6), repeating: .milliseconds(6), leeway: .milliseconds(1))
    source.setEventHandler { [weak self] in
      self?.drainOnCaptureQueue()
    }
    captureTimer = source
    source.resume()
  }

  private func stopCaptureLoop() {
    if let timer = captureTimer {
      timer.cancel()
      captureTimer = nil
    }
  }

  /// Exclusively owns mutable TrackInput state (ring drains, slabs, clocks,
  /// disk/speech submission). Never calls back onto main synchronously.
  private func drainOnCaptureQueue() {
    if captureState.withLock({ $0.error != nil }) { return }
    do {
      try live?.check()
      var localPeaks = [Float](repeating: 0, count: inputs.count)
      for (i, input) in inputs.enumerated() {
        try input.drain()
        localPeaks[i] = input.peak
      }
      let capturedPeaks = localPeaks
      captureState.withLock { state in
        if state.peaks.count != capturedPeaks.count {
          state.peaks = capturedPeaks
        } else {
          for i in capturedPeaks.indices { state.peaks[i] = max(state.peaks[i], capturedPeaks[i]) }
        }
      }
    } catch {
      captureState.withLock { if $0.error == nil { $0.error = error } }
    }
  }

  private func tick() throws {
    let elapsed = Int(
      max(ProcessInfo.processInfo.systemUptime - origin, -(job.began?.timeIntervalSinceNow ?? 0)))
    if lastCheck != elapsed && !job.ownsDestination {
      throw Failure("Save folder moved during capture.")
    }
    if let error = captureState.withLock({ $0.error }) { throw error }
    let stopping = requested("stop")
    if stopping || elapsed >= job.seconds {
      deliver = !stopping && job.listening == true
      try finish()
      return
    }
    if job.bufferSeconds > 0 && job.listening != true && job.visibleToAgents
      && requested("preview-request")
    {
      serveWindow()
    }
    if job.bufferSeconds > 0 && job.listening != true && requested("save") {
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
      do {
        try taps[0].change(to: next)
        job.targets = next
        job.warning = nil
      } catch let error as IncompatibleRouteChange {
        // The preflight failed before setDescription. Keep the old route live.
        job.rejectedSwitch = UUID()
        job.warning = error.localizedDescription
      }
      try job.store()
    }
    if lastCheck != elapsed {
      lastCheck = elapsed
      let currentPeaks = captureState.withLock { state -> [Float] in
        let copy = state.peaks
        state.peaks = Array(repeating: 0, count: inputs.count)
        return copy
      }
      indicator?.update(job, elapsed: elapsed, peak: currentPeaks.max() ?? 0)
      if !inputs.isEmpty {
        let updateMeter = job.desktop != nil && job.peaks != currentPeaks
        if updateMeter { job.peaks = currentPeaks }
        let previous = job.timingNotice
        job.captureClocks = captureQueue.sync { inputs.map(\.timing) }
        job.checkClocks()
        // Check every second. Flush faults immediately and avoid continuous
        // metadata writes to disk on unchanged, memory-only CLI buffers.
        if updateMeter || previous != job.timingNotice || elapsed <= 1 || elapsed % 5 == 0 {
          try job.store()
        }
      }
      do {
        try job.targets.forEach { try $0.verify() }
        try taps.forEach { try $0.checkSourceClock() }
      } catch {
        job.warning = error.localizedDescription
        try finish()
        return
      }
      if job.routing, let original = job.routeTiming {
        guard var format = try? RouteTiming(tap: taps[0]) else {
          job.warning = "Virtual input is unavailable."
          try finish()
          return
        }
        format.changed =
          original.changed || format.sampleRate != original.sampleRate
          || format.bufferFrames != original.bufferFrames
        if format != original {
          job.routeTiming = format
          job.checkClocks()
          try job.store()
        }
      }
      if job.routing, let hardware = job.input, (try? hardware.pinnedDevice()) == nil {
        job.warning = "The selected input disconnected."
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

  // Keep only immutable block references on the capture owner. Selection,
  // mixing and pipe backpressure run at utility priority. At most one request per worker.
  private func serveWindow() {
    guard serving.wait(timeout: .now()) == .success else { return }
    let url = job.folder.appendingPathComponent("preview-request")
    guard let bytes = try? Data(contentsOf: url), bytes.count <= 2048,
      let request = try? JSONDecoder().decode(RecallWindow.self, from: bytes)
    else {
      serving.signal()
      return
    }
    try? FileManager.default.removeItem(at: url)
    let snapshots: Result<[Snapshot], Error> = captureQueue.sync {
      self.drainOnCaptureQueue()
      return Result {
        if let error = self.captureState.withLock({ $0.error }) { throw error }
        var result = try request.select(self.inputs, origin: self.start)
        if request.mix, self.job.sharedAppClock == true {
          let clocks = result.prefix(self.job.targets.count).compactMap { $0.archive?.clock }
          if clocks.count == self.job.targets.count, let offsets = TrackClock.sharedOffsets(clocks)
          {
            for i in offsets.indices { result[i].offset = offsets[i] }
          }
        }
        return result
      }
    }
    DispatchQueue.global(qos: .utility).async(group: pending) { [job, serving] in
      defer { serving.signal() }
      let result = Result { try request.render(snapshots.get()) }
      ExcerptPipe.respond(job: job, token: request.token, result: result)
    }
  }

  private func snapshot() throws {
    guard pending.wait(timeout: .now()) == .success else {
      throw Failure("Previous save still in progress.")
    }
    let captures: [Snapshot] = try captureQueue.sync {
      self.drainOnCaptureQueue()
      if let error = self.captureState.withLock({ $0.error }) { throw error }
      return try self.inputs.map { try $0.snapshot(start: self.start) }
    }
    var saved = job
    saved.id = UUID()
    saved.parentID = job.id
    saved.began = Date()
    saved.destination = try job.desktop?.save?.reserve(id: saved.id)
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
        result.tracks = try captures.map { try $0.write(to: saved.mediaFolder) }
        result.captureClocks = nil
        result.checkClocks()
        result.phase = .finished
      } catch {
        result.phase = .failed
        result.error = error.localizedDescription
      }
      try? result.store()
    }
  }

  private func finish() throws {
    stopCaptureLoop()
    inputs.forEach { $0.stop() }
    job.phase = .finalizing
    try job.store()
    if deliver, let input = inputs.first {
      let clip: Clip = try captureQueue.sync {
        try input.drain()
        let snap = try input.snapshot(start: self.start)
        return try snap.excerpt(start: snap.offset, seconds: snap.end - snap.offset, channel: nil)
      }
      try FileHandle.standardOutput.write(contentsOf: ExcerptPipe.encode(.success(clip)))
    }
    let problems = finalizeResources()
    if !problems.isEmpty {
      let details = problems.joined(separator: " ")
      if job.tracks.isEmpty
        && !(job.ownsDestination
          && FileManager.default.fileExists(
            atPath: job.mediaFolder.appendingPathComponent("transcript.txt").path))
      {
        throw Failure(details)
      }
      job.warning = details
    }
    job.checkClocks()
    job.phase = job.bufferSeconds > 0 ? .discarded : .finished
    try job.store()
  }

  private var finalized = false
  private func finalizeResources() -> [String] {
    guard !finalized else { return [] }
    finalized = true
    stopCaptureLoop()
    inputs.forEach { $0.stop() }
    var problems = [String]()
    let finished: (tracks: [Track], clocks: [TrackClock], problems: [String], warning: String?) =
      captureQueue.sync {
        var tracks = [Track]()
        var localProblems = [String]()
        var speechWarning: String?
        for input in self.inputs {
          do {
            if let track = try input.finish(start: self.start) { tracks.append(track) }
            if let warning = input.finishWarning { localProblems.append(warning) }
          } catch { localProblems.append(error.localizedDescription) }
        }
        let clocks = tracks.isEmpty ? self.inputs.map(\.timing) : []
        if self.job.ownsDestination {
          do { speechWarning = try self.live?.finish() } catch {
            localProblems.append(error.localizedDescription)
          }
        }
        return (tracks, clocks, localProblems, speechWarning)
      }
    for tap in taps {
      do { try tap.close() } catch { problems.append(error.localizedDescription) }
    }
    job.tracks.append(contentsOf: finished.tracks)
    problems.append(contentsOf: finished.problems)
    job.captureClocks = finished.clocks.isEmpty ? nil : finished.clocks
    if let warning = finished.warning { job.warning = warning }
    pending.wait()
    return problems
  }
  private func fail(_ error: Error) {
    let problems = finalizeResources()
    job.phase = .failed
    job.error =
      ([error.localizedDescription] + problems.filter { $0 != error.localizedDescription }).joined(
        separator: " ")
    try? job.store()
  }
}
