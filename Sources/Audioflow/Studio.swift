import AppKit
import Speech
import SwiftUI

@MainActor
final class Studio: ObservableObject {
  @Published var prefs: Preferences { didSet { if !preview { prefs.store() } } }
  @Published var page: Workspace
  @Published var profileID: UUID
  @Published var apps = [Source]()
  @Published var hardware = [Device]()
  @Published var jobs = [Job]()
  @Published var now = Date()
  @Published var error: String?
  @Published var notice: String?
  @Published var busy = false
  @Published var draft: SourceSet?
  @Published var showSources = false
  @Published var editing: UUID?
  @Published var selectedTake: UUID?
  @Published var languages = [String]()
  @Published var speech = "Checking language…"
  @Published var ready = false
  @Published var installing = false
  @Published var liveText = ""
  @Published var processing = false
  let lab = TimingLab()
  let preview: Bool
  private var timer: Timer?
  private var polls = 0
  private var seen = Set<UUID>()

  init(preview: Bool = false) {
    self.preview = preview
    let settings = preview ? Preferences() : Preferences.load()
    prefs = settings
    page = settings.defaultPage
    profileID = settings.devices[0].id
    if !preview {
      refresh()
      refreshSessions()
      Task { await prepareSpeech() }
      timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
        Task { @MainActor in
          guard let self else { return }
          self.now = Date()
          self.polls += 1
          if self.polls % 5 == 0 { self.refresh() }
          if self.polls % 5 == 0 || self.jobs.contains(where: \.active) || self.busy {
            self.refreshSessions()
          }
        }
      }
    }
  }

  var index: Int { prefs.devices.firstIndex { $0.id == profileID } ?? 0 }
  var profile: DeviceProfile { prefs.devices[index] }
  var picks: SourceSet {
    get {
      switch page {
      case .buffer: return prefs.buffer
      case .meeting: return prefs.meeting
      case .record: return prefs.record
      default:
        if let draft { return draft }
        if let job = current {
          return SourceSet(
            apps: job.targets.map { AppChoice(target: $0, sources: apps) }, input: job.input?.name,
            inputUID: job.input?.uid, channels: job.input?.channels ?? [])
        }
        return profile.sources
      }
    }
    set {
      switch page {
      case .buffer: prefs.buffer = newValue
      case .meeting: prefs.meeting = newValue
      case .record: prefs.record = newValue
      default: if draft != nil { draft = newValue } else { prefs.devices[index].sources = newValue }
      }
    }
  }

  var output: SaveRule {
    get {
      switch page {
      case .buffer: prefs.bufferSave
      case .meeting: prefs.meetingSave
      default: prefs.recordSave
      }
    }
    set {
      switch page {
      case .buffer: prefs.bufferSave = newValue
      case .meeting: prefs.meetingSave = newValue
      default: prefs.recordSave = newValue
      }
    }
  }

  func active(_ section: Workspace, id: UUID? = nil) -> Job? {
    jobs.first {
      $0.active && $0.parentID == nil && $0.desktop?.workspace == section
        && (section != .route || $0.desktop?.route?.id == id)
    }
  }
  var current: Job? { active(page, id: profileID) }
  var takes: [Job] {
    jobs.filter {
      !$0.routing && !$0.active && $0.phase != .discarded
        && ($0.destination != nil || !$0.tracks.isEmpty)
    }
  }
  var inputDevice: Device? { hardware.first { $0.uid == picks.inputUID } }
  var availableInputs: [Device] {
    hardware.filter {
      ($0.inputChannels ?? 0) > 0 && $0.isAlive != false
        && !$0.uid.hasPrefix("io.github.jts-nyc.Audioflow.")
    }
  }

  func alias(_ name: String, uid: String? = nil) -> String {
    guard let key = uid ?? picks.inputUID,
      let label = prefs.aliases[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !label.isEmpty
    else { return name }
    return label
  }

  func refresh() {
    guard !preview else { return }
    do {
      hardware = try Device.list()
      apps = try Source.list().filter {
        $0.bundleID != Bundle.main.bundleIdentifier
          && ($0.outputActive || $0.name != nil || $0.bundleID?.isEmpty == false)
      }
      .sorted {
        $0.outputActive != $1.outputActive
          ? $0.outputActive
          : $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
      }
    } catch { self.error = error.localizedDescription }
  }

  private var loading = false
  func refreshSessions() {
    guard !loading, !preview else { return }
    loading = true
    Task {
      let list = await Task.detached { (try? Job.history()) ?? [] }.value
      loading = false
      for job in list where !job.active && !seen.contains(job.id) && job.desktop != nil {
        if polls > 0 {
          if let problem = job.error ?? job.warning {
            error = problem
          } else if job.phase == .finished && !job.routing {
            notice = "Saved " + job.mediaFolder.lastPathComponent
            selectedTake = job.id
          }
        }
        seen.insert(job.id)
      }
      jobs = list
      if let meeting = active(.meeting), meeting.ownsDestination, let dir = meeting.destination {
        liveText =
          (try? String(contentsOf: dir.appendingPathComponent("transcript.txt"), encoding: .utf8))
          ?? ""
      } else {
        liveText = ""
      }
    }
  }

  func select(_ section: Workspace, id: UUID? = nil) {
    page = section
    if let id { profileID = id }
    notice = nil
  }
  func nameDevice(_ id: UUID, name: String) {
    let clean = SaveRule.clean(name)
    guard
      !prefs.devices.contains(where: {
        $0.name.caseInsensitiveCompare(clean) == .orderedSame && $0.id != id
      }),
      !hardware.contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame })
    else {
      error = "This name is already in use."
      return
    }
    if let i = prefs.devices.firstIndex(where: { $0.id == id }) {
      prefs.devices[i].name = clean
    } else {
      prefs.devices.append(DeviceProfile(id: id, name: clean))
    }
    select(.route, id: id)
  }
  func duplicate(_ device: DeviceProfile) {
    var copy = device
    copy.id = UUID()
    let all = Set((prefs.devices.map(\.name) + hardware.map(\.name)).map { $0.lowercased() })
    let original = String(device.name.prefix(50))
    var n = 1
    repeat {
      copy.name = original + (n == 1 ? " copy" : " copy \(n)")
      n += 1
    } while all.contains(copy.name.lowercased())
    prefs.devices.append(copy)
    select(.route, id: copy.id)
  }

  func removeDevice() {
    guard current == nil, prefs.devices.count > 1 else { return }
    let i = index
    prefs.devices.remove(at: i)
    profileID = prefs.devices[0].id
  }
  func addApp(_ app: Source) {
    guard !picks.apps.contains(where: { resolved($0)?.pid == app.pid }) else { return }
    picks.apps.append(AppChoice(app))
  }
  func addHardware(_ device: Device) {
    let n = device.inputChannels ?? 0
    picks.input = device.name
    picks.inputUID = device.uid
    picks.channels = n > 0 ? Array(1...(page == .route ? n : min(2, n))) : []
  }
  func resolved(_ choice: AppChoice) -> Source? {
    if preview { return apps.first { $0.pid == choice.pid } }
    return choice.resolve(in: apps)
  }

  var issue: String? {
    if picks.enabled.isEmpty && picks.input == nil { return "Choose a source to begin." }
    if let offline = picks.enabled.first(where: { resolved($0) == nil }) {
      return "Open \(offline.name) and start playback, or remove it."
    }
    if picks.input != nil {
      guard inputDevice != nil else { return "Reconnect the selected input or choose another." }
      if picks.channels.isEmpty { return "Select at least one input channel." }
      if picks.channels.count > 8 { return "Choose an input with at most eight channels." }
      if page == .meeting && prefs.keepAudio && picks.channels.count > 2 {
        return "Choose one or two channels for M4A."
      }
    }
    if page == .meeting && !ready { return speech }
    return nil
  }

  func start() {
    guard !busy, issue == nil, current == nil else { return }
    let chosen = picks
    let pids = chosen.enabled.compactMap { resolved($0)?.pid }
    guard pids.count == chosen.enabled.count else {
      error = "A source changed. Refresh the list."
      return
    }
    var labels = chosen.enabled.map(\.name)
    if let device = chosen.input { labels.append(alias(device)) }
    let routing = page == .route
    let options = DesktopPlan(
      workspace: page, route: routing ? profile.plan : nil, save: routing ? nil : output,
      locale: page == .meeting ? prefs.locale : nil, keepAudio: page != .meeting || prefs.keepAudio,
      labels: labels, allowAgents: prefs.allowAgents)
    let buffer = page == .buffer ? prefs.history : 0
    let duration = max(prefs.limit, buffer)
    perform {
      try Job.launch(
        pids: pids, mic: false, seconds: duration, buffer: buffer, routing: routing,
        device: chosen.input, channels: chosen.channels, desktop: options, inputUID: chosen.inputUID
      )
    }
  }

  func action(_ job: Job, _ verb: String) {
    guard !busy else { return }
    if verb == "stop", job.bufferSeconds > 0, prefs.confirmStop {
      let alert = NSAlert()
      alert.messageText = "Discard the unsaved buffer?"
      alert.informativeText = "Previously saved moments will stay in your library."
      alert.addButton(withTitle: "Keep buffering")
      alert.addButton(withTitle: "Discard and stop")
      guard alert.runModal() == .alertSecondButtonReturn else { return }
    }
    perform { try job.request(verb) }
  }

  func applyMix(_ job: Job) {
    let pids = picks.enabled.compactMap { resolved($0)?.pid }
    guard pids.count == picks.enabled.count && !pids.isEmpty else {
      error = "Choose at least one available app."
      return
    }
    let confirmed = picks
    draft = nil
    showSources = false
    perform {
      let result = try job.request("switch", targets: pids.map(Target.resolve))
      guard result.phase == .live, result.targets.map(\.pid) == pids else {
        throw Failure("Source change was not confirmed.")
      }
      return result
    } success: { [weak self] in
      if let self,
        let idx = self.prefs.devices.firstIndex(where: { $0.id == job.desktop?.route?.id })
      {
        self.prefs.devices[idx].sources = confirmed
      }
    }
  }

  private func perform(_ action: @escaping @Sendable () throws -> Job, success: (() -> Void)? = nil)
  {
    busy = true
    notice = nil
    Task {
      do {
        let job = try await Task.detached(priority: .userInitiated, operation: action).value
        if job.phase == .failed { error = job.error } else { success?() }
        if let i = jobs.firstIndex(where: { $0.id == job.id }) {
          jobs[i] = job
        } else {
          jobs.insert(job, at: 0)
        }
      } catch { self.error = error.localizedDescription }
      busy = false
      refreshSessions()
    }
  }

  func prepareSpeech(install: Bool = false) async {
    guard #available(macOS 26, *), SpeechTranscriber.isAvailable else {
      speech = "Requires macOS 26 and a Mac with on-device speech support."
      return
    }
    let key = prefs.locale
    ready = false
    installing = true
    defer { installing = false }
    if languages.isEmpty {
      languages = await SpeechTranscriber.supportedLocales.map(\.identifier).sorted {
        languageName($0) < languageName($1)
      }
      if let match = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: key))
      {
        prefs.locale = match.identifier
      }
    }
    do {
      _ = try await SpeechFiles.module(prefs.locale, install: install)
      ready = true
      speech = "On-device speech is ready"
    } catch {
      speech = "Download the language to transcribe on this Mac."
      if install { self.error = error.localizedDescription }
    }
  }

  func chooseFolder() {
    let picker = NSOpenPanel()
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.canCreateDirectories = true
    picker.prompt = "Use folder"
    picker.directoryURL = URL(fileURLWithPath: output.directory)
    if picker.runModal() == .OK, let url = picker.url { output.directory = url.path }
  }

  func importAudio() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.audio]
    panel.prompt = "Transcribe"
    guard panel.runModal() == .OK, let file = panel.url else { return }
    let save = output
    let language = prefs.locale
    let allowAgents = prefs.allowAgents
    processing = true
    Task {
      defer { processing = false }
      do {
        let job = try await Task.detached(priority: .userInitiated) {
          var job = Job(
            id: UUID(), routing: false, targets: [], input: nil, seconds: 0, bufferSeconds: 0)
          let dir = try save.reserve(id: job.id)
          job.began = Date()
          job.desktop = DesktopPlan(
            workspace: .meeting, save: save, locale: language, keepAudio: false,
            allowAgents: allowAgents)
          job.destination = dir
          _ = try await SpeechFiles.process([(file, 0)], folder: dir, language: language)
          job.phase = .finished
          try FileManager.default.createDirectory(at: job.folder, withIntermediateDirectories: true)
          try job.store()
          return job
        }.value
        selectedTake = job.id
        select(.library)
        refreshSessions()
      } catch { self.error = error.localizedDescription }
    }
  }
}

func languageName(_ code: String) -> String {
  Locale.current.localizedString(forIdentifier: code) ?? code
}
func timeLabel(_ value: Int) -> String {
  if value >= 3600 && value % 3600 == 0 {
    return value == 3600 ? "1 hour" : "\(value / 3600) hours"
  }
  if value >= 60 && value % 60 == 0 { return value == 60 ? "1 minute" : "\(value/60) minutes" }
  return "\(value) seconds"
}
func clockLabel(_ value: Int) -> String {
  String(format: "%02d:%02d", max(value, 0) / 60, max(value, 0) % 60)
}
