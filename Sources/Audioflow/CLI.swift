import Foundation

enum CLI {
  static let usage = """
    Audioflow \(version) • macOS
      audioflow gui
      audioflow doctor | devices | sources | active
      audioflow start --seconds N [--pid PID ...] [--mic | --input NAME] [--channel N ...] [--buffer N] [--io-frames N]
      audioflow route --seconds N --pid PID [--pid PID ...] [--split] [--io-frames N]
      audioflow switch ID --pid PID [--pid PID ...]
      audioflow status ID | stop ID | save ID
      audioflow check FILE | sync ID
      \(TimingCLI.usage.replacingOccurrences(of:"\n",with:"\n  "))
      audioflow install-model LOCALE
      audioflow transcribe FILE [--locale en-US]
      audioflow meeting ID [--locale en-US]
      audioflow transcript ID [--offset N]
      audioflow mcp

    Start and route return a session UUID. Repeat --pid for up to four apps.
    Recording uses separate WAV files. A rolling buffer is saved only by save.
    Routing publishes a stereo mix or separate pairs until stopped or timed out.
    A live switch can briefly blend both sources. Stop first for strict separation.
    """

  static func parse(_ options: [String], positional: Bool) throws -> JSON {
    var result = JSON()
    var tokens = options[...]
    if positional, let id = tokens.popFirst() { result["id"] = id }
    while let flag = tokens.popFirst() {
      guard flag.hasPrefix("--") else { throw Failure("Expected an option, got \(flag).") }
      let key = String(flag.dropFirst(2))
      guard result[key] == nil || ["pid", "channel"].contains(key) else {
        throw Failure("Repeated option \(flag).")
      }
      if key == "mic" || key == "split" {
        result[key] = true
        continue
      }
      guard let value = tokens.popFirst() else { throw Failure("Missing value for \(flag).") }
      if key == "locale" || key == "input" {
        result[key] = value
        continue
      }
      guard let number = Int(value) else { throw Failure("Expected an integer for \(flag).") }
      if key == "pid" || key == "channel" {
        result[key + "s"] = (result[key + "s"] as? [Int] ?? []) + [number]
      } else if key == "io-frames" {
        result["ioFrames"] = number
      } else if ["seconds", "buffer", "offset"].contains(key) {
        result[key] = number
      } else {
        throw Failure("Unknown option \(flag).")
      }
    }
    return result
  }

  static func run(_ args: [String]) async throws -> Any {
    let verb = args.first ?? ""
    let rest = Array(args.dropFirst())
    if TimingCLI.verbs.contains(verb) { return try TimingCLI.run(verb, args: rest) }
    if verb == "check", rest.count == 1 {
      return try json(Report.analyze(URL(fileURLWithPath: rest[0])))
    }
    if verb == "install-model", rest.count == 1, Option.locale.valid(rest[0]) {
      guard #available(macOS 26, *) else { throw SpeechFiles.unsupported }
      _ = try await SpeechFiles.module(rest[0], install: true)
      return ["ready": rest[0]]
    }
    if verb == "transcribe", let path = rest.first {
      let options = try parse(Array(rest.dropFirst()), positional: false)
      try Command(name: "transcribe", description: "", optional: [.locale]).validate(options)
      let folder = Job.root.deletingLastPathComponent().appendingPathComponent(
        "Transcripts/\(UUID().uuidString)")
      return try await SpeechFiles.process(
        [(URL(fileURLWithPath: path), 0)], folder: folder,
        language: options["locale"] as? String ?? "en-US")
    }
    guard let cmd = Command.catalog.first(where: { $0.name == verb }) else { throw Failure(usage) }
    let params = try parse(rest, positional: cmd.required.contains(.id))
    return try await cmd.perform(params)
  }
}
