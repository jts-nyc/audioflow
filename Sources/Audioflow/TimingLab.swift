import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LabFile: Equatable, Identifiable {
  let url: URL
  let channels: Int
  var id: URL { url }
  var name: String { url.deletingPathExtension().lastPathComponent }
}

struct LabInput: Equatable {
  var url: URL?
  var channel = 1
  func lane() throws -> AudioLane {
    guard let url else { throw Failure("Choose a file for each input.") }
    return AudioLane(url: url, channel: channel)
  }
}

struct LabSetup: Equatable {
  enum Activity: String, CaseIterable {
    case phase = "Check phase"
    case calibrate = "Measure latency"
    case apply = "Correct a pair"
  }
  var activity: Activity = .phase
  var mode: SoundcheckMode = .drums
  var probe = true
  var a = LabInput()
  var b = LabInput()
  var left = LabInput()
  var right = LabInput()
  var bed = false
  var preserve = false
  var start = 0.0
  var seconds = 12.0
  var useProfile = false
  var flip = false
  var usesProbe: Bool { activity == .calibrate && probe }
  var locked: Bool {
    b.url.map { MicRole.protected($0.deletingPathExtension().lastPathComponent) } ?? false
  }
  var ready: Bool {
    guard b.url != nil, usesProbe || (a.url != nil && a != b) else { return false }
    if activity == .phase && bed { return left.url != nil && right.url != nil && left != right }
    if activity == .apply { return a.url != b.url }
    return true
  }
}

@MainActor
final class TimingLab: ObservableObject {
  @Published var setup = LabSetup() {
    didSet { if oldValue != setup { invalidate() } }
  }
  @Published var files = [LabFile]()
  @Published var busy = false
  @Published var error: String?
  @Published var notice: String?
  @Published var result: Soundcheck?
  @Published var calibration: Calibration?
  @Published var profile: CalibrationProfile? { didSet { invalidate() } }
  @Published var pathName = ""
  @Published var preview: Soundcheck.Preview?
  @Published var output: URL?
  @Published var playing: String?
  @Published var selected = 1 {
    didSet {
      if selected != oldValue {
        stop()
        preview = nil
        output = nil
      }
    }
  }
  private var player: AVAudioPlayer?
  private var playback: Task<Void, Never>?

  func invalidate() {
    stop()
    selected = 1
    result = nil
    calibration = nil
    preview = nil
    output = nil
    notice = nil
    error = nil
  }

  func stop() {
    playback?.cancel()
    playback = nil
    player?.stop()
    player = nil
    playing = nil
  }

  func play(_ name: String) {
    if name == playing {
      stop()
      return
    }
    guard let preview else { return }
    let time = player?.isPlaying == true ? player?.currentTime : nil
    stop()
    do {
      let next = try AVAudioPlayer(contentsOf: preview.folder.appendingPathComponent(name + ".wav"))
      if let time { next.currentTime = time }
      guard next.play() else { throw Failure("Playback is unavailable.") }
      player = next
      playing = name
      playback = Task { [weak self, weak next] in
        while !Task.isCancelled, next?.isPlaying == true {
          try? await Task.sleep(for: .milliseconds(120))
        }
        if !Task.isCancelled {
          self?.playing = nil
          self?.player = nil
        }
      }
    } catch { self.error = error.localizedDescription }
  }

  func chooseFiles() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.audio]
    panel.allowsMultipleSelection = true
    panel.prompt = "Add audio"
    if panel.runModal() == .OK { add(panel.urls) }
  }

  func add(_ urls: [URL], replace: Bool = false) {
    guard !busy else { return }
    do {
      var list = replace ? [] : files
      for url in urls where !list.contains(where: { $0.url == url }) {
        guard list.count < 32 else { throw Failure("Select up to 32 stems at a time.") }
        let file = try AVAudioFile(forReading: url)
        let channels = Int(file.processingFormat.channelCount)
        guard (1...64).contains(channels) else { throw Failure("Choose files with 1–64 channels.") }
        list.append(LabFile(url: url, channels: channels))
      }
      files = list
      if replace { setup = LabSetup() }
      if let first = list.first, setup.a.url == nil { setup.a = LabInput(url: first.url) }
      if let next = list.dropFirst().first, setup.b.url == nil { setup.b = LabInput(url: next.url) }
      if list.count == 1, let first = list.first {
        if setup.usesProbe {
          setup.b = LabInput(url: first.url)
        } else if first.channels > 1 {
          setup.b = LabInput(url: first.url, channel: 2)
        }
      }
      if let left = list.first(where: { MicRole.tokens($0.name).contains("ohl") }),
        let right = list.first(where: { MicRole.tokens($0.name).contains("ohr") })
      {
        setup.left = LabInput(url: left.url)
        setup.right = LabInput(url: right.url)
      }
      error = nil
    } catch { self.error = error.localizedDescription }
  }

  func pickFolder(_ prompt: String) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.prompt = prompt
    return panel.runModal() == .OK ? panel.url : nil
  }

  func loadProfile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    if panel.runModal() == .OK, let url = panel.url {
      do {
        profile = try CalibrationProfile.load(url)
        setup.useProfile = true
      } catch { self.error = error.localizedDescription }
    }
  }

  func saveProfile() {
    guard let calibration, let folder = pickFolder("Save calibration") else { return }
    do {
      let saved = CalibrationProfile(
        path: pathName, result: calibration,
        referenceChannel: setup.usesProbe ? 1 : setup.a.channel, returnChannel: setup.b.channel)
      output = try saved.export(in: folder)
      notice = "Calibration saved. Load it when checking the same path."
    } catch { self.error = error.localizedDescription }
  }

  func perform(_ work: @escaping () async throws -> Void) {
    guard !busy else { return }
    busy = true
    error = nil
    notice = nil
    stop()
    Task {
      defer { busy = false }
      do { try await work() } catch { self.error = error.localizedDescription }
    }
  }

  func makeProbe(rate: Int) {
    guard let folder = pickFolder("Save test signal") else { return }
    perform { [self] in
      let url = try await Task.detached { try CalibrationProbe.export(in: folder, rate: rate) }
        .value
      output = url
      notice = "Probe saved. Place it on the timeline and record the return from the same start."
    }
  }

  func measure() {
    let input = setup
    let activeProfile = profile
    invalidate()
    if input.activity == .apply {
      guard let activeProfile, let folder = pickFolder("Export aligned copies") else { return }
      perform { [self] in
        let job = try await Task.detached(priority: .utility) {
          let a = try input.a.lane()
          let b = try input.b.lane()
          return try activeProfile.corrected(a.url, b.url, in: folder, flip: input.flip)
        }.value
        output = job.folder
        notice =
          "Two new stems share \(job.frames) frames. The originals are unchanged. \(job.basis)"
      }
    } else if input.activity == .calibrate {
      perform { [self] in
        calibration = try await Task.detached(priority: .userInitiated) {
          let b = try input.b.lane().read(
            start: input.start, seconds: input.usesProbe ? 8 : input.seconds)
          let a =
            try input.usesProbe
            ? CalibrationProbe.generate(rate: b.rate)
            : input.a.lane().read(start: input.start, seconds: input.seconds)
          return try Calibration.measure(a, b, probe: input.usesProbe)
        }.value
      }
    } else {
      perform { [self] in
        result = try await Task.detached(priority: .userInitiated) {
          func read(_ inputFile: LabInput) throws -> Signal {
            try inputFile.lane().read(start: input.start, seconds: input.seconds)
          }
          let a = try read(input.a)
          let b = try read(input.b)
          var baseline = 0
          var baselineExact: Double? = nil
          if input.useProfile {
            guard let activeProfile else {
              throw Failure("Load a matching profile or turn off the baseline.")
            }
            let exact = try activeProfile.exactBaseline(
              rate: a.rate, reference: input.a.channel, target: input.b.channel)
            baselineExact = exact
            baseline = Int(exact.rounded())
          }
          return try Soundcheck(
            a, b, bed: input.bed ? (read(input.left), read(input.right)) : nil,
            mode: input.mode, protected: input.preserve || input.locked, baseline: baseline,
            baselineExact: baselineExact)
        }.value
      }
    }
  }

  func exportPreview() {
    guard let result, let folder = pickFolder("Save A/B previews") else { return }
    let index = selected
    perform { [self] in
      let rendered = try await Task.detached(priority: .utility) {
        try result.export(index, in: folder)
      }.value
      preview = rendered
      output = rendered.folder
      notice = "Saved four WAVs. \(rendered.stereoLayout)."
    }
  }
}
