import AVFoundation
import CoreAudio
import Foundation
import Ring
import Testing

@testable import Audioflow

func temporaryFolder() throws -> URL {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
  return url
}

private let origin: UInt64 = 1_000_000_000

private func block(_ frame: Int, rate: Double = 48000.0, shift: Int = 0, size: Int = 480) -> AFStamp
{
  AFStamp(
    frame: UInt64(frame),
    host: origin + AVAudioTime.hostTime(forSeconds: 0.01 + Double(frame) / rate),
    sample: Double(frame + shift), frames: UInt32(size),
    flags: AudioTimeStampFlags.sampleTimeValid.union(.hostTimeValid).rawValue)
}

@Test func fitRecoversStartRateAndTrimmedPosition() throws {
  var clock = ClockFit()
  let actual = 48000.0 * 1.000038
  for i in 0..<12000 { clock.add(block(i * 480, rate: actual), start: origin, rate: 48000) }
  let result = clock.report(rate: 48000, first: 1_234_567)
  #expect(result.warning == nil)
  #expect(abs(try #require(result.driftPPM) - 38) < 0.001)
  #expect(abs(try #require(result.offset) - (0.01 + 1_234_567.0 / actual)) < 0.000001)
  #expect(result.maxHostStepErrorFrames < 0.03)
}

@Test func timeFaultsAreDistinctAndBlockSync() {
  var clock = ClockFit()
  let points = [block(0), block(480, shift: 32), block(960), block(1600), AFStamp()]
  for point in points { clock.add(point, start: origin, rate: 48000) }
  let result = clock.report(rate: 48000)
  #expect(result.sampleGaps == 2)
  #expect(result.sampleOverlaps == 1)
  #expect(result.missing == 1)
  #expect(result.hostJumps == 1)
  #expect(result.placement == nil)
  #expect(result.warning != nil)
  #expect(clock.report(rate: 48000, dropped: 12).warning?.contains("12") == true)
}

@Test func timingRingDoesNotRaceAheadOfAudioOrBlockOnMetadata() throws {
  let ring = try #require(af_create(1, 24))
  defer { af_destroy(ring) }
  var data: [Float] = [0.5, -0.5]
  func feed(_ frame: Int) {
    data.withUnsafeMutableBytes { bytes in
      var list = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
          mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
      var stamp = AudioTimeStamp()
      stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
      stamp.mHostTime = UInt64(frame + 10)
      stamp.mSampleTime = Double(frame)
      _ = af_input(0, nil, &list, &stamp, nil, nil, UnsafeMutableRawPointer(ring))
    }
  }
  var pcm = [Float](repeating: 0, count: 2)
  var stamps = [AFStamp(), AFStamp()]
  feed(0)
  feed(2)
  #expect(af_read_stamps(ring, &stamps, 2) == 0)
  #expect(af_read(ring, &pcm, 1) == 1)
  #expect(af_read_stamps(ring, &stamps, 2) == 1)
  #expect(stamps[0].frame == 0 && stamps[0].host == 10)
  #expect(af_read(ring, &pcm, 2) == 2)
  #expect(af_read_stamps(ring, &stamps, 2) == 1)
  #expect(stamps[0].frame == 2 && stamps[0].frames == 2)
  _ = af_read(ring, &pcm, 1)
  for i in 2..<100 {
    feed(i * 2)
    #expect(af_read(ring, &pcm, 2) == 2)
    #expect(pcm == data)
  }
  #expect(af_lost_stamps(ring) > 0)
  #expect(af_drops(ring) == 0)
}

@Test func clockLogPreservesPartialFirstBlockOfRollingTake() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  let archive = ClockArchive(
    start: origin, first: 501, batches: [[block(0), block(480)], [block(960)]], clock: TrackClock())
  let result = archive.save(folder.appendingPathComponent("mic.wav"), rate: 48000)
  #expect(result.blocks == 2 && result.warning == nil)
  #expect(abs(try #require(result.offset) - (0.01 + 501.0 / 48000.0)) < 0.000001)
  let data = try Data(contentsOf: folder.appendingPathComponent(try #require(result.clockFile)))
  #expect(data.count == 96)
  #expect(data.prefix(8) == Data("AFCLK001".utf8))
  #expect(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt64.self) } == 501)
  #expect(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32, as: UInt64.self) } == 480)
  #expect(archive.save(folder.appendingPathComponent("mic.wav"), rate: 48000).archiveError)
}

@Test func discreteWAVChannelsKeepTheirIdentity() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  for n in 1...8 {
    let url = folder.appendingPathComponent("\(n).wav")
    let w = try Writer(url: url, rate: 48000, channels: n)
    let values = (1...n).map { Float($0) / 16 }
    try w.write(Array(repeating: values, count: 144).flatMap { $0 }[...])
    w.close()
    let report = try Report.analyze(url)
    #expect(report.peaks == values)
  }
}

@Test func sharedSamplesOverrideHostJitterButNotDifferentEpochs() throws {
  var a = ClockFit()
  var b = ClockFit()
  for n in 0..<30 {
    a.add(block(n * 480), start: origin, rate: 48000)
    var next = block(n * 480 + 1413)
    next.frame = UInt64(n * 480)
    b.add(next, start: origin, rate: 48000)
  }
  let one = a.report(rate: 48000)
  var two = b.report(rate: 48000)
  two.firstHostOffset = try #require(two.firstHostOffset) + 1.5 / 48000
  let offsets = try #require(TrackClock.sharedOffsets([one, two]))
  #expect(abs((offsets[1] - offsets[0]) * 48000 - 1413) < 1e-6)
  two.firstSample = 0
  #expect(TrackClock.sharedOffsets([one, two]) == nil)
}

@Test func syncCopiesPreserveIntegerTimingAndCorrectRate() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  let urls = ["A", "B", "C"].map { folder.appendingPathComponent($0 + ".wav") }
  for (i, rate) in [48000, 48000, 44100].enumerated() {
    let w = try Writer(url: urls[i], rate: Double(rate), channels: 1)
    let samples = (0..<rate).map { n -> Float in
      let t = Double(n - (i == 1 ? 101 : 0)) / Double(rate)
      return Float(sin(t * (2 * Double.pi * 401.0))) * (i == 1 ? -0.2 : 0.2)
    }
    try w.write(samples[...])
    w.close()
  }
  let result = try SyncExport.render(
    [PlacedAudio(urls[0]), PlacedAudio(urls[1], advance: 101, invert: true), PlacedAudio(urls[2])],
    in: folder, basis: "test")
  #expect(result.frames == 48000 - 101)
  let outputs = try result.files.map { name -> [Float] in
    let f = try AVAudioFile(forReading: result.folder.appendingPathComponent(name))
    #expect(f.length == result.frames)
    let b = try #require(AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 8192))
    var read = [Float]()
    while f.framePosition < f.length {
      try f.read(into: b)
      try #require(b.frameLength > 0)
      read += UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))
    }
    return read
  }
  try #require(outputs.count == 3)
  let lengths = outputs.map(\.count)
  try #require(lengths.allSatisfy { $0 == result.frames }, "Lengths \(lengths)")
  #expect(outputs[0] == outputs[1])
  let interior = 128..<(result.frames - 128)
  let peak = zip(outputs[0][interior], outputs[2][interior]).map { abs($0 - $1) }.max() ?? 1
  #expect(peak < 0.00002)
}

@Test func nonlinearDriftRejectsConstantCorrection() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  let url = folder.appendingPathComponent("clock.wav")
  let valid = (0..<120).map { block($0 * 480) }
  let saved = ClockArchive(start: origin, first: 0, batches: [valid], clock: TrackClock()).save(
    url, rate: 48000)
  try saved.checkFit(for: url, frames: 120 * 480)
  var bad = valid
  for i in 0..<120 {
    bad[i].host += AVAudioTime.hostTime(forSeconds: Double(min(i, 120 - i)) * 0.1 / 48000)
  }
  let broken = folder.appendingPathComponent("bad.wav")
  let warped = ClockArchive(start: origin, first: 0, batches: [bad], clock: TrackClock()).save(
    broken, rate: 48000)
  #expect(warped.hostJumps == 0)
  #expect(throws: Failure.self) { try warped.checkFit(for: broken, frames: 120 * 480) }
}
