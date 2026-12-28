import Foundation
import Testing

@testable import Audioflow

func shifted(_ input: Signal, delay: Int, gain: Float = 1) throws -> Signal {
  let result = input.samples.indices.map { i -> Float in
    input.samples.indices.contains(i - delay) ? input.samples[i - delay] * gain : 0
  }
  return try Signal(result, rate: input.rate)
}

@Test func probeFindsSignedDelayAndPolarity() throws {
  for rate in [44100, 48000, 96000] {
    let a = try CalibrationProbe.generate(rate: rate)
    #expect(a.duration == 8)
    for d in [-103, 0, 661] {
      let b = try shifted(a, delay: d, gain: -0.7)
      let result = try Calibration.measure(a, b, probe: true)
      #expect(result.stable)
      #expect(result.acceptedWindows == 7)
      #expect(abs(try #require(result.lagSamples) - Double(d)) < 0.001)
      #expect(result.inverted == true)
      #expect((result.spreadSamples ?? 2) < 0.01)
    }
  }
}

@Test func probeRefusesChangingDelayMissingHitsAndWrongRate() throws {
  let a = try CalibrationProbe.generate(rate: 16000)
  var b = try shifted(a, delay: 31).samples
  let c = try shifted(a, delay: 33)
  b[64000...] = c.samples[64000...]
  let jump = try Calibration.measure(a, Signal(b, rate: 16000), probe: true)
  #expect(!jump.stable)
  #expect((jump.spreadSamples ?? 0) > 1.99)
  b = a.samples
  for i in 31990..<34200 { b[i] = 0 }
  let missing = try Calibration.measure(a, Signal(b, rate: 16000), probe: true)
  #expect(!missing.stable && missing.acceptedWindows == 6)
  #expect(throws: Failure.self) { try Calibration.measure(a, Signal(b, rate: 44100)) }
}

@Test func repeatingTonesAndSilenceCannotCalibrate() throws {
  for amplitude in [0.0, 0.1] {
    let a = try Signal(
      (0..<32000).map { Float(amplitude * sin(Double($0) * 2 * .pi / 32)) }, rate: 16000)
    let result = try Calibration.measure(a, a)
    #expect(!result.stable && result.acceptedWindows == 0 && result.lagSamples == nil)
  }
}

@Test func calibrationProfileMustBeStableAndNeverOverwrites() throws {
  let dir = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: dir) }
  let a = try CalibrationProbe.generate(rate: 16000)
  let b = try shifted(a, delay: 19, gain: -0.5)
  let result = try Calibration.measure(a, b, probe: true)
  let profile = CalibrationProfile(
    path: "Send / return", result: result, referenceChannel: 1, returnChannel: 1)
  let url = try profile.export(in: dir)
  #expect(throws: (any Error).self) { try profile.export(in: dir) }
  let saved = try CalibrationProfile.load(url)
  let x = dir.appendingPathComponent("dry.wav")
  let y = dir.appendingPathComponent("wet.wav")
  try a.write(x)
  try b.write(y)
  let aligned = try saved.corrected(x, y, in: dir, flip: true)
  let signals = try aligned.files.map {
    try AudioLane(url: aligned.folder.appendingPathComponent($0)).read()
  }
  let residual = try Calibration.measure(signals[0], signals[1], probe: true)
  #expect(abs(try #require(residual.lagSamples)) < 0.01)
  #expect(residual.inverted == false)
  #expect(try AudioLane(url: y).read().samples == b.samples)
}

@Test func noNaNAndNoBoundaryMeasurements() throws {
  #expect(throws: Failure.self) { try Signal([Float.nan], rate: 44100) }
  let a = try CalibrationProbe.generate(rate: 16000)
  let b = try shifted(a, delay: 160)
  let boundary = try Calibration.measure(a, b, probe: true, rangeMS: 10)
  #expect(!boundary.stable)
}

@Test func staleProfileDoesNotSilentlyMoveANewTake() throws {
  let dir = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: dir) }
  let a = try CalibrationProbe.generate(rate: 16000)
  let result = try Calibration.measure(a, shifted(a, delay: 221), probe: true)
  let saved = CalibrationProfile(path: "A", result: result, referenceChannel: 1, returnChannel: 1)
  let x = dir.appendingPathComponent("reference.wav")
  let y = dir.appendingPathComponent("later.wav")
  try a.write(x)
  try shifted(a, delay: 237).write(y)
  #expect(throws: Failure.self) { try saved.corrected(x, y, in: dir) }
  #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
}
