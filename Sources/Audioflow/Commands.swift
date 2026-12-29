import Foundation
import Speech

typealias JSON = [String: Any]
let version: String =
  (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.5.0"

func json(_ value: some Encodable) throws -> Any {
  let encoder = JSONEncoder()
  encoder.dateEncodingStrategy = .iso8601
  return try JSONSerialization.jsonObject(with: encoder.encode(value))
}

func string(_ value: Any, pretty: Bool = false) throws -> String {
  let options: JSONSerialization.WritingOptions =
    pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.withoutEscapingSlashes]
  let bytes = try JSONSerialization.data(withJSONObject: value, options: options)
  return String(decoding: bytes, as: UTF8.self)
}

extension Job {
  func result() throws -> JSON {
    var data = try json(self) as! JSON
    data["folder"] = mediaFolder.path
    data.removeValue(forKey: "desktop")
    data.removeValue(forKey: "destination")
    data.removeValue(forKey: "rejectedSwitch")
    data.removeValue(forKey: "agentInitiated")
    if let input { data["input"] = ["name": input.name, "channels": input.channels] as JSON }
    if routing {
      data["device"] = routeName
      if isSplit {
        let base = (input?.channels.count ?? 0) + 1
        data["stereoPairs"] = targets.enumerated().map { i, target in
          ["pid": Int(target.pid), "left": base + 2 * i, "right": base + 2 * i + 1]
        }
      }
    } else {
      var order = targets.map { "PID " + String($0.pid) }
      if let input { order.append(input.name) }
      data["trackOrder"] = order.enumerated().map {
        ["track": $0.offset + 1, "source": $0.element] as JSON
      }
    }
    return data
  }
}

enum Option: String, CaseIterable {
  case id, pids, mic, input, channels, seconds, buffer, locale, offset, split, ioFrames

  var schema: JSON {
    switch self {
    case .id: return ["type": "string", "format": "uuid", "description": "Audioflow session UUID"]
    case .pids:
      return [
        "type": "array", "items": ["type": "integer", "minimum": 1, "maximum": Int32.max] as JSON,
        "minItems": 1, "maxItems": 4, "uniqueItems": true,
        "description": "Exact Core Audio client PIDs",
      ]
    case .input: return ["type": "string", "description": "Exact input device name instead of mic"]
    case .channels:
      return [
        "type": "array", "items": ["type": "integer", "minimum": 1] as JSON, "maxItems": 8,
        "minItems": 1, "uniqueItems": true,
      ]
    case .split:
      return [
        "type": "boolean", "default": false,
        "description":
          "One stereo pair per app, in PID order. Requires 2–4 apps and a restart to change them.",
      ]
    case .ioFrames:
      return [
        "type": "integer", "minimum": 14, "maximum": 4096,
        "description":
          "Optional virtual aggregate I/O buffer size in frames (14–4096). Leaves hardware devices unchanged when omitted.",
      ]
    case .mic:
      return [
        "type": "boolean", "default": false,
        "description": "Include the default audio input as a separate track",
      ]
    case .seconds: return ["type": "integer", "minimum": 1, "maximum": 7200]
    case .buffer:
      return [
        "type": "integer", "minimum": 0, "maximum": 600,
        "description": "Keep only the last N seconds in RAM. Save before timeout.",
      ]
    case .locale: return ["type": "string", "default": "en-US", "maxLength": 64]
    case .offset: return ["type": "integer", "minimum": 0, "default": 0]
    }
  }

  func valid(_ value: Any) -> Bool {
    func integer(_ obj: Any) -> Int? {
      guard let n = obj as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
      return n as? Int
    }
    switch self {
    case .id: return (value as? String).flatMap(UUID.init(uuidString:)) != nil
    case .input: return (value as? String).map { !$0.isEmpty && $0.count <= 256 } ?? false
    case .pids, .channels:
      guard let list = value as? [Any], (1...(self == .pids ? 4 : 8)).contains(list.count) else {
        return false
      }
      let numbers = list.compactMap(integer)
      return Set(numbers).count == list.count
        && numbers.allSatisfy { (1...Int(Int32.max)).contains($0) }
    case .mic, .split:
      return (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
    case .ioFrames: return integer(value).map { (14...4096).contains($0) } ?? false
    case .seconds: return integer(value).map { (1...7200).contains($0) } ?? false
    case .buffer: return integer(value).map { (0...600).contains($0) } ?? false
    case .locale:
      return (value as? String)?.range(of: #"^[a-zA-Z0-9_-]{1,64}$"#, options: .regularExpression)
        != nil
    case .offset: return (integer(value) ?? -1) >= 0
    }
  }
}

struct Command {
  let name: String
  let description: String
  var required: [Option] = []
  var optional: [Option] = []
  var readOnly: Bool = true

  static let catalog = [
    Command(
      name: "doctor",
      description: "Check macOS, supported speech models and audio device visibility."),
    Command(
      name: "sources",
      description:
        "List Core Audio client PIDs, bundle IDs and output activity. Active does not imply audible."
    ),
    Command(
      name: "devices",
      description: "List audio devices with channel counts, default flags and sample rates."),
    Command(
      name: "active",
      description: "List active Audioflow sessions and armed sources. No audio data."),
    Command(
      name: "start",
      description:
        "Record requested app PIDs and/or explicitly requested default input to separate local tracks. Starts a bounded session. Check phase.",
      required: [.seconds], optional: [.pids, .mic, .input, .channels, .buffer, .ioFrames],
      readOnly: false),
    Command(
      name: "route",
      description:
        "Expose app audio on this Mac until stopped or timed out. Stereo mix by default. Use split for separate stereo pairs.",
      required: [.seconds, .pids], optional: [.split, .ioFrames], readOnly: false),
    Command(
      name: "switch",
      description:
        "Replace apps on an active stereo route with the same output. Audio may overlap briefly. For strict separation, stop and restart instead.",
      required: [.id, .pids], readOnly: false),
    Command(
      name: "status",
      description: "Get phase, tracks, local paths and completed quality reports for one session.",
      required: [.id]),
    Command(
      name: "stop",
      description:
        "Stop one session. Finalizes recordings, discards unsaved rolling audio or removes the input.",
      required: [.id], readOnly: false),
    Command(
      name: "save",
      description: "Save the rolling window to a new local take. The parent keeps buffering.",
      required: [.id], readOnly: false),
    Command(
      name: "sync",
      description:
        "Export new synchronized WAV copies of one finished multitrack take into a fresh subfolder, trimming to common time. No changes to originals.",
      required: [.id], readOnly: false),
    Command(
      name: "meeting",
      description:
        "Transcribe a finished recording locally (meetings, lectures, or imported audio). Replaces its previous transcript. Returns metadata only.",
      required: [.id], optional: [.locale], readOnly: false),
    Command(
      name: "transcript",
      description:
        "Read up to 8000 characters of a session transcript into this conversation for second-pass notes or analysis. Requires user intent to share text.",
      required: [.id], optional: [.offset]),
  ]

  func validate(_ args: JSON) throws {
    for key in required where args[key.rawValue] == nil {
      throw Failure("Missing \(key.rawValue).")
    }
    for (key, value) in args {
      guard let option = Option(rawValue: key), (required + optional).contains(option),
        option.valid(value)
      else { throw Failure("Invalid option or value for \(key).") }
    }
  }

  func perform(_ args: JSON, fromAgent: Bool = false) async throws -> Any {
    try validate(args)
    let pids = (args["pids"] as? [Int] ?? []).map { Int32($0) }
    switch name {
    case "doctor":
      let count = try Device.list().count
      let activeCount = (try? Job.activeJobs().count) ?? 0
      var result: JSON = [
        "agentAppCapture": AgentPolicy.appCaptureEnabled,
        "agentConfirmAppCapture": AgentPolicy.confirmAppCapture,
        "agentAudioExcerpts": Listening.enabled,
        "activeSessions": activeCount,
        "maxConcurrentSessions": Job.maxActiveSessions,
        "version": version,
        "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
        "deviceCount": count, "capturePermission": "not_checked",
        "bundled": Bundle.main.bundleIdentifier != nil, "transcription": false,
      ]
      if #available(macOS 26, *) {
        result["transcription"] = SpeechTranscriber.isAvailable
        let locales = await SpeechTranscriber.installedLocales
        var ready = [String]()
        for locale in locales {
          let module = SpeechTranscriber(locale: locale, preset: .transcription)
          if await AssetInventory.status(forModules: [module]) == .installed {
            ready.append(locale.identifier)
          }
        }
        result["installedLocales"] = ready.sorted()
      }
      return result
    case "sources": return try json(Source.list())
    case "devices": return try json(Device.list())
    case "active": return try Job.activeJobs().filter(\.visibleToAgents).map { try $0.result() }
    case "start", "route":
      if fromAgent { try AgentPolicy.authorizeCapture() }
      return try Job.launch(
        pids: pids, mic: args["mic"] as? Bool ?? false, seconds: args["seconds"] as! Int,
        buffer: args["buffer"] as? Int ?? 0, routing: name == "route",
        device: args["input"] as? String, channels: args["channels"] as? [Int] ?? [],
        split: args["split"] as? Bool ?? false, ioFrames: args["ioFrames"] as? Int,
        agentInitiated: fromAgent
      ).result()
    default: break
    }
    let job = try Job.load(args["id"] as! String)
    guard job.visibleToAgents else { throw Failure("Private desktop session.") }
    switch name {
    case "status": return try job.result()
    case "sync": return try json(SyncExport.session(job))
    case "stop", "save", "switch":
      if fromAgent && name == "switch" { try AgentPolicy.authorizeCapture() }
      return try job.request(name, targets: pids.map(Target.resolve), fromAgent: fromAgent).result()
    case "meeting":
      guard job.phase == .finished, !job.tracks.isEmpty else {
        throw Failure("Expected a finalized recording.")
      }
      let base = job.tracks.map(\.offset).min() ?? 0
      let folder = try job.checkedMediaFolder()
      let files = job.tracks.map { (folder.appendingPathComponent($0.file), $0.offset - base) }
      return try await SpeechFiles.process(
        files, folder: job.mediaFolder, language: args["locale"] as? String ?? "en-US")
    case "transcript":
      return try SpeechFiles.page(
        folder: job.checkedMediaFolder(), offset: args["offset"] as? Int ?? 0)
    default: throw Failure("Unsupported command.")
    }
  }
}
