import Foundation

/// The comparison is moved as one whole signal. The optional stereo bed is
/// never shifted or polarity-inverted. All file writes go to a new directory.
struct Soundcheck {
  let reference: Signal
  let comparison: Signal
  let bed: (Signal, Signal)?
  let report: PhaseReport

  init(
    _ a: Signal, _ b: Signal, bed: (Signal, Signal)? = nil,
    mode: SoundcheckMode = .drums, protected: Bool = false, baseline: Int = 0,
    rangeMS: Double? = nil
  ) throws {
    if let bed, bed.0.rate != a.rate || bed.1.rate != a.rate {
      throw Failure("Stereo bed must match the source sample rate.")
    }
    reference = a
    comparison = b
    self.bed = bed
    report = try PhaseAnalyzer.study(
      a, b, mode: mode, protected: protected, baseline: baseline, rangeMS: rangeMS)
  }

  func choice(_ index: Int) throws -> PhaseChoice {
    guard !report.protected, index >= 1, index <= report.choices.count else {
      throw Failure("Choose an available audition from this soundcheck.")
    }
    return report.choices[index - 1]
  }

  func clips(_ index: Int, stereo: Bool) throws -> [Clip] {
    let change = try choice(index)
    let rate = reference.rate
    let start = max(0, -change.advanceSamples)
    let a = reference.samples
    let b = comparison.samples
    let end = min(
      a.count, b.count, b.count - change.advanceSamples,
      bed?.0.samples.count ?? Int.max, bed?.1.samples.count ?? Int.max, start + 15 * rate)
    guard end - start >= rate / 10 else { throw Failure("Too little overlap for a preview.") }
    func render(_ advance: Int, invert: Bool) throws -> Clip {
      var samples = [Float]()
      samples.reserveCapacity((end - start) * (stereo ? 2 : 1))
      for i in start..<end {
        let x = a[i]
        let y = b[i + advance] * (invert ? -1 : 1)
        var l = x
        var r = y
        if let bed {
          let center = 0.5 * (x + y)
          l = (bed.0.samples[i] + center) / 2
          r = (bed.1.samples[i] + center) / 2
        }
        if stereo {
          samples.append(l)
          samples.append(r)
        } else {
          samples.append(0.5 * (l + r))
        }
      }
      return try Clip(
        rate: rate, channels: stereo ? 2 : 1, start: Double(start) / Double(rate), drops: 0,
        samples: samples)
    }
    return try [render(0, invert: false), render(change.advanceSamples, invert: change.invert)]
  }

  struct Preview: Codable {
    let folder: URL
    let choice: PhaseChoice
    let stereoLayout: String
    let matching: [String]
    let gains: [[Double]]
    let analysis: PhaseReport
  }

  func export(_ index: Int, in parent: URL) throws -> Preview {
    let selected = try choice(index)
    let folder = try SyncExport.newFolder(in: parent, name: "Soundcheck")
    var completed = false
    defer { if !completed { try? FileManager.default.removeItem(at: folder) } }
    var matching = [String]()
    var gains = [[Double]]()
    for stereo in [false, true] {
      let pair = try clips(index, stereo: stereo)
      let layout = stereo ? "Stereo" : "Mono"
      let match = try Analysis.match(Analysis(pair[0]), Analysis(pair[1]), allowNull: true)
      matching.append(match.method)
      gains.append(match.gains)
      for (i, clip) in pair.enumerated() {
        let name = (i == 0 ? "A · Original" : "B · Adjusted") + " · \(layout).wav"
        let writer = try Writer(
          url: folder.appendingPathComponent(name), rate: Double(clip.rate), channels: clip.channels
        )
        defer { writer.close() }
        let gain = Float(match.gains[i])
        try writer.write(clip.samples.map { $0 * gain }[...])
      }
    }
    let preview = Preview(
      folder: folder, choice: selected,
      stereoLayout: bed == nil
        ? "Reference left, comparison right" : "Centered pair with original stereo bed",
      matching: matching, gains: gains, analysis: report)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(preview).write(
      to: folder.appendingPathComponent("soundcheck.json"), options: .atomic)
    completed = true
    return preview
  }
}
