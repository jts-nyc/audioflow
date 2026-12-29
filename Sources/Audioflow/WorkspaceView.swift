import SwiftUI

struct WorkspaceView: View {
  @EnvironmentObject var s: Studio
  var routing: Bool { s.page == .route }
  var canSwitch: Bool {
    routing && s.current?.phase == .live && !s.profile.split && s.current?.targets.isEmpty == false
  }
  var subtitle: String {
    switch s.page {
    case .route: "Combine sound sources into an input other apps can use."
    case .meeting: "Capture and transcribe meetings, lectures, or audio files locally."
    case .record: "Save a separate, full-quality WAV for each source."
    default: "Save the last few moments without recording the whole session."
    }
  }
  var startTitle: String {
    switch s.page {
    case .route: "Start routing"
    case .record: "Start recording"
    case .meeting: "Start transcription"
    default: "Arm buffer"
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text(routing ? s.profile.name : s.page.title).font(.system(size: 25, weight: .bold))
              .lineLimit(1)
            if routing {
              Button {
                s.editing = s.profileID
              } label: {
                Image(systemName: "pencil").font(.title3)
              }
              .buttonStyle(.plain).foregroundStyle(.secondary).help("Rename device").disabled(
                s.current != nil)
            }
          }
          Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
        }
        Spacer(minLength: 18)
        if let job = s.current {
          VStack(alignment: .trailing, spacing: 4) {
            Text(job.phase.rawValue.capitalized).font(.callout.bold()).foregroundStyle(Color.flow)
            if let peak = job.peaks?.max() {
              Text(peak > 0.00001 ? String(format: "%.0f dBFS", 20 * log10(peak)) : "No signal")
                .font(.caption.monospacedDigit()).foregroundStyle(
                  peak > 0.00001 ? Color.secondary : .orange)
            }
            if let began = job.began {
              Text(clockLabel(Int(s.now.timeIntervalSince(began)))).monospacedDigit()
            }
          }
        } else if s.page == .meeting {
          Button {
            s.importAudio()
          } label: {
            Label(
              s.processing ? "Transcribing…" : "Import audio", systemImage: "square.and.arrow.down")
          }
          .disabled(s.processing || !s.ready).help(
            s.ready ? "Transcribe an existing audio file" : s.speech)
          Button {
            s.refresh()
          } label: {
            Image(systemName: "arrow.clockwise")
          }.buttonStyle(.borderless).help("Refresh sources")
        } else {
          Button {
            s.refresh()
          } label: {
            Image(systemName: "arrow.clockwise").frame(width: 22, height: 22)
          }
          .buttonStyle(.borderless).help("Refresh sources")
        }
      }.padding(.horizontal, 28).padding(.top, 25).padding(.bottom, 20)

      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if let warning = s.current?.timingNotice {
            Label(warning, systemImage: "clock.badge.exclamationmark")
              .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
          }
          if routing {
            RouteEditor(canSwitch: canSwitch)
          } else {
            if s.page == .buffer { BufferStrip() }
            if s.page == .meeting, let job = s.current {
              TranscriptPreview(job: job)
            }
            SourceList(allowApps: s.current == nil && !s.busy)
            if s.page == .meeting { SpeechOptions().disabled(s.current != nil || s.busy) }
            if let job = s.current {
              if let save = job.desktop?.save {
                Label(
                  (job.destination?.path ?? save.directory).replacingOccurrences(
                    of: NSHomeDirectory(), with: "~"), systemImage: "folder"
                )
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
              }
            } else {
              DestinationView().disabled(s.busy)
            }
          }
        }.padding(.horizontal, 28).padding(.bottom, 22)
      }
      Divider()
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          if let notice = s.notice {
            Button {
              s.select(.library)
            } label: {
              Label(notice, systemImage: "checkmark.circle.fill").lineLimit(1)
            }
            .buttonStyle(.plain).foregroundStyle(Color.flow)
          } else if let job = s.current {
            Text(
              job.phase == .starting
                ? "Waiting for permission or audio…"
                : job.phase == .finalizing
                  ? "Finishing files…" : "Auto-stop after \(timeLabel(job.seconds))")
          } else if let issue = s.issue {
            Text(issue).foregroundStyle(.secondary).lineLimit(2)
          } else {
            Text(
              routing
                ? "Visible to other apps while active"
                : s.page == .meeting && !s.prefs.keepAudio
                  ? "Text only · No audio file" : "Ready to capture")
          }
          if s.current == nil { DurationMenu() }
        }.font(.callout)
        Spacer()
        if s.busy { ProgressView().controlSize(.small) }
        if let job = s.current {
          if s.page == .buffer {
            ActionButton(
              title:
                "Save last \(clockLabel(min(job.bufferSeconds,max(1,Int(s.now.timeIntervalSince(job.began ?? s.now))))))",
              icon: "square.and.arrow.down"
            ) { s.action(job, "save") }.disabled(s.busy || job.phase != .live)
          }
          ActionButton(title: "Stop", icon: "stop.fill", stop: true) { s.action(job, "stop") }
            .disabled(s.busy || job.phase == .finalizing)
        } else {
          ActionButton(title: startTitle, icon: routing ? "play.fill" : s.page.symbol) { s.start() }
            .disabled(s.busy || s.issue != nil || s.processing)
        }
      }.padding(.horizontal, 28).frame(height: 76).background(.bar)
    }
  }
}

struct DurationMenu: View {
  @EnvironmentObject var s: Studio
  var body: some View {
    Menu {
      ForEach([300, 900, 1800, 3600, 5400, 7200], id: \.self) { n in
        Button(timeLabel(n)) { s.prefs.limit = n }
          .disabled(s.page == .buffer && s.prefs.history > n)
      }
    } label: {
      Label(
        "Auto-stop after "
          + timeLabel(s.page == .buffer ? max(s.prefs.limit, s.prefs.history) : s.prefs.limit),
        systemImage: "timer"
      )
      .font(.caption).foregroundStyle(.secondary)
    }.menuStyle(.borderlessButton).fixedSize()
  }
}

private struct RouteEditor: View {
  @EnvironmentObject var s: Studio
  let canSwitch: Bool
  var total: Int {
    s.picks.channels.count
      + (s.profile.split ? s.picks.enabled.count * 2 : (s.picks.enabled.isEmpty ? 0 : 2))
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(alignment: .center, spacing: 0) {
        SourceList(allowApps: s.current == nil || canSwitch)
          .frame(maxWidth: .infinity)
        Color.clear.frame(width: 68, height: 1)
        VStack(alignment: .leading, spacing: 16) {
          HStack {
            Image(systemName: "waveform").font(.title3)
            Text("VIRTUAL INPUT").font(.system(size: 10, weight: .bold)).tracking(1.1)
            Spacer()
            Circle().fill(s.current?.phase == .live ? Color.mint : .white.opacity(0.3)).frame(
              width: 8, height: 8)
          }.foregroundStyle(Color.mint)
          Text(s.profile.name).font(.system(size: 19, weight: .semibold)).lineLimit(2)
          if total == 0 {
            Text("Add a source to connect your audio.").font(.callout).foregroundStyle(
              .white.opacity(0.72))
          } else {
            let hw = s.picks.channels.count
            VStack(alignment: .leading, spacing: 8) {
              if let device = s.picks.input { channel(1, hw, s.alias(device)) }
              if s.profile.split {
                ForEach(Array(s.picks.enabled.enumerated()), id: \.element.id) { i, choice in
                  channel(hw + i * 2 + 1, hw + i * 2 + 2, choice.name)
                }
              } else if !s.picks.enabled.isEmpty {
                channel(hw + 1, hw + 2, "Stereo mix")
              }
            }
          }
          Divider().overlay(.white.opacity(0.15))
          Text(s.current == nil ? "Off" : s.current!.phase.rawValue.capitalized)
            .foregroundStyle(s.current == nil ? .white.opacity(0.7) : Color.mint)
            .font(.callout.weight(.medium))
        }.padding(18).foregroundStyle(.white).frame(width: 228)
          .background(
            LinearGradient(
              colors: [Color(red: 0.23, green: 0.26, blue: 0.21), .ink], startPoint: .topLeading,
              endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 16))
      }.overlayPreferenceValue(Ports.self) { ports in
        GeometryReader { proxy in
          Canvas { context, _ in
            for (key, pin) in ports where key.hasPrefix("in-") {
              guard let anchor = ports["out-" + key.split(separator: "-")[1]] else { continue }
              let a = proxy[pin]
              let b = proxy[anchor]
              let l = CGPoint(x: a.maxX + 16, y: a.midY)
              let r = CGPoint(x: b.minX - 18, y: b.midY)
              let half = (l.x + r.x) / 2
              var path = Path()
              path.move(to: l)
              path.addCurve(
                to: r, control1: CGPoint(x: half, y: l.y), control2: CGPoint(x: half, y: r.y))
              let tint =
                key.hasPrefix("in-1") ? Color.flow : Color(red: 0.94, green: 0.45, blue: 0.13)
              context.stroke(path, with: .color(tint), lineWidth: 2)
              for point in [l, r] {
                context.fill(
                  Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)),
                  with: .color(tint))
              }
            }
          }
        }.allowsHitTesting(false)
      }.padding(.vertical, 8)
      VStack(alignment: .leading, spacing: 10) {
        Text("App channels").font(.headline)
        HStack(spacing: 10) {
          ForEach([false, true], id: \.self) { split in
            let selected = split == s.profile.split
            Button {
              s.prefs.devices[s.index].split = split
            } label: {
              HStack {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                Text(split ? "Separate pairs" : "Stereo mix").fontWeight(.medium)
                Spacer()
                Image(systemName: split ? "rectangle.split.2x1" : "arrow.triangle.merge")
              }.padding(12).foregroundStyle(selected ? Color.flow : Color.secondary)
                .background(
                  selected ? Color.flow.opacity(0.08) : .clear,
                  in: RoundedRectangle(cornerRadius: 9)
                )
                .overlay(
                  RoundedRectangle(cornerRadius: 9).stroke(
                    selected ? Color.flow : .rule, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityValue(selected ? "Selected" : "Off")
          }
        }.disabled(s.current != nil || s.busy)
        Text(
          s.profile.split
            ? "Give each app its own left and right channels for multitrack recording."
            : "Combine all selected apps on one stereo pair. Your usual playback stays on."
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if s.picks.input != nil {
          Label(
            "All hardware inputs come first as separate channels. They aren’t mixed with app audio.",
            systemImage: "info.circle"
          )
          .font(.callout).foregroundStyle(.secondary)
        }
      }.frame(maxWidth: .infinity, alignment: .leading).tile()
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: "headphones").font(.title2).foregroundStyle(Color.flow)
        VStack(alignment: .leading, spacing: 5) {
          Text("Use it in another app").font(.headline)
          Text(
            "Start routing, then choose “\(s.profile.name)” as the microphone or input in your receiving app. Keep playback on headphones to avoid echo."
          )
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
      }.padding(6)
    }
  }
  func channel(_ from: Int, _ to: Int, _ title: String) -> some View {
    HStack {
      Text(from == to ? "\(from)" : "\(from)–\(to)").font(
        .system(size: 12, weight: .semibold, design: .monospaced)
      ).foregroundStyle(Color.mint).frame(width: 40, height: 24).background(
        .white.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
      Text(title).font(.callout).lineLimit(1)
    }.anchorPreference(key: Ports.self, value: .bounds) { ["out-\(from)": $0] }
  }
}

struct Ports: PreferenceKey {
  static var defaultValue: [String: Anchor<CGRect>] = [:]
  static func reduce(
    value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]
  ) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

private struct BufferStrip: View {
  @EnvironmentObject var s: Studio
  var body: some View {
    let age = Int(s.now.timeIntervalSince(s.current?.began ?? s.now))
    let length = s.current?.bufferSeconds ?? s.prefs.history
    let fraction = min(1, Double(max(0, age)) / Double(length))
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Keep the last").font(.headline)
        if s.current != nil {
          Text(timeLabel(length)).foregroundStyle(Color.mint).fontWeight(.semibold)
        } else {
          Picker("Buffer length", selection: $s.prefs.history) {
            ForEach([15, 30, 60, 120, 180, 300, 600], id: \.self) { Text(timeLabel($0)).tag($0) }
          }.labelsHidden().fixedSize().disabled(s.current != nil || s.busy)
        }
        Spacer()
        Text(clockLabel(min(age, length)) + " / " + clockLabel(length))
          .font(.system(.body, design: .monospaced).weight(.medium)).foregroundStyle(Color.mint)
      }
      GeometryReader { geo in
        let pieces = max(1, Int(geo.size.width / 7))
        HStack(spacing: 3) {
          ForEach(0..<pieces, id: \.self) { i in
            Capsule().fill(
              Double(i) / Double(pieces) < fraction ? Color.mint : Color.white.opacity(0.22))
          }
        }
      }.frame(height: 22)
      Text(
        s.current == nil
          ? "Only the chosen sources are held in memory. Save a moment before stopping."
          : "Saving creates a new take and keeps the buffer running."
      )
      .font(.callout).foregroundStyle(.white.opacity(0.75))
    }.foregroundStyle(.white).padding(18).background(
      Color.ink, in: RoundedRectangle(cornerRadius: 14))
  }
}

private struct SpeechOptions: View {
  @EnvironmentObject var s: Studio
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label("On-device transcription", systemImage: "waveform.badge.mic").font(.headline)
        Spacer()
        Picker("Language", selection: $s.prefs.locale) {
          ForEach(s.languages.isEmpty ? [s.prefs.locale] : s.languages, id: \.self) {
            Text(languageName($0)).tag($0)
          }
        }.frame(maxWidth: 280).disabled(s.installing || s.languages.isEmpty)
          .onChange(of: s.prefs.locale) { _, _ in
            if !s.installing { Task { await s.prepareSpeech() } }
          }
      }
      HStack {
        Label(s.speech, systemImage: s.ready ? "checkmark.circle.fill" : "info.circle")
          .font(.callout).foregroundStyle(s.ready ? Color.flow : .secondary)
        Spacer()
        if s.installing {
          ProgressView().controlSize(.small)
        } else if !s.ready && !s.languages.isEmpty {
          Button("Download language") { Task { await s.prepareSpeech(install: true) } }
        }
      }
      Divider()
      HStack {
        VStack(alignment: .leading, spacing: 4) {
          Text("Keep recording audio").font(.body.weight(.medium))
          Text(
            s.prefs.keepAudio
              ? "Save a separate M4A per source (keep this on for later voice diarization)."
              : "Save only timestamped text, JSON, and captions. No audio file is written."
          )
          .font(.callout).foregroundStyle(.secondary)
        }
        Spacer()
        Toggle("Keep recording audio", isOn: $s.prefs.keepAudio).labelsHidden().toggleStyle(.switch)
      }
      Text("Let participants know before transcribing a call or class.").font(.caption)
        .foregroundStyle(.secondary)
    }.tile()
  }
}

private struct TranscriptPreview: View {
  @EnvironmentObject var s: Studio
  var job: Job
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label("Live transcript", systemImage: "text.bubble").font(.headline)
      Text(
        s.liveText.isEmpty
          ? "Finalized speech will appear here as it is transcribed." : String(s.liveText.suffix(950))
      )
      .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }.tile()
  }
}

private struct DestinationView: View {
  @EnvironmentObject var s: Studio
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Save to").font(.headline)
        Spacer()
        Label(
          s.output.directory.replacingOccurrences(of: NSHomeDirectory(), with: "~"),
          systemImage: "folder"
        )
        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(s.output.directory)
        Button("Choose…") { s.chooseFolder() }
      }
      Divider()
      HStack {
        TextField("Name", text: $s.output.title).textFieldStyle(.roundedBorder).disabled(
          s.output.pattern == .date)
        Picker("Naming", selection: $s.output.pattern) {
          ForEach(SaveRule.Pattern.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden().fixedSize()
      }
      Text("Folder name   " + s.output.base(s.now)).font(.caption).foregroundStyle(.secondary)
        .lineLimit(1)
    }.tile()
  }
}
