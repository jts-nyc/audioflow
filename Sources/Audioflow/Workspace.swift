import AppKit
import Foundation
import Ring

enum Workspace: String, Codable, CaseIterable, Identifiable {
  case route, buffer, meeting, record, library, timing, settings
  var id: String { rawValue }
  var title: String {
    switch self {
    case .route: "Routing"
    case .buffer: "Rolling Buffer"
    case .meeting: "Transcribe"
    case .record: "Recorder"
    case .library: "Library"
    case .timing: "Timing & Phase"
    case .settings: "Settings"
    }
  }
  var symbol: String {
    switch self {
    case .route: "arrow.triangle.branch"
    case .buffer: "gobackward"
    case .meeting: "text.bubble"
    case .record: "record.circle"
    case .library: "folder"
    case .timing: "waveform.path.ecg"
    case .settings: "gearshape"
    }
  }
}

struct SaveRule: Codable, Equatable {
  enum Pattern: String, CaseIterable, Codable {
    case both = "Name + date and time"
    case date = "Date and time"
    case custom = "Name only"
  }
  var directory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Music/Audioflow").path
  var title: String
  var pattern = Pattern.both

  static func clean(_ name: String) -> String {
    let separators = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
    let clean = name.components(separatedBy: separators).joined(separator: " ")
      .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
      .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    var result = ""
    for character in clean {
      if result.utf8.count + character.utf8.count > 100 { break }
      result.append(character)
    }
    return result.isEmpty ? "Audioflow" : result
  }

  func base(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let stamp = formatter.string(from: date)
    switch pattern {
    case .both: return Self.clean(title) + " · " + stamp
    case .date: return stamp
    case .custom: return Self.clean(title)
    }
  }

  func reserve(id: UUID = UUID(), at date: Date = Date()) throws -> URL {
    let parent = URL(fileURLWithPath: directory, isDirectory: true)
    let fm = FileManager.default
    if directory == SaveRule(title: "").directory {
      try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    }
    guard fm.isWritableFile(atPath: parent.path) else {
      throw Failure("Choose a writable save folder. \(parent.lastPathComponent) is unavailable.")
    }
    let stem = base(date)
    for n in 1...9999 {
      let url = parent.appendingPathComponent(n == 1 ? stem : "\(stem) (\(n))", isDirectory: true)
      do {
        try fm.createDirectory(
          at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data(id.uuidString.utf8).write(
          to: url.appendingPathComponent(".audioflow-id"), options: .withoutOverwriting)
        return url
      } catch CocoaError.fileWriteFileExists { continue }
    }
    throw Failure("Please choose a different name.")
  }
}

struct RoutePlan: Codable, Equatable {
  var id: UUID
  var name: String
  var split: Bool
  var ioFrames: Int? = nil
  var uid: String { "io.github.jts-nyc.Audioflow.Route." + id.uuidString }
}

struct DesktopPlan: Codable {
  let workspace: Workspace
  var route: RoutePlan?
  var save: SaveRule?
  var locale: String?
  var keepAudio = true
  var labels = [String]()
  var allowAgents = false
}

// A PID alone is not a persistent identifier. Prefer the original live process,
// then allow a unique matching bundle to appear for review before starting.
struct AppChoice: Codable, Identifiable, Equatable {
  var id = UUID()
  var pid: Int32
  var bundle: String?
  var name: String
  var enabled = true
  var birth: UInt64?

  init(target: Target, sources: [Source]) {
    pid = target.pid
    bundle = target.bundle
    birth = target.birth
    name = sources.first { $0.pid == target.pid }?.displayName ?? "PID \(target.pid)"
  }

  init(_ source: Source) {
    pid = source.pid
    bundle = source.bundleID?.isEmpty == false ? source.bundleID : nil
    name = source.displayName
    birth = (try? Target.resolve(pid))?.birth
  }

  func resolve(in sources: [Source]) -> Source? {
    if let source = sources.first(where: { $0.pid == pid }),
      let birth, af_birth(pid) == birth
    {
      return source
    }
    guard let bundle else { return nil }
    let matches = sources.filter { $0.bundleID == bundle }
    return matches.count == 1 ? matches[0] : nil
  }
}

extension Source {
  var displayName: String {
    if let name, !name.isEmpty { return name }
    if let bundleID, !bundleID.isEmpty { return bundleID }
    return "Audio process \(pid)"
  }
  var icon: NSImage? { NSRunningApplication(processIdentifier: pid)?.icon }
}

struct SourceSet: Codable, Equatable {
  var apps: [AppChoice] = []
  var input: String?
  var inputUID: String?
  var channels: [Int] = []
  var enabled: [AppChoice] { apps.filter(\.enabled) }
}

struct DeviceProfile: Codable, Identifiable {
  var id = UUID()
  var name = "Audioflow Input"
  var sources = SourceSet()
  var split = false
  var plan: RoutePlan { RoutePlan(id: id, name: name, split: split) }
}

struct Preferences: Codable {
  var devices = [DeviceProfile()]
  var aliases: [String: String] = [:]
  var buffer = SourceSet()
  var meeting = SourceSet()
  var record = SourceSet()
  var bufferSave = SaveRule(title: "Moment")
  var meetingSave = SaveRule(title: "Transcript")
  var recordSave = SaveRule(title: "Recording")
  var history = 120
  var limit = 3600
  var keepAudio = false
  var locale = "en-US"
  var allowAgents = false
  var confirmStop = true
  var defaultPage = Workspace.route

  static let key = "workspace-v2"
  static func load() -> Preferences {
    guard let data = UserDefaults.standard.data(forKey: key),
      let value = try? JSONDecoder().decode(Self.self, from: data), !value.devices.isEmpty
    else { return Preferences() }
    return value
  }
  func store() {
    if let data = try? JSONEncoder().encode(self) {
      UserDefaults.standard.set(data, forKey: Self.key)
    }
  }
}
