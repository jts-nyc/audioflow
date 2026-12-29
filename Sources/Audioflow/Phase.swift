import Foundation

enum SoundcheckMode: String, CaseIterable, Codable, Identifiable {
  case drums, cabinet, direct, ensemble, bleed
  var id: String { rawValue }
  var title: String {
    switch self {
    case .drums: "Drum mics"
    case .cabinet: "Guitar cabinet"
    case .direct: "DI and amplifier"
    case .ensemble: "Ensemble"
    case .bleed: "Mic bleed"
    }
  }
  var rangeMS: Double {
    switch self {
    case .drums, .cabinet: 6
    case .direct: 25
    case .ensemble, .bleed: 40
    }
  }
  var analysisOnly: Bool { self == .ensemble || self == .bleed }
}

enum MicRole {
  static func tokens(_ name: String) -> [String] {
    name.lowercased().split { !$0.isLetter }.map(String.init)
  }
  static func protected(_ name: String) -> Bool {
    let terms = [
      "oh", "ohl", "ohr", "ohs", "room", "rooms", "amb", "ambient", "ambience", "far", "stereo",
      "outriggers", "tree",
    ]
    return tokens(name).contains {
      terms.contains($0) || $0.hasPrefix("overhead") || $0.hasPrefix("room")
    }
  }
  static func group(_ name: String) -> String? {
    guard !protected(name) else { return nil }
    let words = tokens(name)
    for (group, terms) in [
      ("Snare", ["snare", "snr", "sn", "snt", "snb"]),
      ("Kick", ["kick", "kik", "bd", "bassdrum"]),
      ("Cabinet", ["cab", "cabinet", "guitar", "gtr"]),
      ("Bass", ["bass", "di"]),
    ] where !Set(terms).isDisjoint(with: words) { return group }
    return nil
  }
}

struct PhaseChoice: Codable, Equatable {
  /// Signed integer *advance* to apply to the comparison copy. Negative delays it.
  let advanceSamples: Int
  /// Sub-sample advance refined with Blackman-windowed sinc correlation.
  var advanceSamplesExact: Double? = nil
  /// Optional acoustic all-pass rotation (frequency Hz + stage count).
  var allPassFrequencyHz: Double? = nil
  var allPassStages: Int? = nil
  let invert: Bool
  let correlation: Double
  let agreement: Double

  var effectiveAdvance: Double { advanceSamplesExact ?? Double(advanceSamples) }

  var label: String {
    let exact = effectiveAdvance
    let action = exact > 0 ? "Advance" : "Delay"
    let time: String
    if abs(exact) < 0.005 {
      time = "Keep timing"
    } else if abs(exact - exact.rounded()) < 0.01 {
      time = "\(action) \(Int(abs(exact).rounded())) samples"
    } else {
      time = String(format: "%@ %.2f samples", action, abs(exact))
    }
    let rotation =
      allPassFrequencyHz.map { String(format: " · All-pass %.0f Hz", $0) } ?? ""
    return (invert ? "Invert polarity · " : "") + time + rotation
  }
}

struct PhaseReport: Codable {
  let mode: SoundcheckMode
  let sampleRate: Int
  let windows: Int
  let times: [Double]
  let correlationAtBaseline: Double
  let baselineSamples: Int
  var baselineSamplesExact: Double? = nil
  let relativeLevelDB: Double?
  let strongestLag: Int
  var strongestLagExact: Double? = nil
  let strongestCorrelation: Double
  let attackCorrelation: Double?
  let choices: [PhaseChoice]
  let confidence: String
  let protected: Bool
  let notes: [String]
}

enum PhaseAnalyzer {
  /// A gentle band limit focuses the score on the body of the sound. The
  /// second, brighter pass checks whether a transient supports that choice.
  private static func shape(_ samples: [Float], rate: Int, low: Double, high: Double) -> [Float] {
    var output = samples
    for (hz, hp) in [(low, true), (min(high, Double(rate) * 0.46), false)] {
      let w = 2 * Double.pi * hz / Double(rate)
      let c = cos(w)
      let alpha = sin(w) / sqrt(2.0)
      let b = (hp ? 1 + c : 1 - c) / (2 * (1 + alpha))
      let a1 = -2 * c / (1 + alpha)
      let a2 = (1 - alpha) / (1 + alpha)
      var x1 = 0.0
      var x2 = 0.0
      var y1 = 0.0
      var y2 = 0.0
      for i in output.indices {
        let x = Double(output[i])
        let y = b * (x + (hp ? -2 : 2) * x1 + x2) - a1 * y1 - a2 * y2
        output[i] = Float(y)
        x2 = x1
        x1 = x
        y2 = y1
        y1 = y
      }
    }
    return output
  }

  private static func windows(
    _ signal: Signal, from lo: Int, to hi: Int, length: Int, mode: SoundcheckMode
  ) -> [Int] {
    let rate = signal.rate
    guard hi - lo >= length else { return [] }
    if mode != .drums {
      let n = min(20, (hi - lo) / length)
      return (0..<n).map { lo + (hi - lo - length) * $0 / max(n - 1, 1) }
    }
    let hop = max(1, rate / 200)
    let pre = rate * 6 / 1000
    var levels = [(Int, Float)]()
    for i in stride(from: lo + pre, through: hi - length + pre, by: hop) {
      let peak = signal.samples[i..<min(hi, i + hop)].reduce(Float(0)) { max($0, abs($1)) }
      levels.append((i - pre, peak))
    }
    let threshold = (levels.map(\.1).max() ?? 0) * 0.2
    var selected = [Int]()
    for (i, peak) in levels.sorted(by: { $0.1 > $1.1 }) where peak > threshold {
      if selected.allSatisfy({ abs($0 - i) > rate * 9 / 100 }) { selected.append(i) }
      if selected.count == 24 { break }
    }
    return selected.sorted()
  }

  static func study(
    _ reference: Signal, _ target: Signal, mode: SoundcheckMode = .drums,
    protected: Bool = false, baseline: Int = 0, baselineExact: Double? = nil, rangeMS: Double? = nil
  ) throws -> PhaseReport {
    let rate = reference.rate
    let exactBase = baselineExact ?? Double(baseline)
    let intBaseline = Int(exactBase.rounded())
    guard rate == target.rate, abs(exactBase) <= Double(rate) / 2,
      (0.2...50).contains(rangeMS ?? mode.rangeMS)
    else {
      throw Failure("Use matching sample rates and a search distance of 0.2–50 ms.")
    }
    let radius = max(3, Int(Double(rate) * (rangeMS ?? mode.rangeMS) / 1000))
    let length = rate * (mode == .drums ? 34 : 100) / 1000
    let lo = max(0, radius - intBaseline)
    let hi = min(reference.samples.count, target.samples.count - radius - intBaseline)
    let starts = windows(reference, from: lo, to: hi, length: length, mode: mode)
    let x = shape(reference.samples, rate: rate, low: 50, high: 4500)
    let y = shape(target.samples, rate: rate, low: 50, high: 4500)
    var curves = [[Double]]()
    var levels = [Double]()
    var used = [Int]()
    for start in starts {
      try Task.checkCancellation()
      let curve = try Match.curve(
        x, y, rate: rate, first: start, count: length, radius: radius, expected: intBaseline)
      guard curve.contains(where: { abs($0) > 1e-6 }) else { continue }
      curves.append(curve)
      used.append(start)
      let levelA = x[start..<(start + length)].reduce(0.0) { $0 + Double($1) * Double($1) }
      let levelB = y[(start + intBaseline)..<(start + intBaseline + length)].reduce(0.0) {
        $0 + Double($1) * Double($1)
      }
      if levelA > 0 && levelB > 0 { levels.append(10 * log10(levelB / levelA)) }
    }
    guard curves.count >= 3 else {
      throw Failure("Find three or more clear hits or a longer passage on both inputs.")
    }
    let center = (0...2 * radius).map { i in median(curves.map { $0[i] }) }
    let peak = center.indices.max { abs(center[$0]) < abs(center[$1]) }!
    let score = abs(center[peak])
    let lag = peak - radius
    let locked = protected || mode.analysisOnly
    var notes = [String]()
    if protected {
      notes.append("Preserve this overhead, room or stereo relationship. Measurements only.")
    }
    if mode == .ensemble {
      notes.append("Distance between mics can be intentional. Keep the ensemble timing.")
    }
    if mode == .bleed {
      notes.append(
        "Relative level includes mic gain and other sound. Check a solo voice before attributing bleed."
      )
    }
    let referenceClips = reference.samples.contains { abs($0) >= 1 }
    let targetClips = target.samples.contains { abs($0) >= 1 }
    if referenceClips || targetClips {
      notes.append("At least one input reached full scale. Try a cleaner passage.")
    }

    func refineExactLag(at index: Int, sign: Double) -> Double {
      let intShift = index - radius + intBaseline
      guard index > 0 && index < center.count - 1 else { return Double(intShift) }
      var deltas = [Double]()
      for (wIdx, _) in used.enumerated() {
        let localScore = curves[wIdx][index]
        guard (localScore < 0) == (sign < 0), abs(localScore) > 0.2 else { continue }
        let ref = Match.refineCurvePeak(curves[wIdx], peak: index)
        if abs(ref.coefficient) > 0.2 {
          deltas.append(ref.delta)
        }
      }
      guard !deltas.isEmpty else { return Double(intShift) }
      let med = median(deltas)
      return Double(intShift) + (abs(med) < 0.001 ? 0.0 : med)
    }

    let exactStrongest = refineExactLag(at: peak, sign: center[peak])
    var candidates = [PhaseChoice]()
    func add(_ index: Int, refine: Bool = true) {
      let invert = center[index] < 0
      let value = index - radius + intBaseline
      if candidates.contains(where: { $0.advanceSamples == value && $0.invert == invert }) {
        return
      }
      let supporting = curves.filter { ($0[index] < 0) == invert && abs($0[index]) > 0.2 }.count
      let exact = refine ? refineExactLag(at: index, sign: center[index]) : Double(value)
      candidates.append(
        PhaseChoice(
          advanceSamples: value,
          advanceSamplesExact: exact,
          invert: invert, correlation: abs(center[index]),
          agreement: Double(supporting) / Double(curves.count)))
    }
    add(peak)
    let separation = max(4, rate / 2500)
    let others = (1..<(center.count - 1)).filter { i in
      abs(i - peak) >= separation && abs(center[i]) >= abs(center[i - 1])
        && abs(center[i]) > abs(center[i + 1])
        && abs(center[i]) > 0.75 * score
    }
    if let opposite = others.filter({ (center[$0] < 0) != (center[peak] < 0) }).max(by: {
      abs(center[$0]) < abs(center[$1])
    }) {
      add(opposite)
    }
    if center[radius] < -0.3 { add(radius, refine: false) }
    let ambiguous = !others.isEmpty
    // Offer an optional 1-stage first-order all-pass audition choice when
    // phase rotation improves over zero-delay baseline correlation.
    if !locked && !mode.analysisOnly && !candidates.isEmpty {
      let apFreq = mode == .drums ? 180.0 : 320.0
      if let filter = try? AllPassFilter(frequencyHz: apFreq, sampleRate: rate) {
        let rotated = filter.apply(target.samples, stages: 1)
        let shapedRot = shape(rotated, rate: rate, low: 50, high: 4500)
        var rotScores = [Double]()
        rotScores.reserveCapacity(used.count)
        for start in used {
          let c = try Match.curve(
            x, shapedRot, rate: rate, first: start, count: length, radius: 2,
            expected: intBaseline)
          rotScores.append(c[2])
        }
        let rotMedian = median(rotScores)
        let baseAbs = abs(center[radius])
        if abs(rotMedian) >= 0.45 && abs(rotMedian) > baseAbs + 0.05 {
          let rotInvert = rotMedian < 0
          let matching = rotScores.filter { ($0 < 0) == rotInvert && abs($0) > 0.2 }.count
          let rotAgree = Double(matching) / Double(max(1, rotScores.count))
          candidates.append(
            PhaseChoice(
              advanceSamples: intBaseline,
              advanceSamplesExact: exactBase,
              allPassFrequencyHz: apFreq,
              allPassStages: 1,
              invert: rotInvert,
              correlation: abs(rotMedian),
              agreement: rotAgree))
        }
      }
    }
    var bright: Double?
    if score >= 0.3, !locked {
      let a = shape(reference.samples, rate: rate, low: 900, high: 11000)
      let b = shape(target.samples, rate: rate, low: 900, high: 11000)
      let scores = try used.map { start in
        try Match.curve(
          a, b, rate: rate, first: start, count: length, radius: radius, expected: intBaseline)[peak]
      }
      bright = median(scores)
    }
    let reliable = score >= 0.35 && candidates[0].agreement >= 0.7 && abs(lag) < radius
    let corroborated = bright.map { $0 * (center[peak] < 0 ? -1 : 1) > 0.25 } ?? false
    if !reliable {
      notes.append("The hits do not support a repeatable delay. Keep the original timing.")
    } else if ambiguous {
      notes.append(
        "Multiple alignments reinforce the body of the sound. Compare the attack and the mono sum by ear."
      )
    }
    if reliable && !locked && !corroborated {
      notes.append(
        "The high frequencies do not confirm the strongest match. This is a listening option, not an arrival-time estimate."
      )
    }
    let aligned =
      reliable && !locked && !ambiguous && candidates.first?.advanceSamples == 0
      && abs(candidates.first?.effectiveAdvance ?? 0) < 0.05
      && candidates.first?.invert == false
    if aligned {
      notes.append("The strongest repeatable match is at the original timing and polarity.")
    }
    let confidence =
      aligned
      ? "Already aligned"
      : locked
        ? "Preserve"
        : !reliable
          ? "Inconclusive"
          : ambiguous || !corroborated || referenceClips || targetClips ? "Audition" : "Strong"
    return PhaseReport(
      mode: mode, sampleRate: rate, windows: curves.count,
      times: used.map { Double($0) / Double(rate) },
      correlationAtBaseline: center[radius], baselineSamples: intBaseline,
      baselineSamplesExact: exactBase,
      relativeLevelDB: levels.isEmpty ? nil : median(levels),
      strongestLag: lag + intBaseline, strongestLagExact: exactStrongest,
      strongestCorrelation: center[peak], attackCorrelation: bright,
      choices: locked || !reliable || aligned ? [] : candidates, confidence: confidence,
      protected: locked, notes: notes)
  }
}

/// Naming is a hint for the user to review. Never infer a pair from a group
/// with missing or extra members, or from different numbered Logic takes.
struct MicPair: Identifiable {
  let id: String
  let reference: AudioLane
  let target: AudioLane
  var mode: SoundcheckMode {
    switch id {
    case "Bass": .direct
    case "Cabinet": .cabinet
    default: .drums
    }
  }

  static func suggest(_ tracks: [AudioLane]) -> [MicPair] {
    let groups = Dictionary(grouping: tracks, by: { MicRole.group($0.title) })
    return groups.keys.compactMap { $0 }.sorted().compactMap { id in
      guard let pair = groups[id], pair.count == 2, pair[0] != pair[1] else { return nil }
      func take(_ title: String) -> String? {
        guard let i = title.lastIndex(of: "#") else { return nil }
        return String(title[title.index(after: i)...].prefix(while: \.isNumber))
      }
      guard take(pair[0].title) == take(pair[1].title) else { return nil }
      let reference =
        pair.first { !Set(MicRole.tokens($0.title)).isDisjoint(with: ["in", "top", "di", "snt"]) }
        ?? pair.min { $0.title.count < $1.title.count }!
      let target = pair[0] == reference ? pair[1] : pair[0]
      return MicPair(id: id, reference: reference, target: target)
    }
  }
}
