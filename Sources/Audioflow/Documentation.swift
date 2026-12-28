#if DEBUG
  import SwiftUI
  import AppKit

  // Deterministic documentation fixtures. Do not enumerate personal devices or start audio.
  @MainActor
  func renderDocumentation(_ output: URL) throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    for page in [Workspace.route, .meeting, .buffer, .settings, .record, .library, .timing] {
      let studio = Studio(preview: true)
      studio.page = page
      studio.now = Date(timeIntervalSince1970: 1_779_899_400)
      let browser = Source(
        pid: -1, name: "Safari", bundleID: "com.apple.Safari", outputActive: true)
      let player = Source(
        pid: -2, name: "QuickTime Player", bundleID: "com.apple.QuickTimePlayerX",
        outputActive: true)
      studio.apps = [browser, player]
      let mic = Device(
        name: "Studio USB Mic", inputChannels: 1, outputChannels: 0, sampleRateHz: 48000,
        isAlive: true, isDefaultInput: true, isDefaultOutput: false)
      studio.hardware = [mic]
      studio.ready = true
      studio.speech = "On-device speech is ready"
      studio.languages = ["en-US"]
      studio.prefs.devices[0].name = "Presentation Mix"
      studio.prefs.devices.append(DeviceProfile(name: "Interview"))
      studio.prefs.devices.append(DeviceProfile(name: "Studio Playback"))
      studio.prefs.bufferSave.title = "Rehearsal"
      studio.prefs.meetingSave.title = "Project check-in"
      studio.prefs.history = 300
      studio.addApp(browser)
      if page == .route {
        studio.addApp(player)
        studio.prefs.devices[0].split = true
      } else if page == .meeting || page == .buffer {
        studio.addHardware(mic)
      }
      if page == .buffer {
        var demo = Job(
          id: UUID(), routing: false, targets: [], input: nil, seconds: 3600, bufferSeconds: 300)
        demo.began = studio.now.addingTimeInterval(-204)
        demo.phase = .live
        demo.desktop = DesktopPlan(workspace: .buffer, save: studio.prefs.bufferSave)
        demo.peaks = [0.21, 0.08]
        studio.jobs = [demo]
      }
      if page == .library {
        var demo = Job(
          id: UUID(), routing: false, targets: [], input: nil, seconds: 1800, bufferSeconds: 0)
        let rule = SaveRule(directory: output.path, title: "Project check-in", pattern: .custom)
        demo.destination = try rule.reserve(id: demo.id)
        demo.began = studio.now
        demo.desktop = DesktopPlan(workspace: .meeting, save: rule)
        demo.phase = .finished
        try
          "The team chose the shorter opening for the film. Maya will send an updated cut on Friday. The screening time is still open."
          .write(
            to: demo.mediaFolder.appendingPathComponent("notes.md"), atomically: true,
            encoding: .utf8)
        try
          "[00:00:02] Studio USB Mic: Can we go with the shorter opening?\n[00:00:08] Safari: Yes, let’s keep that one. Maya will send the new cut on Friday.\n[00:00:14] Studio USB Mic: Great. We still need to pick a screening time."
          .write(
            to: demo.mediaFolder.appendingPathComponent("transcript.txt"), atomically: true,
            encoding: .utf8)
        studio.jobs = [demo]
        studio.selectedTake = demo.id
      }
      if page == .timing {
        let files = ["Snare top.wav", "Snare bottom.wav"].map {
          LabFile(url: output.appendingPathComponent($0), channels: 1)
        }
        studio.lab.files = files
        studio.lab.setup.a = LabInput(url: files[0].url)
        studio.lab.setup.b = LabInput(url: files[1].url)
        var x = [Float](repeating: 0, count: 48000 * 3)
        var seed: UInt32 = 12
        for hit in 1...8 {
          for i in 0..<2200 {
            seed = 1_664_525 &* seed &+ 1_013_904_223
            let noise = Double(Int32(bitPattern: seed)) / 2147483648.0
            x[hit * 16000 + i] = Float(
              (noise * 0.5 + 0.22 * sin(Double(i) * 0.05)) * exp(-Double(i) / 460))
          }
        }
        let y = [Float](repeating: 0, count: 11) + x.dropLast(11).map { -0.85 * $0 }
        studio.lab.result = try Soundcheck(Signal(x, rate: 48000), Signal(y, rate: 48000))
      }
      let root = DesktopRoot(studio: studio)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.16)))
        .padding(18).background(Color(red: 0.71, green: 0.87, blue: 0.80))
      let host = NSHostingView(rootView: root)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1036, height: 730), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.appearance = NSAppearance(named: page == .buffer ? .darkAqua : .aqua)
      window.contentView = host
      window.setContentSize(NSSize(width: 1036, height: 730))
      window.displayIfNeeded()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
      host.layoutSubtreeIfNeeded()
      guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
        throw Failure("Render failed.")
      }
      host.cacheDisplay(in: host.bounds, to: rep)
      guard let data = rep.representation(using: .png, properties: [:]) else {
        throw Failure("PNG export failed.")
      }
      try data.write(to: output.appendingPathComponent(page.rawValue + ".png"))
    }
  }
#endif
