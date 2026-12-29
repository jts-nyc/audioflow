import AppKit
import Foundation

/// Menu-bar status indicator owned by an active session worker.
final class MenuBarIndicator: NSObject {
  let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  let meter = NSMenuItem()
  var action: String?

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
        ? job.routeName + " • Public"
        : job.desktop?.workspace.title ?? "Audioflow")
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
        title: "Discard unsaved audio and stop",
        action: #selector(stop),
        keyEquivalent: "")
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
    let label: String
    if job.routing {
      label = "Route"
    } else if job.listening == true {
      label = "Listen"
    } else if job.desktop?.locale != nil {
      label = "Speech"
    } else if job.bufferSeconds > 0 {
      label = "Buffer"
    } else {
      label = "Rec"
    }

    if displayedTargets != job.targets || names.isEmpty {
      displayedTargets = job.targets
      var labels = job.targets.map { target in
        NSRunningApplication(processIdentifier: target.pid)?.localizedName
          ?? "Process \(target.pid)"
      }
      if let input = job.input {
        labels.append(job.desktop?.labels.last ?? input.name)
      }
      names = labels.joined(separator: ", ")
      item.button?.toolTip = names
    }
    item.button?.title = String(format: "● %@ %02d:%02d", label, elapsed / 60, elapsed % 60)
    let level = peak > 0 ? String(format: "%.1f dBFS", 20 * log10(peak)) : "Silent"
    meter.title = names + (job.routing ? "" : " • \(level)")
  }
}
