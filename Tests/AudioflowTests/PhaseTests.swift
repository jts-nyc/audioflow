import Foundation
import Testing

@testable import Audioflow

private func testHits(rate: Int = 16000, seed: UInt32 = 412) throws -> Signal {
  var samples = [Float](repeating: 0, count: rate * 3)
  var state = seed
  for hit in 1...10 {
    let at = hit * rate / 4
    for i in 0..<(rate / 16) {
      state = 1_664_525 &* state &+ 1_013_904_223
      samples[at + i] = Float(
        Double(Int32(bitPattern: state)) / 6e9 * exp(-Double(i) / (Double(rate) * 0.012)))
    }
  }
  return try Signal(samples, rate: rate)
}

@Test func phaseFindsEarlierLaterAndReversedHits() throws {
  let a = try testHits()
  for (delay, gain) in [(-19, Float(0.65)), (12, Float(-0.55)), (0, Float(-0.75))] {
    let b = try shifted(a, delay: delay, gain: gain)
    let result = try PhaseAnalyzer.study(a, b)
    let first = try #require(result.choices.first)
    #expect(abs(first.advanceSamples - delay) <= 1)
    #expect(first.invert == (gain < 0))
    #expect(first.correlation > 0.99)
    #expect(first.agreement > 0.99)
    #expect(result.windows >= 8)
    #expect(result.confidence == "Strong")
  }
}

@Test func phaseProtectsSpaceAndDoesNotGuessOnUnrelatedSignals() throws {
  let a = try testHits()
  let b = try shifted(a, delay: 22)
  for name in ["room L", "Stereo pair", "OH-L", "OHR", "OH2", "Overhead 2", "Far mic", "Ambient"] {
    #expect(MicRole.protected(name))
  }
  #expect(!MicRole.protected("Snare Bottom"))
  #expect(MicRole.group("SNR TOP") == "Snare")
  #expect(MicRole.group("Kick Out") == "Kick")
  #expect(MicRole.group("Overhead snare") == nil)
  let locked = try Soundcheck(a, b, protected: true)
  #expect(locked.report.choices.isEmpty)
  #expect(throws: Failure.self) { try locked.clips(1, stereo: false) }
  for mode in [SoundcheckMode.ensemble, .bleed] {
    let result = try PhaseAnalyzer.study(a, b, mode: mode)
    #expect(result.choices.isEmpty)
    #expect(result.protected)
  }
  let unrelated = try PhaseAnalyzer.study(a, testHits(seed: 99))
  #expect(unrelated.choices.isEmpty)
}

@Test func stablePolarityAlternativeAndAmbiguousWaveforms() throws {
  let sr = 16000
  var samples = [Float](repeating: 0, count: sr * 2)
  for hit in 1...8 {
    for j in 0..<1400 {
      samples[hit * 3300 + j] = Float(
        sin(2 * Double.pi * Double(j) / 88) * exp(-Double(j) / 650) * 0.3)
    }
  }
  let a = try Signal(samples, rate: sr)
  let b = try shifted(a, delay: 0, gain: -0.9)
  let result = try PhaseAnalyzer.study(a, b)
  #expect(result.confidence == "Audition")
  #expect(result.choices.contains { $0.advanceSamples == 0 && $0.invert })
}

@Test func previewsPreserveBedAndOriginalsAndMatchLoudness() throws {
  let a = try testHits()
  let b = try shifted(a, delay: 10, gain: -0.8)
  let study = try Soundcheck(a, b, bed: (testHits(seed: 11), testHits(seed: 14)))
  let before = try study.clips(1, stereo: true)
  var maxError: Float = 0
  for i in 0..<before[0].frames {
    func side(_ c: Clip) -> Float { c.samples[i * 2] - c.samples[i * 2 + 1] }
    maxError = max(maxError, abs(side(before[0]) - side(before[1])))
  }
  #expect(maxError < 0.000001)
  let dir = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: dir) }
  let rendered = try study.export(1, in: dir)
  #expect(rendered.gains.flatMap { $0 }.allSatisfy { $0 <= 1 })
  let files = try FileManager.default.contentsOfDirectory(
    at: rendered.folder, includingPropertiesForKeys: nil)
  #expect(files.filter { $0.pathExtension == "wav" }.count == 4)
  let ab = try ["A · Original", "B · Adjusted"].map { label -> Clip in
    let src = try AudioLane(url: rendered.folder.appendingPathComponent(label + " · Mono.wav"))
      .read()
    return try Clip(rate: src.rate, channels: 1, start: 0, drops: 0, samples: src.samples)
  }
  let x = try #require(try Analysis.loudness(ab[0]))
  let y = try #require(try Analysis.loudness(ab[1]))
  #expect(abs(x - y) < 0.1)
  #expect(a.samples == study.reference.samples)
  #expect(b.samples == study.comparison.samples)
}

@Test func calibrationIsSeparatedFromMicDistance() throws {
  let a = try testHits()
  let b = try shifted(a, delay: 172)
  let study = try PhaseAnalyzer.study(a, b, baseline: 160)
  #expect(study.baselineSamples == 160)
  #expect(study.strongestLag - study.baselineSamples == 12)
  #expect(study.choices.first?.advanceSamples == 172)
}

@Test func micPairsProtectOverheadsAndMismatchedTakeNumbers() {
  func files(_ names: [String]) -> [AudioLane] {
    names.map { AudioLane(url: URL(fileURLWithPath: "/tmp/" + $0 + ".wav")) }
  }
  let choices = MicPair.suggest(
    files([
      "Snare Bottom#01", "Snare Top#01", "OHL", "OHR", "Kick In", "Kick Out", "Room L", "Room R",
    ]))
  #expect(choices.count == 2)
  #expect(choices.first?.reference.title == "Kick In")
  #expect(choices.last?.reference.title == "Snare Top#01")
  #expect(MicPair.suggest(files(["Kick in#01", "Kick out#02"])).isEmpty)
  #expect(MicPair.suggest(files(["Kick in", "Kick out", "Kick room close", "kick sub"])).isEmpty)
}
