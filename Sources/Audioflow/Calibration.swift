import Foundation

/// Seven distinct low-level, broadband markers. No sound is played by the app.
/// Leave a half-second guard on both sides for early or late returns.
enum CalibrationProbe {
  static let markers = 7
  static func generate(rate: Int) throws -> Signal {
    guard (8000...192000).contains(rate) else {
      throw Failure("Choose a sample rate from 8 to 192 kHz.")
    }
    var samples = [Float](repeating: 0, count: 8 * rate)
    var seed: UInt32 = 731
    let length = rate / 8
    for marker in 1...markers {
      var previous: Float = 0
      for i in 0..<length {
        seed = 1_664_525 &* seed &+ 1_013_904_223
        let value = Float(Int32(bitPattern: seed)) / 2147483648.0
        let env = min(1, Float(min(i, length - 1 - i)) / Float(max(1, rate / 200)))
        samples[rate * marker + i] = 0.03 * env * (value + previous)
        previous = value
      }
    }
    return try Signal(samples, rate: rate)
  }

  static func export(in folder: URL, rate: Int) throws -> URL {
    let signal = try generate(rate: rate)
    let url = folder.appendingPathComponent(
      "Audioflow probe \(rate) Hz \(UUID().uuidString.prefix(8)).wav")
    guard !FileManager.default.fileExists(atPath: url.path) else {
      throw Failure("Choose a new file name.")
    }
    try signal.write(url)
    return url
  }
}

struct Calibration: Codable {
  let sampleRate: Int
  let matches: [Match]
  let acceptedWindows: Int
  let lagSamples: Double?
  let milliseconds: Double?
  let inverted: Bool?
  let spreadSamples: Double?
  let driftPPM: Double?
  let warnings: [String]
  let stable: Bool
  /// Tight sub-9 us interaural precision qualification (<= min(0.4, 9e-6 * rate) samples).
  var precisionTargetSamples: Double? = nil
  var subNineMicrosecond: Bool? = nil

  static func measure(
    _ reference: Signal, _ target: Signal, probe: Bool = false,
    rangeMS: Double = 250, expected: Int = 0
  ) throws -> Calibration {
    let rate = reference.rate
    guard target.rate == rate else {
      throw Failure("Reference and return must have the same sample rate.")
    }
    guard (0.1...500).contains(rangeMS), abs(Double(expected)) < Double(rate) * 30 else {
      throw Failure("Use a delay range of 0.1–500 ms.")
    }
    let radius = max(2, Int((rangeMS * Double(rate) / 1000).rounded()))
    let lower = max(0, radius - expected)
    let upper = min(reference.samples.count, target.samples.count - expected - radius)
    let length = upper - lower
    var positions = [Int]()
    let count: Int
    if probe {
      count = rate / 8
      positions = (1...CalibrationProbe.markers).map { $0 * rate }
      guard lower <= rate, upper >= rate * CalibrationProbe.markers + count else {
        throw Failure(
          "Record the complete eight-second probe and export from the same timeline start.")
      }
    } else {
      guard length >= rate / 4 else {
        throw Failure("Use a longer segment or smaller search range.")
      }
      count = min(rate / 5, length / 6)
      let steps = min(12, length / count)
      positions = (0..<steps).map { lower + (length - count) * $0 / (steps - 1) }
    }
    var matches = [Match]()
    for i in positions {
      try Task.checkCancellation()
      matches.append(
        try Match.measure(
          reference.samples, target.samples, rate: rate, first: i,
          count: count, radius: radius, expected: expected))
    }
    let valid = matches.filter {
      !$0.atLimit && $0.magnitude >= 0.45 && $0.competitor < $0.magnitude * 0.85
    }
    let lags = valid.map(\.lag)
    let lag = valid.isEmpty ? nil : median(lags)
    let spread = valid.count < 2 ? nil : lags.max()! - lags.min()!
    let signs = Set(valid.map(\.inverted))
    var issues = [String]()
    if valid.count < (probe ? positions.count : max(3, (positions.count + 1) / 2)) {
      issues.append(
        probe
          ? "One or more markers were missing, ambiguous or outside the range."
          : "Too few unique matches. Try a longer broadband passage or the calibration probe.")
    }
    if signs.count > 1 { issues.append("Polarity changed between windows.") }
    if let spread, spread > 1 {
      issues.append("Delay moved by more than one sample. Check the clock and buffer settings.")
    }
    if reference.samples.contains(where: { abs($0) >= 1 })
      || target.samples.contains(where: { abs($0) >= 1 })
    {
      issues.append("Audio reached full scale. Lower the level and measure again.")
    }
    var slopes = [Double]()
    if valid.count >= 3 {
      for i in 1..<valid.count {
        for j in 0..<i {
          let elapsed = (valid[i].seconds - valid[j].seconds) * Double(rate)
          if elapsed > 0 { slopes.append((valid[i].lag - valid[j].lag) * 1e6 / elapsed) }
        }
      }
    }
    let targetSamples = min(0.4, 9e-6 * Double(rate))
    let isStable = issues.isEmpty
    let meetsITD = isStable && spread.map { $0 <= targetSamples } == true
    return Calibration(
      sampleRate: rate, matches: matches, acceptedWindows: valid.count,
      lagSamples: lag, milliseconds: lag.map { 1000 * $0 / Double(rate) },
      inverted: signs.count == 1 ? signs.first : nil, spreadSamples: spread,
      driftPPM: slopes.isEmpty ? nil : median(slopes), warnings: issues, stable: isStable,
      precisionTargetSamples: targetSamples, subNineMicrosecond: meetsITD)
  }
}

/// A profile applies only on explicit request. Device, port, buffer, clock,
/// project compensation and plug-in changes require measuring the path again.
struct CalibrationProfile: Codable, Identifiable {
  var id = UUID()
  var created = Date()
  let path: String
  let result: Calibration
  let referenceChannel: Int
  let returnChannel: Int

  func export(in folder: URL) throws -> URL {
    guard result.stable, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw Failure("Name the path and obtain a stable measurement before saving a calibration.")
    }
    let url = folder.appendingPathComponent(
      "Calibration · \(SaveRule.clean(path)) · \(id.uuidString.prefix(8)).json")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(self).write(to: url, options: .withoutOverwriting)
    return url
  }

  static func load(_ url: URL) throws -> CalibrationProfile {
    let attrs = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard attrs.isRegularFile == true, (attrs.fileSize ?? Int.max) < 65536 else {
      throw Failure("Choose a saved Audioflow calibration JSON.")
    }
    return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
  }

  func corrected(_ reference: URL, _ target: URL, in folder: URL, flip: Bool = false) throws
    -> SyncResult
  {
    guard result.stable, result.warnings.isEmpty, let lag = result.lagSamples,
      let spread = result.spreadSamples, spread <= 1, abs(lag) <= Double(result.sampleRate) / 2,
      result.acceptedWindows >= 3
    else { throw Failure("This path needs a stable calibration before correction.") }
    let a = try PlacedAudio(reference)
    let b = try PlacedAudio(target, advance: lag, invert: flip)
    guard a.rate == b.rate, a.rate == Double(result.sampleRate),
      reference.standardizedFileURL != target.standardizedFileURL
    else {
      throw Failure("Use two separate stems at the calibration sample rate.")
    }
    // A fixed driver offset can change on every new route. Check fresh
    // common signal where available before allowing a saved shift to travel.
    guard referenceChannel > 0, referenceChannel <= a.channels, returnChannel > 0,
      returnChannel <= b.channels
    else {
      throw Failure("The selected files lack the channels measured by this profile.")
    }
    let evidence = try verify(reference: reference, returnURL: target, lag: lag)
    return try SyncExport.render(
      [a, b], in: folder, basis: "Measured electronic path • \(path) • \(evidence)")
  }

  func exactBaseline(rate: Int, reference: Int, target: Int) throws -> Double {
    guard result.stable, result.warnings.isEmpty, result.sampleRate == rate,
      referenceChannel == reference,
      returnChannel == target, let lag = result.lagSamples, abs(lag) <= Double(rate) / 2,
      (result.spreadSamples ?? 2) <= 1, result.acceptedWindows >= 3
    else {
      throw Failure(
        "The calibration must be stable and match the selected sample rate and channels.")
    }
    return lag
  }

  private func verify(reference: URL, returnURL: URL, lag: Double) throws -> String {
    let a = try AudioLane(url: reference, channel: referenceChannel).read(seconds: 15)
    let b = try AudioLane(url: returnURL, channel: returnChannel).read(seconds: 15)
    if min(a.duration, b.duration) >= 0.8 {
      var checks = [Calibration]()
      if min(a.duration, b.duration) >= 7.625 {
        checks.append(try Calibration.measure(a, b, probe: true, rangeMS: 500))
      }
      if min(a.duration, b.duration) >= 1.25 {
        checks.append(try Calibration.measure(a, b, rangeMS: 500))
      } else {
        checks.append(try Calibration.measure(a, b, rangeMS: 200))
      }
      for fresh in checks where fresh.acceptedWindows >= 3 {
        if let spread = fresh.spreadSamples, spread > 1 {
          throw Failure(
            "The offset moved during this recording. Check the selected path and measure it again.")
        }
        if let current = fresh.lagSamples, abs(current - lag) > 1 {
          throw Failure(
            String(
              format:
                "This pair differs from the profile by %.1f samples. Measure the current route again.",
              abs(current - lag)))
        }
        if fresh.stable { return "Delay verified on the selected passage" }
      }
    }
    return "Applied the selected profile. Too little matching signal to verify the current path."
  }
}
