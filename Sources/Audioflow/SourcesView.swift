import SwiftUI

struct SourceBadge: View {
  let icon: NSImage?
  let symbol: String
  var body: some View {
    if let icon {
      Image(nsImage: icon).resizable().frame(width: 32, height: 32)
    } else {
      Image(systemName: symbol).font(.system(size: 16, weight: .medium))
        .foregroundStyle(Color.flow).frame(width: 34, height: 34)
        .background(Color.flow.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
    }
  }
}

struct SourceList: View {
  @EnvironmentObject var s: Studio
  let allowApps: Bool
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Sources").font(.headline)
        Spacer()
        if allowApps {
          Button {
            s.refresh()
            if s.current != nil { s.draft = s.picks }
            s.showSources = true
          } label: {
            Label(
              s.current != nil ? "Change apps" : "Add source",
              systemImage: s.current != nil ? "arrow.triangle.swap" : "plus")
          }
          .disabled(s.busy || !allowApps)
        }
      }
      if s.picks.apps.isEmpty && s.picks.input == nil {
        Button {
          s.refresh()
          s.showSources = true
        } label: {
          VStack(spacing: 9) {
            HStack {
              SourceBadge(icon: nil, symbol: "macwindow")
              SourceBadge(icon: nil, symbol: "mic.fill")
            }
            Text("Choose your audio").font(.body.weight(.semibold))
            Text("Add an app, microphone or audio interface.").font(.callout)
              .multilineTextAlignment(.center).foregroundStyle(.secondary)
          }.padding(.vertical, 20).padding(.horizontal, 12).frame(maxWidth: .infinity)
            .background(Color.flow.opacity(0.025), in: RoundedRectangle(cornerRadius: 11))
            .overlay(
              RoundedRectangle(cornerRadius: 11).stroke(
                Color.flow.opacity(0.32), style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
        }.buttonStyle(.plain).disabled(s.busy || !allowApps)
      }
      if let input = s.picks.input {
        HStack {
          SourceBadge(icon: nil, symbol: "mic.fill")
          VStack(alignment: .leading, spacing: 3) {
            Text(s.alias(input)).lineLimit(1).fontWeight(.medium)
            Text(
              s.inputDevice == nil
                ? "Disconnected"
                : (s.picks.channels.count == 1
                  ? "1 channel selected" : "\(s.picks.channels.count) channels selected")
            )
            .font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          if s.current == nil {
            remove {
              s.picks.inputUID = nil
              s.picks.input = nil
              s.picks.channels = []
            }.disabled(s.busy)
          }
        }
        .anchorPreference(key: Ports.self, value: .bounds) { ["in-1": $0] }
        if s.page != .route, let count = s.inputDevice?.inputChannels, count > 1 {
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 34))], spacing: 5) {
            ForEach(1...count, id: \.self) { channel in
              let isOn = s.picks.channels.contains(channel)
              Button {
                if isOn {
                  s.picks.channels.removeAll { $0 == channel }
                } else if s.picks.channels.count < 8 {
                  s.picks.channels.append(channel)
                  s.picks.channels.sort()
                }
              } label: {
                Text("\(channel)").font(.system(size: 12, weight: .semibold, design: .monospaced))
                  .frame(maxWidth: .infinity).frame(height: 26)
                  .foregroundStyle(isOn ? Color.flow : .secondary)
                  .background(
                    isOn ? Color.flow.opacity(0.15) : Color.secondary.opacity(0.09),
                    in: RoundedRectangle(cornerRadius: 6))
              }.buttonStyle(.plain).help("Input channel \(channel)").accessibilityValue(
                isOn ? "Selected" : "Off")
            }
          }.disabled(s.current != nil || s.busy)
        }
      }
      ForEach(s.picks.apps) { choice in
        let source = s.resolved(choice)
        if s.picks.input != nil || choice.id != s.picks.apps.first?.id { Divider() }
        HStack(spacing: 10) {
          SourceBadge(
            icon: source?.icon,
            symbol: choice.name == "Safari"
              ? "globe" : choice.name == "QuickTime Player" ? "play.rectangle" : "macwindow")
          VStack(alignment: .leading, spacing: 4) {
            Text(choice.name).fontWeight(.medium).lineLimit(1)
            Text(
              source == nil
                ? "Unavailable"
                : !choice.enabled ? "Off" : source?.outputActive == true ? "Output active" : "Idle"
            )
            .font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          if s.current == nil {
            Toggle(
              "Use \(choice.name)",
              isOn: Binding(
                get: { choice.enabled },
                set: { newValue in
                  if let i = s.picks.apps.firstIndex(where: { $0.id == choice.id }) {
                    s.picks.apps[i].enabled = newValue
                  }
                })
            ).toggleStyle(SourceToggle()).labelsHidden().accessibilityLabel("Use \(choice.name)")
            remove { s.picks.apps.removeAll { $0.id == choice.id } }
          }
        }.disabled(!allowApps || s.busy || s.current != nil)
          .anchorPreference(key: Ports.self, value: .bounds) { anchor in
            guard choice.enabled, s.page == .route else { return [:] }
            let i = s.picks.enabled.firstIndex { $0.pid == choice.pid } ?? 0
            let port = s.picks.channels.count + (s.profile.split ? i * 2 : 0) + 1
            return ["in-\(port)-\(i)": anchor]
          }
      }
    }.tile()
  }
  func remove(_ action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
      .buttonStyle(.plain)
      .help("Remove source").accessibilityLabel("Remove source")
  }
}

struct SourcePicker: View {
  @EnvironmentObject var s: Studio
  @ViewState private var search = ""
  @ViewState private var showAll = false
  var filtered: [Source] {
    s.apps.filter { app in
      let query = app.displayName + " " + (app.bundleID ?? "") + " " + String(app.pid)
      return search.isEmpty
        ? (showAll || app.outputActive || app.icon != nil)
        : query.localizedCaseInsensitiveContains(search)
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text(s.draft == nil ? "Add a source" : "Change routed apps").font(.title2.bold())
        Spacer()
        Button("Refresh") { s.refresh() }
        if s.draft != nil, let job = s.current {
          Button("Cancel") {
            s.showSources = false
            s.draft = nil
          }
          Button("Apply") { s.applyMix(job) }.keyboardShortcut(.defaultAction).disabled(
            s.picks.enabled.isEmpty)
        } else {
          Button("Done") { s.showSources = false }.keyboardShortcut(.defaultAction)
        }
      }
      if s.draft != nil {
        Label(
          "A live change can briefly mix the old and new sources. Stop this route first if they must stay separate.",
          systemImage: "info.circle"
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      TextField("Search by app or input name", text: $search).textFieldStyle(.roundedBorder)
        .controlSize(.large)
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 6) {
          Text("APPLICATIONS").eyebrow()
          ForEach(filtered, id: \.pid) { app in
            let exists = s.picks.apps.contains { s.resolved($0)?.pid == app.pid }
            line(
              app.displayName, (app.outputActive ? "Output active" : "Idle") + " · PID \(app.pid)",
              app.icon, "macwindow", exists
            ) {
              if exists && s.draft != nil {
                let removeIDs = s.picks.apps.filter { s.resolved($0)?.pid == app.pid }.map(\.id)
                s.picks.apps.removeAll { removeIDs.contains($0.id) }
              } else {
                s.addApp(app)
              }
            }
            .disabled(exists ? s.draft == nil : s.picks.apps.count >= 4)
          }
          if filtered.isEmpty {
            Text("No matches. Try starting playback and refreshing.").foregroundStyle(.secondary)
          }
          Toggle("Show background processes", isOn: $showAll).padding(.vertical, 6)
          Divider()
          Text("AUDIO INPUTS").eyebrow().padding(.top, 6)
          ForEach(
            s.availableInputs.filter { device in
              search.isEmpty
                || s.alias(device.name, uid: device.uid).localizedCaseInsensitiveContains(search)
                || device.name.localizedCaseInsensitiveContains(search)
            }, id: \.uid
          ) { device in
            let exists = s.picks.inputUID == device.uid
            line(
              s.alias(device.name, uid: device.uid),
              "\(device.inputChannels ?? 0) channels"
                + (device.isDefaultInput ? " · System default" : "")
                + (s.page == .route && (device.inputChannels ?? 0) > 8
                  ? " · Routing supports up to 8" : ""),
              nil, "mic.fill", exists
            ) { s.addHardware(device) }
            .disabled(
              exists || s.current != nil || (s.page == .route && (device.inputChannels ?? 0) > 8))
          }
        }.padding(3)
      }
      Text(
        "Choose up to four apps and one input. Browsers can combine multiple tabs. An input is only armed after you confirm."
      ).font(.callout).foregroundStyle(.secondary)
    }.padding(24).frame(width: 480, height: 550).onDisappear { s.draft = nil }
  }
  func line(
    _ name: String, _ info: String, _ icon: NSImage?, _ symbol: String, _ exists: Bool,
    _ action: @escaping () -> Void
  ) -> some View {
    HStack {
      SourceBadge(icon: icon, symbol: symbol)
      VStack(alignment: .leading, spacing: 2) {
        Text(name).fontWeight(.medium).lineLimit(1)
        Text(info).font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      Button(
        exists
          ? (s.draft != nil && symbol == "macwindow" ? "Remove" : "Added")
          : (icon == nil && symbol == "mic.fill" && s.picks.input != nil ? "Replace" : "Add"),
        action: action)
    }.padding(.vertical, 4)
  }
}

private struct SourceToggle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    Button {
      configuration.isOn.toggle()
    } label: {
      Capsule().fill(configuration.isOn ? Color.flow : Color.secondary.opacity(0.35)).frame(
        width: 32, height: 19
      )
      .overlay(alignment: configuration.isOn ? .trailing : .leading) {
        Circle().fill(.white).frame(width: 15, height: 15).padding(2)
      }
    }.buttonStyle(.plain).accessibilityValue(
      configuration.isOn ? "On" : "Off")
  }
}
