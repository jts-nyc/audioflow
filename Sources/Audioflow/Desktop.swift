import AppKit
import SwiftUI

extension Color {
  static let flow = Color(
    nsColor: NSColor(name: nil) { a in
      a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? NSColor(red: 0.39, green: 0.89, blue: 0.78, alpha: 1)
        : NSColor(red: 0.0, green: 0.42, blue: 0.36, alpha: 1)
    })
  static let surface = Color(nsColor: .controlBackgroundColor)
  static let ink = Color(red: 0.15, green: 0.16, blue: 0.135)
  static let mint = Color(red: 0.71, green: 0.87, blue: 0.80)
  static let rule = Color.primary.opacity(0.105)
}

extension View {
  func tile(_ inset: CGFloat = 16) -> some View {
    self.padding(inset).background(Color.surface, in: RoundedRectangle(cornerRadius: 14))
      .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.rule, lineWidth: 1))
  }
  func eyebrow() -> some View {
    self.font(.system(size: 10.5, weight: .semibold)).tracking(0.95).foregroundStyle(.secondary)
  }
}

struct ActionButton: View {
  var title: String
  var icon: String
  var stop = false
  var action: () -> Void
  @Environment(\.isEnabled) private var enabled
  var body: some View {
    Button(action: action) {
      Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.white).padding(.horizontal, 16).frame(height: 35)
        .background(
          stop
            ? Color(red: 0.77, green: 0.2, blue: 0.18) : Color(red: 0.02, green: 0.43, blue: 0.37),
          in: RoundedRectangle(cornerRadius: 9))
    }.buttonStyle(.plain).opacity(enabled ? 1 : 0.42)
  }
}

struct DesktopRoot: View {
  @ObservedObject var studio: Studio
  var body: some View {
    HStack(spacing: 0) {
      Sidebar().frame(width: 215)
      Divider()
      VStack(spacing: 0) {
        if studio.page == .library {
          LibraryView()
        } else if studio.page == .timing {
          TimingView(lab: studio.lab)
        } else if studio.page == .settings {
          SettingsView()
        } else {
          WorkspaceView()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(nsColor: .windowBackgroundColor))
    }.tint(.flow)
      .frame(minWidth: 890, minHeight: 625)
      .sheet(isPresented: $studio.showSources) { SourcePicker() }
      .sheet(
        isPresented: Binding(
          get: { studio.editing != nil }, set: { if !$0 { studio.editing = nil } })
      ) {
        if let id = studio.editing {
          NameSheet(id: id, existing: studio.prefs.devices.first { $0.id == id }?.name)
        }
      }
      .alert(
        "Audioflow",
        isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })
      ) {
        Button("OK") { studio.error = nil }
      } message: {
        Text(studio.error ?? "")
      }
      .environmentObject(studio)
  }
}

private struct Sidebar: View {
  @EnvironmentObject var s: Studio
  @ViewState private var remove = false
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        if let path = Bundle.main.url(forResource: "Logo", withExtension: "png"),
          let image = NSImage(contentsOf: path)
        {
          Image(nsImage: image).resizable().frame(width: 36, height: 36)
        } else {
          Image(systemName: "waveform").font(.title).foregroundStyle(Color.flow)
        }
        Text("Audioflow").font(.system(size: 20, weight: .bold, design: .rounded))
      }.padding(.leading, 8).padding(.top, 20).padding(.bottom, 25)
      ScrollView {
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text("VIRTUAL DEVICES").eyebrow()
            Spacer()
            Button {
              s.editing = UUID()
            } label: {
              Image(systemName: "plus").frame(width: 20, height: 20)
            }
            .buttonStyle(.plain).help("Create a virtual device").accessibilityLabel(
              "Create a virtual device")
          }.padding(.horizontal, 8).padding(.bottom, 4)
          ForEach(s.prefs.devices) { profile in
            let active = s.active(.route, id: profile.id) != nil
            row(
              profile.name, "arrow.triangle.branch", s.page == .route && profile.id == s.profileID,
              active
            ) {
              s.select(.route, id: profile.id)
            }
            .contextMenu {
              Button("Rename…") { s.editing = profile.id }.disabled(active)
              Button("Duplicate") {
                s.duplicate(profile)
              }
              Button("Delete…", role: .destructive) {
                s.select(.route, id: profile.id)
                remove = true
              }.disabled(active || s.prefs.devices.count == 1)
            }
          }
          Text("CAPTURE").eyebrow().padding(.leading, 8).padding(.top, 24).padding(.bottom, 6)
          ForEach([Workspace.buffer, .record, .meeting]) { section in
            row(section.title, section.symbol, s.page == section, s.active(section) != nil) {
              s.select(section)
            }
          }
          Divider().padding(.vertical, 12)
          row("Library", "folder", s.page == .library, false) { s.select(.library) }
          row(Workspace.timing.title, Workspace.timing.symbol, s.page == .timing, false) {
            s.select(.timing)
          }
        }
      }
      Spacer(minLength: 10)
      if !s.jobs.filter({ $0.active }).isEmpty {
        Button {
          s.select(.library)
        } label: {
          Label("Active sessions (\(s.jobs.filter(\.active).count))", systemImage: "waveform")
            .font(.callout.weight(.medium)).foregroundStyle(Color.flow)
        }.buttonStyle(.plain).padding(9)
      }
      if s.prefs.allowAgents {
        Label("Agent access enabled", systemImage: "link").font(.caption).foregroundStyle(
          .secondary
        ).padding(8)
      }
      row("Settings", "gearshape", s.page == .settings, false) { s.select(.settings) }
    }.padding(.horizontal, 13).padding(.bottom, 15).background(.bar)
      .alert("Delete this device?", isPresented: $remove) {
        Button("Cancel", role: .cancel) {}
        Button("Delete", role: .destructive) { s.removeDevice() }
      } message: {
        Text("This removes its saved routing setup. Recordings are kept.")
      }
  }

  private func row(
    _ title: String, _ icon: String, _ selected: Bool, _ active: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 9) {
        Image(systemName: icon).font(.system(size: 15, weight: .medium)).frame(width: 21)
        Text(title).lineLimit(1)
        Spacer(minLength: 1)
        if active { Circle().fill(Color.flow).frame(width: 7, height: 7) }
      }.font(.system(size: 13, weight: selected ? .semibold : .regular)).padding(.horizontal, 10)
        .frame(height: 36)
        .foregroundStyle(selected ? Color.flow : Color.primary)
        .background(
          selected ? Color.flow.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8)
        )
        .contentShape(Rectangle())
    }.buttonStyle(.plain).help(title)
  }
}

private struct NameSheet: View {
  @EnvironmentObject var s: Studio
  let id: UUID
  let existing: String?
  @ViewState var name = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 15) {
      Text(existing == nil ? "New virtual device" : "Rename device").font(.title2.bold())
      Text("This name appears in the input menu of other Mac apps.").foregroundStyle(.secondary)
      TextField("Device name", text: $name).textFieldStyle(.roundedBorder).controlSize(.large)
      HStack {
        Spacer()
        Button("Cancel") { s.editing = nil }.keyboardShortcut(.cancelAction)
        Button(existing == nil ? "Create" : "Rename") {
          s.editing = nil
          s.nameDevice(id, name: name)
        }
        .keyboardShortcut(.defaultAction).disabled(
          name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }.padding(24).frame(width: 405).onAppear { name = existing ?? "" }
  }
}

@MainActor
final class MacApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
  private var window: NSWindow?
  func applicationDidFinishLaunching(_ notification: Notification) {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let menu = NSMenu()
    let item = NSMenuItem()
    menu.addItem(item)
    let application = NSMenu()
    application.addItem(
      withTitle: "About Audioflow",
      action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    application.addItem(.separator())
    application.addItem(
      withTitle: "Hide Audioflow", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    application.addItem(
      withTitle: "Quit Audioflow", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    item.submenu = application
    let edit = NSMenu(title: "Edit")
    for (title, selector, key) in [
      ("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
      ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a"),
    ] {
      edit.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
    }
    menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
    let win = NSMenu(title: "Window")
    win.addItem(
      withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    win.addItem(
      withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    menu.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = win
    app.mainMenu = menu
    let w = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1000, height: 694),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
    )
    w.title = "Audioflow"
    w.isReleasedWhenClosed = false
    w.contentView = NSHostingView(rootView: DesktopRoot(studio: Studio()))
    w.contentMinSize = NSSize(width: 890, height: 625)
    w.setContentSize(NSSize(width: 1000, height: 694))
    w.center()
    w.setFrameAutosaveName("AudioflowWorkspace")
    w.makeKeyAndOrderFront(nil)
    window = w
    app.activate(ignoringOtherApps: true)
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    window?.makeKeyAndOrderFront(nil)
    return true
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
  static func run() {
    let delegate = MacApp()
    let app = NSApplication.shared
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}

// Use the property wrapper also on Command Line Tools without SwiftUI macro plug-ins.
typealias ViewState<Value> = SwiftUI.State<Value>
