import AVFoundation
import AppKit
import CoreAudio
import Foundation
import Ring
import os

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
  private var indicator: MenuBarIndicator?
  private var controlServer: SessionIPC.ControlServer?
  private var signals = [DispatchSourceSignal]()
  private let captureQueue = DispatchQueue(
    label: "io.github.jts-nyc.audioflow.capture", qos: .userInteractive)
  private var captureTimer: DispatchSourceTimer?
  private let captureState = OSAllocatedUnfairLock(initialState: CaptureState())
  private let pending = DispatchGroup()
  private let serving = DispatchSemaphore(value: 1)
  private var deliver = false
  private var lastCheck = -1
  private var finalized = false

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
    let lock = open(
      job.folder.appendingPathComponent("worker.lock").path,
      O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC,
      0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
      throw Failure("Session locked.")
    }
    defer { close(lock) }

    job.worker = getpid()
    job.workerBirth = af_birth(getpid())
    try job.store()

    do {
      let app = NSApplication.shared
      app.setActivationPolicy(.accessory)
      app.finishLaunching()
      indicator = MenuBarIndicator(job)

      for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { [weak self] in self?.indicator?.stop() }
        source.resume()
        signals.append(source)
      }

      // Agent-initiated app capture confirmation (when enabled in Settings -> Privacy).
      if job.agentInitiated == true, !job.targets.isEmpty,
        AgentPolicy.needsConfirmation(for: job.targets)
      {
        guard confirmAgentAppCapture(app: app, targets: job.targets) else {
          job.phase = .discarded
          try job.store()
          return
        }
      }

      // Hardware inputs ALWAYS require explicit interactive confirmation and mic TCC.
      if let input = job.input {
        guard confirmHardwareInput(app: app, input: input) else {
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
            targets: job.targets,
            publish: true,
            id: job.id.uuidString,
            plan: job.desktop?.route,
            hardware: job.input,
            split: job.isSplit,
            ioFrames: job.ioFrames))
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
            targets: [target],
            publish: false,
            id: job.id.uuidString,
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

      controlServer = try? SessionIPC.ControlServer(id: job.id, queue: .main) { [weak self] req in
        guard let self else { return ControlResponse(error: "Session ended.") }
        return self.handleControl(req, app: app)
      }

      job.phase = .live
      try job.store()

      let timer = Timer(timeInterval: 0.05, repeats: true) { [self] _ in
        do { try tick() } catch { fail(error) }
        if !job.active {
          wakeAppLoop(app)
        }
      }
      RunLoop.main.add(timer, forMode: .common)
      app.run()
      timer.invalidate()
      controlServer?.close()
      controlServer = nil
      if job.active { try finish() }
    } catch {
      fail(error)
    }
  }

  private func wakeAppLoop(_ app: NSApplication) {
    app.stop(nil)
    if let event = NSEvent.otherEvent(
      with: .applicationDefined,
      location: .zero,
      modifierFlags: [],
      timestamp: 0,
      windowNumber: 0,
      context: nil,
      subtype: 0,
      data1: 0,
      data2: 0)
    {
      app.postEvent(event, atStart: true)
    }
  }

  private func targetDisplayNames(_ targets: [Target]) -> String {
    targets.map { target in
      NSRunningApplication(processIdentifier: target.pid)?.localizedName
        ?? target.bundle
        ?? "PID \(target.pid)"
    }.joined(separator: ", ")
  }

  private func describeCaptureMode() -> String {
    if job.routing {
      return "a public device called " + job.routeName + " available to other Mac apps"
    } else if job.listening == true {
      return "a short audio clip shared with the connected agent and potentially its provider"
    } else if job.bufferSeconds > 0 {
      return "a rolling buffer of " + timeLabel(job.bufferSeconds)
    } else if job.desktop?.locale != nil {
      return job.desktop?.keepAudio == true
        ? "a local transcript and M4A audio"
        : "a local transcript without saving audio"
    } else {
      return "a local WAV file"
    }
  }

  private func confirmAgentAppCapture(app: NSApplication, targets: [Target]) -> Bool {
    let names = targetDisplayNames(targets)
    let bundles = targets.compactMap(\.bundle).filter { !$0.isEmpty }
    let canRemember = bundles.count == targets.count && !bundles.isEmpty

    let alert = NSAlert()
    alert.messageText = "Allow connected agent to capture \(names)?"
    alert.informativeText =
      "An MCP agent requested audio from \(names) for up to \(timeLabel(job.seconds)) into \(describeCaptureMode())."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Allow once")
    if canRemember {
      alert.addButton(withTitle: "Always allow")
    }
    app.activate(ignoringOtherApps: true)
    let deadline = Date().addingTimeInterval(90)
    let cancel = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
      if Date() > deadline || self?.requested("stop") == true { NSApp.abortModal() }
    }
    RunLoop.main.add(cancel, forMode: .modalPanel)
    let decision = alert.runModal()
    cancel.invalidate()
    if canRemember && decision == .alertThirdButtonReturn {
      AgentPolicy.approveBundles(bundles)
      return true
    }
    return decision == .alertSecondButtonReturn
  }

  private func confirmHardwareInput(app: NSApplication, input: InputSpec) -> Bool {
    let alert = NSAlert()
    alert.messageText = "Use \(job.desktop?.labels.last ?? input.name) for Audioflow?"
    alert.informativeText =
      "Capture from \(input.name) on channel\(input.channels.count == 1 ? "" : "s") \(input.channels.map(String.init).joined(separator: ", ")) for up to \(timeLabel(job.seconds)) into \(describeCaptureMode())."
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
    return decision == .alertSecondButtonReturn
  }

  private func handleControl(_ req: ControlRequest, app: NSApplication) -> ControlResponse {
    do {
      switch req.verb {
      case "stop":
        deliver = false
        try finish()
        wakeAppLoop(app)
        return ControlResponse(job: job)
      case "save":
        guard job.bufferSeconds > 0, job.listening != true else {
          return ControlResponse(error: "Save only applies to an armed rolling buffer.")
        }
        let savedID = try snapshot()
        return ControlResponse(job: job, savedID: savedID)
      case "switch":
        guard job.routing, !job.isSplit, !req.targets.isEmpty else {
          return ControlResponse(error: "Expected an active stereo route.")
        }
        if req.fromAgent {
          try AgentPolicy.authorizeCapture()
          if AgentPolicy.needsConfirmation(for: req.targets) {
            guard confirmAgentAppCapture(app: app, targets: req.targets) else {
              return ControlResponse(error: "App switch declined by user.")
            }
          }
        }
        do {
          try taps[0].change(to: req.targets)
          job.targets = req.targets
          job.warning = nil
          try job.store()
          return ControlResponse(job: job)
        } catch let error as IncompatibleRouteChange {
          job.rejectedSwitch = UUID()
          job.warning = error.localizedDescription
          try job.store()
          return ControlResponse(
            job: job,
            error: error.localizedDescription,
            incompatibleRoute: true)
        }
      default:
        return ControlResponse(error: "Unsupported control verb.")
      }
    } catch {
      return ControlResponse(job: job, error: error.localizedDescription)
    }
  }

  private func add(_ device: AudioHardwareDevice, file: String, selection: [Int] = []) throws {
    let number = inputs.count
    let labels = job.desktop?.labels ?? []
    let label = labels.indices.contains(number) ? labels[number] : file
    let suffix = job.desktop?.locale == nil ? "wav" : "m4a"
    let filename = job.desktop == nil ? file : "\(number + 1) · \(SaveRule.clean(label)).\(suffix)"
    let input = try TrackInput(
      device,
      url: job.mediaFolder.appendingPathComponent(filename),
      buffer: job.bufferSeconds,
      seconds: job.seconds,
      selection: selection,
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
    source.schedule(
      deadline: .now() + .milliseconds(6),
      repeating: .milliseconds(6),
      leeway: .milliseconds(1))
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
          for i in capturedPeaks.indices {
            state.peaks[i] = max(state.peaks[i], capturedPeaks[i])
          }
        }
      }
    } catch {
      captureState.withLock {
        if $0.error == nil { $0.error = error }
      }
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
      do { _ = try snapshot() } catch {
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
        job.rejectedSwitch = UUID()
        job.warning = error.localizedDescription
      }
      try job.store()
    }
    if lastCheck != elapsed {
      lastCheck = elapsed
      try runSecondChecks(elapsed: elapsed)
    }
  }

  private func runSecondChecks(elapsed: Int) throws {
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

  @discardableResult
  private func snapshot() throws -> UUID {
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
      at: saved.folder,
      withIntermediateDirectories: false,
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
    return saved.id
  }

  private func finish() throws {
    controlServer?.close()
    controlServer = nil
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

  private func finalizeResources() -> [String] {
    guard !finalized else { return [] }
    finalized = true
    controlServer?.close()
    controlServer = nil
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
      ([error.localizedDescription] + problems.filter { $0 != error.localizedDescription })
      .joined(separator: " ")
    try? job.store()
  }
}
