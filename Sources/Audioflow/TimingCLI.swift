import Foundation

/// Local paths stay in the native CLI and GUI. The MCP schema accepts only
/// existing, explicitly shared Audioflow sessions.
enum TimingCLI {
  static let verbs = ["probe", "calibrate", "phase", "compensate", "soundcheck"]
  static let usage = """
    audioflow probe FOLDER [--rate 48000]
    audioflow calibrate REFERENCE|@probe RETURN [--save-to FOLDER --name PATH]
    audioflow compensate PROFILE.json REFERENCE RETURN --export FOLDER [--invert]
    audioflow phase REFERENCE TARGET [--mode drums|cabinet|direct|ensemble|bleed]
        [--profile FILE] [--left OH-L --right OH-R] [--export FOLDER --choice 1]
    audioflow soundcheck FOLDER [--start S] [--seconds S]
    Calibration and phase options include --start S, --seconds S, --range-ms MS,
    --reference-channel N and --target-channel N. Channels start at one.
    """

  static func run(_ verb: String, args: [String]) throws -> Any {
    let n = verb == "compensate" ? 3 : ["probe", "soundcheck"].contains(verb) ? 1 : 2
    guard args.count >= n else { throw Failure(usage) }
    let paths = args.prefix(n).map { URL(fileURLWithPath: $0) }
    let common: Set<String> = [
      "--start", "--seconds", "--range-ms", "--reference-channel", "--target-channel",
    ]
    let allowed: Set<String>
    switch verb {
    case "probe": allowed = ["--rate"]
    case "compensate": allowed = ["--export", "--invert"]
    case "soundcheck": allowed = ["--start", "--seconds"]
    case "calibrate": allowed = common.union(["--save-to", "--name"])
    case "phase":
      allowed = common.union(["--left", "--right", "--mode", "--choice", "--export", "--profile"])
    default: throw Failure(usage)
    }
    var tokens = args.dropFirst(n)
    var options = [String: String]()
    while let key = tokens.popFirst() {
      guard allowed.contains(key), options[key] == nil else {
        throw Failure("Unknown or repeated option \(key).")
      }
      if key == "--invert" {
        options[key] = "yes"
        continue
      }
      guard let value = tokens.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
        throw Failure("Missing value for \(key).")
      }
      options[key] = value
    }
    func integer(_ key: String, _ fallback: Int) throws -> Int {
      guard let s = options[key] else { return fallback }
      guard let value = Int(s), value > 0 else {
        throw Failure("Expected a positive integer for \(key).")
      }
      return value
    }
    func number(_ key: String) throws -> Double? {
      guard let s = options[key] else { return nil }
      guard let value = Double(s), value.isFinite else {
        throw Failure("Expected a number for \(key).")
      }
      return value
    }
    func url(_ key: String) -> URL? { options[key].map { URL(fileURLWithPath: $0) } }
    if verb == "probe" {
      return [
        "file": try CalibrationProbe.export(in: paths[0], rate: integer("--rate", 48000)).path
      ]
    }
    if verb == "compensate" {
      guard let folder = url("--export") else { throw Failure(usage) }
      let profile = try CalibrationProfile.load(paths[0])
      return try json(
        profile.corrected(paths[1], paths[2], in: folder, flip: options["--invert"] != nil))
    }
    let start = try number("--start") ?? 0
    let seconds = try number("--seconds") ?? 12
    if verb == "soundcheck" { return try batch(paths[0], start: start, seconds: seconds) }
    let a = AudioLane(url: paths[0], channel: try integer("--reference-channel", 1))
    let b = AudioLane(url: paths[1], channel: try integer("--target-channel", 1))
    let range = try number("--range-ms")
    let probe = args[0] == "@probe" && verb == "calibrate"
    if probe && options["--reference-channel"] != nil {
      throw Failure("The generated probe is mono.")
    }
    let target = try b.read(start: start, seconds: probe ? min(8, seconds) : seconds)
    let reference =
      try probe
      ? CalibrationProbe.generate(rate: target.rate) : a.read(start: start, seconds: seconds)
    if verb == "calibrate" {
      let result = try Calibration.measure(reference, target, probe: probe, rangeMS: range ?? 250)
      var response = try json(result) as! JSON
      if let folder = url("--save-to") {
        guard let name = options["--name"] else {
          throw Failure("Name the signal path with --name.")
        }
        if result.stable {
          let profile = CalibrationProfile(
            path: name, result: result, referenceChannel: a.channel, returnChannel: b.channel)
          response["profile"] = try profile.export(in: folder).path
        }
      } else if options["--name"] != nil {
        throw Failure("Use --save-to with --name.")
      }
      return response
    }
    guard let mode = SoundcheckMode(rawValue: options["--mode"] ?? "drums") else {
      throw Failure(usage)
    }
    var bed: (Signal, Signal)?
    if let left = url("--left"), let right = url("--right") {
      bed = try (
        AudioLane(url: left).read(start: start, seconds: seconds),
        AudioLane(url: right).read(start: start, seconds: seconds)
      )
    } else if options["--left"] != nil || options["--right"] != nil {
      throw Failure("Select both sides of the stereo bed.")
    }
    var baseline = 0
    var baselineExact: Double? = nil
    if let url = url("--profile") {
      let profile = try CalibrationProfile.load(url)
      let exact = try profile.exactBaseline(
        rate: target.rate, reference: a.channel, target: b.channel)
      baselineExact = exact
      baseline = Int(exact.rounded())
    }
    let study = try Soundcheck(
      reference, target, bed: bed, mode: mode, protected: MicRole.protected(b.title),
      baseline: baseline, baselineExact: baselineExact, rangeMS: range)
    if let output = url("--export") {
      return try json(study.export(integer("--choice", 1), in: output))
    }
    guard options["--choice"] == nil else {
      throw Failure("Specify --export to write a listening comparison.")
    }
    return try json(study.report)
  }

  static func batch(_ folder: URL, start: Double, seconds: Double) throws -> JSON {
    let urls = try FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
      options: .skipsHiddenFiles)
    let tracks = try urls.filter { url in
      guard ["wav", "aif", "aiff", "caf"].contains(url.pathExtension.lowercased()) else {
        return false
      }
      let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      return info.isRegularFile == true && info.isSymbolicLink != true
    }.map { AudioLane(url: $0) }.sorted { $0.title < $1.title }
    guard (2...32).contains(tracks.count) else {
      throw Failure("Use a folder with 2–32 matching stems from one take.")
    }
    let pairs = MicPair.suggest(tracks)
    var results = [JSON]()
    let matched = Set(pairs.flatMap { [$0.reference.url, $0.target.url] })
    let unchanged = tracks.filter { !matched.contains($0.url) }.map(\.title)
    for pair in pairs {
      let key = pair.id
      let primary = pair.reference
      let other = pair.target
      var row: JSON = ["group": key, "reference": primary.title, "target": other.title]
      do {
        let report = try PhaseAnalyzer.study(
          primary.read(start: start, seconds: seconds), other.read(start: start, seconds: seconds),
          mode: pair.mode)
        row["analysis"] = try json(report)
      } catch { row["warning"] = error.localizedDescription }
      results.append(row)
    }
    return ["pairs": results, "unchanged": unchanged.sorted(), "analysisOnly": true]
  }
}

extension CalibrationProfile {
  func baseline(rate: Int, reference: Int, target: Int) throws -> Int {
    guard result.stable, result.warnings.isEmpty, result.sampleRate == rate,
      referenceChannel == reference,
      returnChannel == target, let lag = result.lagSamples, abs(lag) <= Double(rate) / 2,
      (result.spreadSamples ?? 2) <= 1, result.acceptedWindows >= 3
    else {
      throw Failure(
        "The calibration must be stable and match the selected sample rate and channels.")
    }
    return Int(lag.rounded())
  }
}
