import SwiftUI

struct LibraryView: View {
  @EnvironmentObject var s: Studio
  @ViewState private var search = ""
  @ViewState private var results = Set<UUID>()
  func caption(_ job: Job) -> String {
    let date = job.began?.formatted(date: .abbreviated, time: .shortened) ?? ""
    let title = job.desktop?.workspace.title ?? "Recording"
    return date + " · " + title
  }
  var matches: [Job] {
    s.takes.filter {
      search.isEmpty || results.contains($0.id)
        || $0.mediaFolder.lastPathComponent.localizedCaseInsensitiveContains(search)
    }
  }
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Text("Library").font(.system(size: 25, weight: .bold))
          Spacer()
          TextField("Takes, transcripts and notes", text: $search).textFieldStyle(.roundedBorder)
            .frame(
              width: 225
            )
            .task(id: search) {
              results = []
              let query = search
              guard !query.isEmpty else { return }
              try? await Task.sleep(for: .milliseconds(180))
              guard !Task.isCancelled else { return }
              let jobs = s.takes
              let found = await Task.detached(priority: .utility) { () -> Set<UUID> in
                var ids = Set<UUID>()
                for job in jobs where job.ownsDestination {
                  for name in ["transcript.txt", "notes.md"] {
                    if let text = try? String(
                      contentsOf: job.mediaFolder.appendingPathComponent(name), encoding: .utf8),
                      text.localizedCaseInsensitiveContains(query)
                    {
                      ids.insert(job.id)
                      break
                    }
                  }
                }
                return ids
              }.value
              if !Task.isCancelled { results = found }
            }
        }
        let active = s.jobs.filter { $0.active && $0.parentID == nil }
        if !active.isEmpty {
          Text("ACTIVE NOW").eyebrow()
          ForEach(active, id: \.id) { job in
            HStack {
              Image(systemName: "waveform").foregroundStyle(Color.flow)
              Text(
                job.routing
                  ? job.routeName
                  : job.listening == true
                    ? "Agent listening" : job.desktop?.workspace.title ?? "Command line session"
              )
              Text(job.phase.rawValue.capitalized).foregroundStyle(.secondary)
              Spacer()
              if job.listening != true && job.bufferSeconds > 0 {
                Button("Save moment") { s.action(job, "save") }.disabled(job.phase != .live)
              }
              Button("Stop") { s.action(job, "stop") }
            }.tile(12).disabled(s.busy || job.phase == .finalizing)
          }
        }
        Text("SAVED ON THIS MAC").eyebrow().padding(.top, 8)
        if matches.isEmpty {
          ContentUnavailableView(
            search.isEmpty ? "No saved takes yet" : "No results", systemImage: "waveform.path",
            description: Text("Your recordings, saved moments and transcripts appear here.")
          ).padding(.top, 70)
        }
        ForEach(matches, id: \.id) { job in
          VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
              SourceBadge(icon: nil, symbol: job.desktop?.workspace.symbol ?? "waveform")
              Button {
                s.selectedTake = s.selectedTake == job.id ? nil : job.id
              } label: {
                VStack(alignment: .leading, spacing: 4) {
                  Text(job.mediaFolder.lastPathComponent).lineLimit(1).font(.headline)
                  Text(caption(job))
                    .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
              }.buttonStyle(.plain)
              Button {
                if job.ownsDestination {
                  NSWorkspace.shared.activateFileViewerSelecting([job.mediaFolder])
                }
              } label: {
                Label("Show in Finder", systemImage: "folder")
              }.labelStyle(.iconOnly).disabled(!job.ownsDestination).help("Show in Finder")
              Button {
                s.selectedTake = s.selectedTake == job.id ? nil : job.id
              } label: {
                Image(systemName: s.selectedTake == job.id ? "chevron.up" : "chevron.down").frame(
                  width: 24, height: 24)
              }.buttonStyle(.plain).help("Show details")
            }
            if !job.ownsDestination {
              Text("The original folder was moved or deleted.").foregroundStyle(.secondary)
            } else if s.selectedTake == job.id {
              TakeDetail(job: job).id(job.id)
            }
          }.tile()
        }
      }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

private struct TakeDetail: View {
  @EnvironmentObject var s: Studio
  let job: Job
  @ViewState private var transcript = ""
  @ViewState private var notes = ""
  @ViewState private var generating = false
  @ViewState private var syncing = false
  @ViewState private var synced: SyncResult?
  @ViewState private var expanded = false
  @ViewState private var copied = false
  var body: some View {
    Divider()
    if job.visibleToAgents {
      Button("Copy session ID for an agent") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(job.id.uuidString, forType: .string)
      }
    }
    if let warning = job.error ?? job.warning { Text(warning).foregroundStyle(.orange) }
    if let warning = job.timingNotice {
      Label(warning, systemImage: "clock.badge.exclamationmark").foregroundStyle(.orange).font(
        .callout)
    }
    ForEach(job.tracks, id: \.file) { track in
      HStack {
        Button {
          if job.ownsDestination {
            NSWorkspace.shared.open(job.mediaFolder.appendingPathComponent(track.file))
          }
        } label: {
          Label(track.file, systemImage: "play.circle").lineLimit(1)
        }.buttonStyle(.link)
        Spacer()
        Text(clockLabel(Int(track.report.seconds))).monospacedDigit()
        if !track.report.silentChannels.isEmpty || track.report.droppedFrames > 0
          || track.report.fullScaleSamples.contains(where: { $0 > 0 })
        {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            .help(
              "Silent channels \(String(describing:track.report.silentChannels)) · \(track.report.droppedFrames) dropped frames · \(track.report.fullScaleSamples.reduce(0,+)) full-scale samples"
            )
        }
      }
    }
    if job.phase == .finished, !job.tracks.isEmpty,
      job.tracks.allSatisfy({ $0.file.hasSuffix(".wav") })
    {
      HStack {
        if job.tracks.count > 1 && job.tracks.allSatisfy({ $0.timing != nil }) {
          Button(syncing ? "Aligning…" : "Export synchronized WAVs") {
            syncing = true
            Task {
              defer { syncing = false }
              do {
                synced = try await Task.detached(priority: .utility) { try SyncExport.session(job) }
                  .value
              } catch { s.error = error.localizedDescription }
            }
          }.disabled(syncing)
        }
        if let synced {
          Button("Show copies") { NSWorkspace.shared.activateFileViewerSelecting([synced.folder]) }
        }
        if synced != nil || job.tracks.count == 1 {
          Button("Open in Timing & Phase") {
            do {
              let urls: [URL]
              if let synced {
                urls = synced.files.map { synced.folder.appendingPathComponent($0) }
              } else {
                urls = try job.tracks.map { try $0.original(in: job.checkedMediaFolder()) }
              }
              s.lab.add(urls, replace: true)
              s.select(.timing)
            } catch { s.error = error.localizedDescription }
          }.disabled(s.lab.busy)
        }
      }
      if job.tracks.contains(where: { $0.timing != nil }) {
        DisclosureGroup("Capture timing") {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(job.tracks, id: \.file) { track in
              if let t = track.timing {
                let drift = t.driftPPM.map { String(format: "%+.2f ppm", $0) } ?? "Short take"
                let start = String(format: "%.3f ms", track.offset * 1000)
                Text(
                  "\(track.file) · \(Int(track.report.sampleRate)) Hz · Start \(start) · \(drift)"
                ).lineLimit(2)
                if let issue = t.warning {
                  Text(issue).foregroundStyle(.orange)
                } else {
                  Text(
                    "\(t.blocks) blocks · \(t.sampleGaps) gaps · \(t.sampleOverlaps) overlaps · \(t.hostJitterBlocks) host steps over one frame"
                  )
                  .foregroundStyle(.secondary)
                }
              }
            }
            Text(
              "The clock rate is measured against the Mac. Devices can share a rate error while their tracks stay in sync. A probe checks actual signal delay."
            )
            .foregroundStyle(.secondary)
          }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8).font(
            .caption.monospacedDigit())
        }.font(.callout)
      }
    }
    VStack(alignment: .leading, spacing: 12) {
      if !transcript.isEmpty {
        if !notes.isEmpty {
          Text("MEETING NOTES").eyebrow()
          Text(notes).textSelection(.enabled)
          Text("Generated on this Mac. Check names and decisions against the transcript.").font(
            .caption
          ).foregroundStyle(.secondary)
        }
        HStack {
          Button(
            generating ? "Summarizing…" : notes.isEmpty ? "Summarize on Mac" : "Regenerate notes"
          ) {
            generating = true
            Task {
              defer { generating = false }
              do {
                let text = try await MeetingNotes.generate(transcript)
                try text.write(
                  to: job.checkedMediaFolder().appendingPathComponent("notes.md"), atomically: true,
                  encoding: .utf8)
                notes = text
              } catch { s.error = error.localizedDescription }
            }
          }.disabled(generating || !MeetingNotes.supported)
          Button(copied ? "Copied" : "Copy prompt & transcript") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(
              MeetingNotes.instructions + "\n\n" + transcript, forType: .string)
            copied = true
          }
          Spacer()
          Button("Open transcript") {
            if job.ownsDestination {
              NSWorkspace.shared.open(job.mediaFolder.appendingPathComponent("transcript.txt"))
            }
          }
        }
        if !MeetingNotes.supported {
          Text(
            "Local summaries require Apple Intelligence. You can copy the transcript and a summary prompt for your preferred assistant."
          ).font(.callout).foregroundStyle(.secondary)
        }
        if copied {
          Text(
            "Copied to the clipboard. Nothing was sent. Review before pasting into another service."
          ).font(.callout).foregroundStyle(Color.flow)
        }
        Text("TRANSCRIPT").eyebrow()
        Text(
          expanded
            ? transcript : String(transcript.prefix(1600)) + (transcript.count > 1600 ? "…" : "")
        ).textSelection(
          .enabled
        ).lineSpacing(4)
      }
      if transcript.count > 1600 {
        Button(expanded ? "Show less" : "Show full transcript") { expanded.toggle() }
      }
    }.task {
      guard job.ownsDestination else { return }
      transcript =
        (try? String(
          contentsOf: job.mediaFolder.appendingPathComponent("transcript.txt"), encoding: .utf8))
        ?? ""
      notes =
        (try? String(
          contentsOf: job.mediaFolder.appendingPathComponent("notes.md"), encoding: .utf8)) ?? ""
    }
  }
}

struct SettingsView: View {
  @AppStorage("agentAudioExcerpts") private var agentAudio = false
  @AppStorage(AgentPolicy.appCaptureKey) private var agentAppCapture = false
  @AppStorage(AgentPolicy.confirmAppCaptureKey) private var agentConfirmAppCapture = true
  @ViewState private var approvedCount = AgentPolicy.approvedBundles.count
  @EnvironmentObject var s: Studio
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        Text("Settings").font(.system(size: 25, weight: .bold))
        VStack(alignment: .leading, spacing: 14) {
          Picker("Open Audioflow to", selection: $s.prefs.defaultPage) {
            ForEach(Workspace.allCases.filter { $0 != .settings }) { page in
              Text(page.title).tag(page)
            }
          }.frame(maxWidth: 335)
          Divider()
          DurationMenu()
          Text(
            "Applies to new sessions. Closing the window leaves active sessions running until you stop them in the menu bar or the timer ends."
          ).font(.callout).foregroundStyle(.secondary)
          Toggle(
            "Confirm before discarding buffered audio in this window", isOn: $s.prefs.confirmStop)
        }.tile()
        VStack(alignment: .leading, spacing: 12) {
          Label("Privacy", systemImage: "lock.shield").font(.headline)
          Toggle("Let connected agents access new desktop sessions", isOn: $s.prefs.allowAgents)
          Text(
            "When enabled, agents can see, save and stop sessions started in this window and read their transcripts. Off by default."
          ).font(.callout).foregroundStyle(.secondary)
          Divider()
          Toggle("Allow connected agents to start new captures and routes", isOn: $agentAppCapture)
          Text(
            "Lets MCP agents start recordings, rolling buffers or virtual routes for running apps. Off by default. Hardware inputs always require confirmation."
          ).font(.callout).foregroundStyle(.secondary)
          if agentAppCapture {
            Toggle("Ask before an agent captures a new app", isOn: $agentConfirmAppCapture)
              .padding(.leading, 14)
            if approvedCount > 0 {
              HStack {
                Text("\(approvedCount) remembered app\(approvedCount == 1 ? "" : "s")")
                  .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Reset approved apps") {
                  AgentPolicy.clearApprovedBundles()
                  approvedCount = 0
                }
              }.padding(.leading, 14)
            }
          }
          Divider()
          Toggle("Allow connected agents to receive short audio clips", isOn: $agentAudio)
          Text(
            "Allows listening to a selected app or approved input and sharing up to 15 seconds per clip from agent-visible sessions. Audio may reach the agent’s provider. This is separate from recording. Turn off to block new clips. Local measurements remain available."
          )
          .font(.callout).foregroundStyle(.secondary)
          Button("Open macOS privacy settings") {
            if let url = URL(
              string: "x-apple.systempreferences:com.apple.preference.security?Privacy")
            {
              NSWorkspace.shared.open(url)
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading).tile()
          .onAppear { approvedCount = AgentPolicy.approvedBundles.count }
        VStack(alignment: .leading, spacing: 12) {
          Label("Input nicknames", systemImage: "pencil").font(.headline)
          Text(
            "Give hardware inputs familiar names inside Audioflow. The original system names stay the same."
          ).font(.callout).foregroundStyle(.secondary)
          if s.availableInputs.isEmpty {
            Text("Connect a microphone or interface to name it.").foregroundStyle(.secondary)
          }
          ForEach(s.availableInputs, id: \.uid) { d in
            HStack {
              Text(d.name).lineLimit(1)
              Spacer()
              TextField(
                "Nickname",
                text: Binding(
                  get: { s.prefs.aliases[d.uid] ?? "" }, set: { s.prefs.aliases[d.uid] = $0 })
              )
              .textFieldStyle(.roundedBorder).frame(width: 200)
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading).tile()
        Text("Audioflow \(version) · Open source under the MIT license").foregroundStyle(.secondary)
          .font(.callout)
      }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}
