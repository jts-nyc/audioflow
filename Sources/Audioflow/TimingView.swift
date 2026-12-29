import SwiftUI

struct TimingView: View {
  @ObservedObject var lab: TimingLab
  @ViewState private var rate = 48000
  @ViewState private var details = false
  private var activity: LabSetup.Activity { lab.setup.activity }
  private var action: String {
    switch activity {
    case .phase: "Analyze pair"
    case .calibrate: "Measure delay"
    case .apply: "Export aligned copies…"
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          VStack(alignment: .leading, spacing: 5) {
            Text("Timing & Phase").font(.system(size: 25, weight: .bold))
            Text("Check a signal path or compare microphones. Originals stay untouched.")
              .font(.callout).foregroundStyle(.secondary)
          }
          Spacer()
          Button {
            lab.chooseFiles()
          } label: {
            Label("Add audio…", systemImage: "plus")
          }
        }
        Picker("Task", selection: $lab.setup.activity) {
          ForEach(LabSetup.Activity.allCases, id: \.self) { task in Text(task.rawValue).tag(task) }
        }.pickerStyle(.segmented).labelsHidden()

        if activity == .calibrate { probe }
        if activity == .apply { profile }
        inputPanel
        if let error = lab.error {
          Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            .textSelection(.enabled)
        }
        if let study = lab.result { phaseResult(study) }
        if let result = lab.calibration { latencyResult(result) }
        if let output = lab.output {
          HStack {
            Label(lab.notice ?? "Files saved", systemImage: "checkmark.circle.fill")
              .foregroundStyle(Color.flow)
            Spacer()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
          }.font(.callout).tile(12)
        }
        if lab.preview != nil { players }
      }.disabled(lab.busy)
        .padding(28).frame(maxWidth: .infinity, alignment: .leading)
    }.onDisappear { lab.stop() }
  }

  private var probe: some View {
    VStack(alignment: .leading, spacing: 10) {
      Toggle("Use Audioflow’s test signal", isOn: $lab.setup.probe).font(.headline)
      if lab.setup.probe {
        Text(
          "Save the eight-second probe at your project rate. Route it through the path once, with monitoring down. Record the return and export from the same timeline start. Leave the leading silence intact."
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
          Picker("Project rate", selection: $rate) {
            ForEach([44100, 48000, 88200, 96000, 176400, 192000], id: \.self) { hz in
              Text("\(String(hz)) Hz").tag(hz)
            }
          }.frame(width: 230)
          Button("Save test signal…") { lab.makeProbe(rate: rate) }
        }
      } else {
        Text(
          "Select related reference and return files with the same start and sample rate. A broadband signal works best."
        )
        .foregroundStyle(.secondary).font(.callout)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).tile()
  }

  private var profile: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(lab.profile?.path ?? "Saved calibration", systemImage: "metronome").font(.headline)
        Spacer()
        Button("Load profile…") { lab.loadProfile() }
      }
      if let profile = lab.profile, let ms = profile.result.milliseconds {
        Text(
          String(
            format: "%+.3f ms  ·  %d Hz  ·  channels %d → %d", ms, profile.result.sampleRate,
            profile.referenceChannel, profile.returnChannel)
        )
        .monospacedDigit().foregroundStyle(Color.flow)
      }
      Text(
        "Measure again each time the route opens, even with the same settings. Use the original channels, buffer and plug-ins."
      )
      .font(.callout).foregroundStyle(.secondary)
      if activity == .apply {
        Text(
          "Export two full stems trimmed to their overlap. The measured shift applies to every channel in the return file."
        ).font(.callout)
        Toggle("Also invert the return’s polarity", isOn: $lab.setup.flip)
      }
    }.tile()
  }

  private func lane(_ title: String, _ input: Binding<LabInput>) -> some View {
    HStack(spacing: 12) {
      Text(title).font(.callout.weight(.medium)).frame(width: 98, alignment: .leading)
      let selected = lab.files.first { $0.url == input.wrappedValue.url }
      Picker(
        title,
        selection: Binding(
          get: { input.wrappedValue.url }, set: { input.wrappedValue = LabInput(url: $0) })
      ) {
        Text("Choose audio").tag(nil as URL?)
        ForEach(lab.files) { file in
          Text(file.url.lastPathComponent).lineLimit(1).tag(Optional(file.url))
        }
      }.labelsHidden().layoutPriority(1)
      if activity != .apply {
        Picker("Channel", selection: input.channel) {
          ForEach(1...max(1, selected?.channels ?? 1), id: \.self) { i in Text("Ch \(i)").tag(i) }
        }.labelsHidden().frame(width: 80).disabled((selected?.channels ?? 1) < 2)
      }
    }
  }

  private var inputPanel: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label(activity == .phase ? "Soundcheck" : "Signal path", systemImage: "waveform").font(
          .headline)
        Spacer()
        if activity == .phase {
          let pairs = MicPair.suggest(lab.files.map { AudioLane(url: $0.url) })
          if !pairs.isEmpty {
            Menu("Detected pairs") {
              ForEach(pairs) { pair in
                Button(pair.id + " · " + pair.reference.title + " → " + pair.target.title) {
                  lab.setup.a = LabInput(url: pair.reference.url)
                  lab.setup.b = LabInput(url: pair.target.url)
                  lab.setup.mode = pair.mode
                  lab.setup.useProfile = false
                  lab.setup.preserve = false
                }
              }
            }.fixedSize().help("Review the suggested reference and comparison before analysis.")
          }
          Picker("Source", selection: $lab.setup.mode) {
            ForEach(SoundcheckMode.allCases) { mode in Text(mode.title).tag(mode) }
          }.labelsHidden().frame(width: 163)
        }
        if !lab.files.isEmpty {
          Button("Clear") {
            lab.files = []
            lab.setup = LabSetup(activity: activity)
            lab.invalidate()
          }
          .buttonStyle(.link).help("Remove the file selection without deleting anything")
        }
      }
      if lab.files.isEmpty {
        Button {
          lab.chooseFiles()
        } label: {
          VStack(spacing: 8) {
            Image(systemName: "waveform.badge.plus").font(.system(size: 26)).foregroundStyle(
              Color.flow)
            Text(
              lab.setup.usesProbe
                ? "Choose the recorded return…"
                : activity == .apply
                  ? "Choose two full stems…" : "Choose stems or one multichannel file…"
            )
            .font(.headline)
            Text("Select audio exported from the same start point.").font(.callout).foregroundStyle(
              .secondary)
          }.frame(maxWidth: .infinity).padding(.vertical, 25)
            .background(Color.flow.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
              RoundedRectangle(cornerRadius: 10).strokeBorder(
                Color.flow.opacity(0.46), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        }.buttonStyle(.plain)
      } else {
        if !lab.setup.usesProbe { lane("Reference", $lab.setup.a) }
        lane(activity == .phase ? "Compare" : "Return", $lab.setup.b)
        if activity == .phase {
          if lab.setup.locked || lab.setup.mode.analysisOnly {
            Label(
              "Measurements only. Preserve the current timing and polarity.",
              systemImage: "lock.fill"
            )
            .font(.callout).foregroundStyle(Color.flow)
          } else {
            Toggle(
              "Preserve comparison mic timing for room or stereo pairs", isOn: $lab.setup.preserve
            )
            .font(.callout)
          }
          DisclosureGroup("Stereo context and calibration", isExpanded: $details) {
            VStack(alignment: .leading, spacing: 10) {
              Toggle("Include an unchanged stereo pair in the previews", isOn: $lab.setup.bed)
              if lab.setup.bed {
                lane("Left", $lab.setup.left)
                lane("Right", $lab.setup.right)
              }
              Toggle("Account for measured electronic delay", isOn: $lab.setup.useProfile)
              if lab.setup.useProfile { profile }
            }.padding(.top, 8)
          }.font(.callout)
        }
        Divider()
        HStack {
          if activity != .apply {
            Text("Start")
            TextField("Seconds", value: $lab.setup.start, format: .number).frame(width: 69)
              .textFieldStyle(.roundedBorder)
            Text("s").foregroundStyle(.secondary)
            if !lab.setup.usesProbe {
              Picker("Length", selection: $lab.setup.seconds) {
                ForEach([2, 5, 8, 12, 15], id: \.self) { s in Text("\(s) s").tag(Double(s)) }
              }.frame(width: 135)
            }
          }
          Spacer()
          if lab.busy { ProgressView().controlSize(.small) }
          ActionButton(
            title: action, icon: activity == .apply ? "square.and.arrow.down" : "waveform.path.ecg"
          ) { lab.measure() }
          .disabled(!lab.setup.ready || (activity == .apply && lab.profile == nil))
        }.font(.callout)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).tile()
  }

  private func phaseResult(_ study: Soundcheck) -> some View {
    let r = study.report
    return VStack(alignment: .leading, spacing: 11) {
      HStack {
        Text(
          r.confidence == "Strong"
            ? "Strong match" : r.confidence == "Audition" ? "Compare by ear" : r.confidence
        ).font(.title3.bold()).foregroundStyle(Color.flow)
        Spacer()
        Text("\(r.windows) \(r.mode == .drums ? "hits" : "windows") · \(String(r.sampleRate)) Hz")
          .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
      }
      TimingTrace(study: study)
      HStack(spacing: 18) {
        Text(String(format: "At baseline  %+.2f", r.correlationAtBaseline))
        Text(
          String(
            format: "Strongest  %+.2f at %+.2f samples",
            r.strongestCorrelation, r.strongestLagExact ?? Double(r.strongestLag)))
        if let db = r.relativeLevelDB { Text(String(format: "Level  %+.1f dB", db)) }
      }.font(.callout.monospacedDigit())
      ForEach(r.notes, id: \.self) { text in
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(
          horizontal: false, vertical: true)
      }
      if r.baselineSamples != 0 {
        Text(
          "Electronic delay \(r.baselineSamples) samples · remaining match \(r.strongestLag - r.baselineSamples) samples. Auditions include the full adjustment."
        )
        .font(.callout).foregroundStyle(.secondary)
      }
      if !r.choices.isEmpty {
        Divider()
        ForEach(r.choices.indices, id: \.self) { i in
          let c = r.choices[i]
          Button {
            lab.selected = i + 1
          } label: {
            HStack {
              Image(systemName: lab.selected == i + 1 ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(Color.flow)
              Text(c.label)
              Spacer()
              Text(
                String(
                  format: "%+.3f ms  ·  %.2f",
                  1000 * c.effectiveAdvance / Double(r.sampleRate), c.correlation)
              )
              .foregroundStyle(.secondary).monospacedDigit()
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
        Button("Save mono and stereo A/B…") { lab.exportPreview() }.padding(.top, 4)
      }
    }.tile()
  }

  private func latencyResult(_ result: Calibration) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(
          result.stable ? "Stable delay" : "Check the signal",
          systemImage: result.stable ? "checkmark.circle.fill" : "exclamationmark.triangle"
        )
        .foregroundStyle(result.stable ? Color.flow : .orange).font(.headline)
        Spacer()
        Text("\(result.acceptedWindows) of \(result.matches.count) matched").foregroundStyle(
          .secondary)
      }
      if let lag = result.lagSamples, let ms = result.milliseconds {
        Text(String(format: "%+.2f samples   /   %+.3f ms", lag, ms)).font(
          .title2.monospacedDigit().weight(.medium))
        Text(
          "Positive means the return arrives later. Measured at \(String(result.sampleRate)) Hz."
        ).font(.callout)
      }
      if let spread = result.spreadSamples {
        Text(
          String(
            format: "Range %.3f samples  ·  %@ polarity", spread,
            result.inverted == nil ? "Mixed" : result.inverted == true ? "Opposite" : "Same")
        )
        .foregroundStyle(.secondary).monospacedDigit()
      }
      ForEach(result.warnings, id: \.self) { warning in Text(warning).foregroundStyle(.orange) }
      if result.stable {
        Text("Recheck after reopening the route or changing any audio settings.").font(.callout)
          .foregroundStyle(.secondary)
        HStack {
          TextField("Path name, devices and buffer size", text: $lab.pathName).textFieldStyle(
            .roundedBorder)
          Button("Save profile…") { lab.saveProfile() }.disabled(lab.pathName.isEmpty)
        }
      }
    }.tile()
  }

  private var players: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Compare from the same point").font(.headline)
      HStack {
        ForEach(["Mono", "Stereo"], id: \.self) { format in
          ForEach(["A · Original", "B · Adjusted"], id: \.self) { side in
            let name = "\(side) · \(format)"
            Button {
              lab.play(name)
            } label: {
              Label(
                "\(side.prefix(1)) \(format)",
                systemImage: lab.playing == name ? "stop.fill" : "play.fill")
            }.help(name)
          }
        }
      }
      Text("A is original. B includes the selected change.").font(.callout).foregroundStyle(
        .secondary)
    }.frame(maxWidth: .infinity, alignment: .leading).tile()
  }
}

struct TimingTrace: View {
  let study: Soundcheck
  var body: some View {
    Canvas { context, size in
      let rate = study.report.sampleRate
      let first = max(0, Int((study.report.times.first ?? 0) * Double(rate)))
      let n = min(
        rate / 30, study.reference.samples.count - first, study.comparison.samples.count - first)
      guard n > 0 else { return }
      let middle = size.height / 2
      for (i, s) in [study.reference, study.comparison].enumerated() {
        let center = middle * (CGFloat(i) + 0.5)
        let window = s.samples[first..<(first + n)]
        let peak = max(0.000001, window.reduce(Float(0)) { max($0, abs($1)) })
        var line = Path()
        for (index, sample) in window.enumerated() {
          let point = CGPoint(
            x: CGFloat(index) * size.width / CGFloat(n),
            y: center - CGFloat(sample / peak) * middle * 0.43)
          if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
        }
        context.stroke(line, with: .color(i == 0 ? .flow : .orange), lineWidth: 1.15)
      }
    }.frame(height: 68).padding(.horizontal, 7)
      .background(Color.flow.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
      .accessibilityLabel(
        "Original waveforms at the first measured window. Reference above comparison. Normalized per channel."
      )
      .help("First analysis window • reference above comparison • scaled separately")
  }
}
