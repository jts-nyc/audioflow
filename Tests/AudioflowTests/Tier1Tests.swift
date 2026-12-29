import AVFoundation
import CoreAudio
import Foundation
import Ring
import Testing

@testable import Audioflow

private func fourierShift(_ samples: [Float], delay: Double) -> [Float] {
  // Independent windowed-sinc fractional delay (different window from
  // SampleProjection) skipping silent spans outside marker bursts.
  let n = samples.count
  var out = [Float](repeating: 0, count: n)
  let r = 32
  var active = [Bool](repeating: false, count: n)
  for i in 0..<n where samples[i] != 0 {
    let lo = max(0, i + Int(floor(delay)) - r - 1)
    let hi = min(n - 1, i + Int(ceil(delay)) + r + 1)
    if lo <= hi {
      for j in lo...hi { active[j] = true }
    }
  }
  for i in 0..<n where active[i] {
    var acc = 0.0
    var norm = 0.0
    let srcPos = Double(i) - delay
    let c = Int(floor(srcPos))
    for k in (c - r + 1)...(c + r) {
      let t = srcPos - Double(k)
      let x = Double.pi * t / Double(r)
      if abs(t) >= Double(r) { continue }
      let w = 0.35875 + 0.48829 * cos(x) + 0.14128 * cos(2 * x) + 0.01168 * cos(3 * x)
      let s = abs(t) < 1e-12 ? 1.0 : sin(Double.pi * t) / (Double.pi * t)
      let coeff = w * s
      norm += coeff
      if k >= 0 && k < n {
        acc += Double(samples[k]) * coeff
      }
    }
    out[i] = norm > 0 ? Float(acc / norm) : 0
  }
  return out
}

@Test func ringHandlesFourteenFrameBurstsAndMalformedSizes() throws {
  let ring = try #require(af_create_sized(2, 48000, 48000 / 12 + 128))
  defer { af_destroy(ring) }
  var block = [Float](repeating: 0.25, count: 14 * 2)
  for i in 0..<3500 {
    block.withUnsafeMutableBytes { bytes in
      var list = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
          mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
      var stamp = AudioTimeStamp()
      stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
      stamp.mHostTime = UInt64(1000 + i * 14)
      stamp.mSampleTime = Double(i * 14)
      _ = af_input(0, nil, &list, &stamp, nil, nil, UnsafeMutableRawPointer(ring))
    }
    if i % 40 == 39 {
      var dst = [Float](repeating: 0, count: 40 * 14 * 2)
      let read = af_read(ring, &dst, 40 * 14)
      #expect(read == 40 * 14)
      var stamps = [AFStamp](repeating: AFStamp(), count: 64)
      let sc = af_read_stamps(ring, &stamps, 64)
      #expect(sc == 40)
    }
  }
  #expect(af_drops(ring) == 0)
  #expect(af_lost_stamps(ring) == 0)
  // Malformed byte size (not divisible by channel stride) must not advance head.
  block.withUnsafeMutableBytes { bytes in
    var list = AudioBufferList(
      mNumberBuffers: 1,
      mBuffers: AudioBuffer(
        mNumberChannels: 2, mDataByteSize: 7, mData: bytes.baseAddress))
    _ = af_input(0, nil, &list, nil, nil, nil, UnsafeMutableRawPointer(ring))
  }
  #expect(af_drops(ring) == 0)
}

@Test func slabHistoryPreservesLeasedSnapshotsAcrossEviction() {
  var history = History(capacity: 256, slabSize: 64)
  for n in 0..<8 {
    let chunk = (0..<32).map { Float(n * 32 + $0) }
    history.append(chunk[...])
  }
  let snap1 = history.snapshotBlocks()
  let snap1Flat = snap1.flatMap { $0 }
  #expect(snap1Flat.count == 256)
  #expect(snap1Flat.first == 0 && snap1Flat.last == 255)
  // Overwrite history multiple times to trigger slab recycling.
  for n in 8..<40 {
    let chunk = (0..<32).map { Float(n * 32 + $0) }
    history.append(chunk[...])
  }
  // Leased snapshot must remain completely unchanged.
  #expect(snap1.flatMap { $0 } == snap1Flat)
  let latest = history.snapshotBlocks().flatMap { $0 }
  #expect(latest.count == 256)
  #expect(latest.first == Float(40 * 32 - 256))
  #expect(latest.last == Float(40 * 32 - 1))
}

@Test func fractionalDelayCalibrationAndPhaseUnderNineMicroseconds() throws {
  let rate = 48000
  let probe = try CalibrationProbe.generate(rate: rate)
  for targetDelay in [12.37, -7.63] {
    let delayed = try Signal(fourierShift(probe.samples, delay: targetDelay), rate: rate)
    let cal = try Calibration.measure(probe, delayed, probe: true)
    #expect(cal.stable)
    #expect(cal.subNineMicrosecond == true)
    let measured = try #require(cal.lagSamples)
    // Error strictly under 0.01 samples (< 0.21 us at 48 kHz, >40x better than 9 us ITD).
    #expect(abs(measured - targetDelay) < 0.01)
    #expect((cal.spreadSamples ?? 1) < 0.02)
  }

  // Drum transient fractional phase estimation + fractional audition rendering.
  let sr = 48000
  var hits = [Float](repeating: 0, count: sr * 2)
  var state: UInt32 = 901
  for h in 1...6 {
    let at = h * sr / 4
    for i in 0..<(sr / 20) {
      state = 1_664_525 &* state &+ 1_013_904_223
      hits[at + i] = Float(
        Double(Int32(bitPattern: state)) / 6e9 * exp(-Double(i) / (Double(sr) * 0.008)))
    }
  }
  let a = try Signal(hits, rate: sr)
  let b = try Signal(fourierShift(hits, delay: 8.42).map { $0 * 0.8 }, rate: sr)
  let study = try Soundcheck(a, b, mode: .drums)
  let choice = try #require(study.report.choices.first)
  let exact = try #require(choice.advanceSamplesExact)
  #expect(abs(exact - 8.42) < 0.05)
  let rendered = try study.clips(1, stereo: false)
  #expect(rendered.count == 2)
  // Adjusted mono sum must be louder (more in-phase) than unadjusted original mono sum.
  let rmsA = try Analysis(rendered[0]).rms
  let rmsB = try Analysis(rendered[1]).rms
  #expect(rmsB > rmsA)
}

@Test func allPassFilterPreservesUnityMagnitudeAndRotatesPhase() throws {
  let rate = 48000
  let f0 = 1000.0
  let ap = try AllPassFilter(frequencyHz: f0, sampleRate: rate)
  let n = rate
  let input = (0..<n).map { Float(0.25 * sin(2 * Double.pi * f0 * Double($0) / Double(rate))) }
  let out1 = ap.apply(input, stages: 1)
  let out2 = ap.apply(input, stages: 2)
  // Check steady-state tail after preroll.
  let tail = (rate / 4)..<(rate - 100)
  func rms(_ xs: ArraySlice<Float>) -> Double {
    sqrt(xs.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(xs.count))
  }
  let rIn = rms(input[tail])
  let r1 = rms(out1[tail])
  let r2 = rms(out2[tail])
  #expect(abs(20 * log10(r1 / rIn)) < 0.01)
  #expect(abs(20 * log10(r2 / rIn)) < 0.01)
  // 1 stage at f0 -> -90 deg (orthogonal, dot ~ 0); 2 stages -> -180 deg (inverted, corr ~ -1).
  let dot1 = zip(input[tail], out1[tail]).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
    / (Double(tail.count) * rIn * r1)
  let dot2 = zip(input[tail], out2[tail]).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
    / (Double(tail.count) * rIn * r2)
  #expect(abs(dot1) < 0.01)
  #expect(dot2 < -0.999)
}

@Test func clockMapCorrectsSmoothNonlinearDriftAndRejectsAbruptKinks() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  let sr = 48000.0
  let totalBlocks = 1000  // 10.0 seconds at 480 frames/block
  let blockSize = 480
  let totalFrames = totalBlocks * blockSize
  let origin: UInt64 = 5_000_000_000

  // Track 0: clean nominal 48 kHz reference clock.
  // Track 1: smooth thermal drift (starts at -20 ppm, smoothly ramps to +20 ppm
  // at 4 ppm/s -> quadratic phase excursion > 2.4 samples, which constant checkFit rejects).
  let freq = 317.0
  func track1HostTime(_ frame: Double) -> Double {
    let t = frame / sr
    // dt/df = (1/sr) * (1 + (-20 + 4*t)*1e-6) -> integral = t + (-20e-6 * t + 2e-6 * t^2)
    return 0.01 + t + (-20e-6 * t + 2e-6 * t * t)
  }
  func track0HostTime(_ frame: Double) -> Double {
    return 0.01 + frame / sr
  }

  let url0 = folder.appendingPathComponent("ref.wav")
  let url1 = folder.appendingPathComponent("drift.wav")
  let w0 = try Writer(url: url0, rate: sr, channels: 1)
  let w1 = try Writer(url: url1, rate: sr, channels: 1)
  var s0 = [Float](repeating: 0, count: totalFrames)
  var s1 = [Float](repeating: 0, count: totalFrames)
  for f in 0..<totalFrames {
    s0[f] = Float(0.25 * sin(2 * Double.pi * freq * track0HostTime(Double(f))))
    s1[f] = Float(0.25 * sin(2 * Double.pi * freq * track1HostTime(Double(f))))
  }
  try w0.write(s0[...])
  w0.close()
  try w1.write(s1[...])
  w1.close()

  let flags = AudioTimeStampFlags.sampleTimeValid.union(.hostTimeValid).rawValue
  let stamps0 = (0..<totalBlocks).map { b in
    let f = b * blockSize
    return AFStamp(
      frame: UInt64(f),
      host: origin + AVAudioTime.hostTime(forSeconds: track0HostTime(Double(f))),
      sample: Double(f), frames: UInt32(blockSize), flags: flags)
  }
  let stamps1 = (0..<totalBlocks).map { b in
    let f = b * blockSize
    return AFStamp(
      frame: UInt64(f),
      host: origin + AVAudioTime.hostTime(forSeconds: track1HostTime(Double(f))),
      sample: Double(f), frames: UInt32(blockSize), flags: flags)
  }
  let clk0 = ClockArchive(start: origin, first: 0, batches: [stamps0], clock: TrackClock()).save(
    url0, rate: sr)
  let clk1 = ClockArchive(start: origin, first: 0, batches: [stamps1], clock: TrackClock()).save(
    url1, rate: sr)

  // Constant-rate checkFit MUST reject Track 1 (>2.4 samples nonlinear excursion).
  #expect(throws: Failure.self) { try clk1.checkFit(for: url1, frames: Int64(totalFrames)) }

  // Smooth ClockMap MUST succeed with sub-0.05-sample residual.
  let map1 = try ClockMap.load(for: url1, clock: clk1, frames: Int64(totalFrames))
  #expect(map1.maxResidualFrames < 0.05)

  // Full SyncExport.session must align Track 1 to Track 0 across the entire 10s signal.
  let id = UUID()
  var job = Job(
    id: id, routing: false, targets: [Target(pid: 1, birth: 1, bundle: nil)],
    input: InputSpec(uid: "ext", name: "USB", channels: [1]), seconds: 10, bufferSeconds: 0)
  job.destination = folder
  try Data(id.uuidString.utf8).write(to: folder.appendingPathComponent(".audioflow-id"))
  job.phase = .finished
  job.sharedAppClock = false
  job.tracks = [
    Track(
      file: url0.lastPathComponent, offset: clk0.offset ?? 0,
      report: try Report.analyze(url0), timing: clk0),
    Track(
      file: url1.lastPathComponent, offset: clk1.offset ?? 0,
      report: try Report.analyze(url1), timing: clk1),
  ]
  let aligned = try SyncExport.session(job)
  #expect(aligned.clockModel == "piecewise-hermite")
  #expect((aligned.clockMapKnots?.count ?? 0) == 2)
  #expect((aligned.clockMapKnots?[1].count ?? 0) >= 2)
  let a0 = try AudioLane(url: aligned.folder.appendingPathComponent(aligned.files[0])).read(
    seconds: 9.5)
  let a1 = try AudioLane(url: aligned.folder.appendingPathComponent(aligned.files[1])).read(
    seconds: 9.5)
  let interior = 256..<(min(a0.samples.count, a1.samples.count) - 256)
  let maxDiff = zip(a0.samples[interior], a1.samples[interior]).map { abs($0 - $1) }.max() ?? 1
  // For a 317 Hz 0.25-amplitude sine, maxDiff < 0.0005 corresponds to < 0.048 samples (< 1 us)!
  #expect(maxDiff < 0.0005)

  // Shared nonlinear clock must STILL validate every subsequent app track's own
  // sidecar log AND bound overlap to a shorter companion track.
  let shortFrames = totalFrames - blockSize * 10
  let shortURL = folder.appendingPathComponent("app2-short.wav")
  let wShort = try Writer(url: shortURL, rate: sr, channels: 1)
  var shortSamples = [Float](repeating: 0, count: shortFrames)
  for f in 0..<shortFrames {
    shortSamples[f] = Float(sin(2.0 * .pi * 317.0 * track1HostTime(Double(f))) * 0.25)
  }
  try wShort.write(shortSamples[...])
  wShort.close()
  let shortStamps = Array(stamps1.prefix(shortFrames / blockSize))
  var shortClk = ClockArchive(start: origin, first: 0, batches: [shortStamps], clock: TrackClock())
    .save(shortURL, rate: sr)
  shortClk.onSharedTimeline = true
  var sharedClk1 = clk1
  sharedClk1.onSharedTimeline = true
  var sharedJob = Job(
    id: id, routing: false,
    targets: [Target(pid: 1, birth: 1, bundle: nil), Target(pid: 2, birth: 2, bundle: nil)],
    input: InputSpec(uid: "ext", name: "USB", channels: [1]), seconds: 10, bufferSeconds: 0)
  sharedJob.destination = folder
  sharedJob.phase = .finished
  sharedJob.sharedAppClock = true
  sharedJob.tracks = [
    Track(
      file: url1.lastPathComponent, offset: 0,
      report: try Report.analyze(url1), timing: sharedClk1),
    Track(
      file: shortURL.lastPathComponent, offset: 0,
      report: try Report.analyze(shortURL), timing: shortClk),
    Track(
      file: url0.lastPathComponent, offset: clk0.offset ?? 0,
      report: try Report.analyze(url0), timing: clk0),
  ]
  let sharedAligned = try SyncExport.session(sharedJob)
  // Overlap must be bounded by the shorter companion track (shortFrames), NOT track 1's full length!
  #expect(sharedAligned.frames <= shortFrames + 2)

  // Deleting track 2's sidecar must fail validation even though track 1 built sharedMap.
  try FileManager.default.removeItem(
    at: folder.appendingPathComponent(ClockArchive.name(shortURL)))
  #expect(throws: Failure.self) { _ = try SyncExport.session(sharedJob) }

  // Abrupt triangle-kink drift MUST still be rejected by ClockMap.
  var kinked = stamps0
  for i in 0..<totalBlocks {
    let shift = Double(min(i, totalBlocks - i)) * 0.12 / sr
    kinked[i].host += AVAudioTime.hostTime(forSeconds: shift)
  }
  let kinkURL = folder.appendingPathComponent("kink.wav")
  try FileManager.default.copyItem(at: url0, to: kinkURL)
  let kinkClk = ClockArchive(start: origin, first: 0, batches: [kinked], clock: TrackClock()).save(
    kinkURL, rate: sr)
  #expect(throws: Failure.self) {
    try ClockMap.load(for: kinkURL, clock: kinkClk, frames: Int64(totalFrames))
  }
}

@Test func multichannelHistoryPreservesExactFramesAcrossSlabsEvictionPreviewAndWAV() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  let sr = 8000.0

  // Test EVERY supported channel count 1..8 (including 3, 5, 6, 7 which do not divide 8192!).
  for ch in 1...8 {
    let keepFrames = 2400
    var history = History(capacity: keepFrames * ch, channels: ch, slabSize: 1000)
    let totalFrames = 4200
    var chunk = [Float]()
    var f = 0
    while f < totalFrames {
      let n = min(137, totalFrames - f) // Deliberately prime chunk size
      chunk.removeAll(keepingCapacity: true)
      for i in 0..<n {
        let frameIdx = f + i
        for c in 0..<ch {
          // Unique per-frame, per-channel deterministic tag in (-0.9, 0.9)
          let tag = Float(((frameIdx % 4096) + 1) * 10 + (c + 1)) / 50000.0
          chunk.append(tag)
        }
      }
      history.append(chunk[...])
      f += n
    }

    let blocks = history.snapshotBlocks()
    #expect(blocks.allSatisfy { $0.count % ch == 0 })
    let retainedFrames = blocks.reduce(0) { $0 + $1.count } / ch
    #expect(retainedFrames == keepFrames)
    let firstFrame = totalFrames - retainedFrames

    // Verify Snapshot.write() WAV round-trip preserves EVERY channel & frame exactly!
    let snap = Snapshot(
      file: "ch\(ch).wav", rate: sr, channels: ch, blocks: blocks, offset: 0, dropped: 0)
    let track = try snap.write(to: folder)
    #expect(track.report.peaks.count == ch)
    let url = folder.appendingPathComponent(track.file)
    let audioFile = try AVAudioFile(forReading: url)
    #expect(Int(audioFile.length) == retainedFrames)
    let pcm = try #require(
      AVAudioPCMBuffer(
        pcmFormat: audioFile.processingFormat, frameCapacity: AVAudioFrameCount(retainedFrames)))
    try audioFile.read(into: pcm)
    let ptrs = try #require(pcm.floatChannelData)
    for frame in 0..<retainedFrames {
      let origFrame = firstFrame + frame
      for c in 0..<ch {
        let expected = Float(((origFrame % 4096) + 1) * 10 + (c + 1)) / 50000.0
        #expect(abs(ptrs[c][frame] - expected) < 1e-6)
      }
    }

    // Verify Recall/Clip preview extraction across slab boundaries matches exact channels!
    let pickChannel: Int? = ch > 2 ? ch : nil
    let clip = try snap.excerpt(start: 0.05, seconds: 0.15, channel: pickChannel)
    let clipFirst = Int((0.05 * sr).rounded())
    let clipCh = pickChannel != nil ? 1 : ch
    let pickedIndices = pickChannel.map { [$0 - 1] } ?? Array(0..<ch)
    for frame in 0..<(clip.samples.count / clipCh) {
      let origFrame = firstFrame + clipFirst + frame
      for (ci, c) in pickedIndices.enumerated() {
        let expected = Float(((origFrame % 4096) + 1) * 10 + (c + 1)) / 50000.0
        #expect(abs(clip.samples[frame * clipCh + ci] - expected) < 1e-6)
      }
    }
  }
}

@Test func ringSupportsInterfacesWithOver64InputChannels() throws {
  let ring = try #require(af_create_sized(8, 2048, 256))
  defer { af_destroy(ring) }
  let selected: [UInt32] = [0, 15, 31, 63, 64, 95, 111, 127]
  selected.withUnsafeBufferPointer { ptr in
    af_select(ring, 128, ptr.baseAddress)
  }
  let frames = 16
  var src = [Float](repeating: 0, count: frames * 128)
  for f in 0..<frames {
    for c in 0..<128 {
      src[f * 128 + c] = Float(f * 1000 + c)
    }
  }
  src.withUnsafeMutableBytes { raw in
    let buf = AudioBuffer(
      mNumberChannels: 128, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buf)
    _ = af_input(0, nil, &list, nil, nil, nil, UnsafeMutableRawPointer(ring))
  }
  var out = [Float](repeating: -1, count: frames * 8)
  let got = af_read(ring, &out, UInt32(frames))
  #expect(got == UInt32(frames))
  for f in 0..<frames {
    for (k, chIdx) in selected.enumerated() {
      #expect(out[f * 8 + k] == Float(f * 1000 + Int(chIdx)))
    }
  }
}

@Test func phaseOffersReachableAllPassAuditionChoiceAndRendersIt() throws {
  let sr = 48000
  let total = sr * 3
  var ref = [Float](repeating: 0, count: total)
  // Broadband percussive bursts centered around 180 Hz so 1-stage all-pass rotation
  // produces a clear, repeatable zero-delay correlation gain.
  var rng: UInt64 = 98765
  for hit in 0..<4 {
    let center = Int(Double(sr) * (0.4 + Double(hit) * 0.6))
    for i in 0..<4096 where center + i < total {
      let t = Double(i) / Double(sr)
      let env = exp(-t * 35.0)
      rng = rng &* 6364136223846793005 &+ 1
      let noise = (Double(rng >> 33) / Double(1 << 31) - 1.0) * 0.15
      let body = sin(2.0 * .pi * 180.0 * t) * 0.65
      ref[center + i] += Float((body + noise) * env)
    }
  }
  let ap = try AllPassFilter(frequencyHz: 180.0, sampleRate: sr)
  let target = ap.apply(ref, stages: 1)

  let check = try Soundcheck(
    Signal(ref, rate: sr), Signal(target, rate: sr), mode: .drums)
  let apChoiceIdx = check.report.choices.firstIndex { $0.allPassFrequencyHz != nil }
  #expect(apChoiceIdx != nil)
  if let idx = apChoiceIdx {
    let previews = try check.clips(idx + 1, stereo: false)
    #expect(previews.count == 2)
    #expect(previews[1].samples.count == previews[0].samples.count)
  }
}

@Test func rf64WriterProducesValidRIFFBelow4GBAndReadableAudio() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  let url = folder.appendingPathComponent("rf64.wav")
  let writer = try Writer(url: url, rate: 48000, channels: 2, rf64: true)
  #expect(writer.usesRF64)
  let samples: [Float] = (0..<960).map { Float(sin(Double($0) * 0.05) * 0.4) }
  try writer.write(samples[...])
  writer.close()
  let header = try Data(contentsOf: url).prefix(4)
  // Under 4 GB, Apple's RF64 container remains standard RIFF with JUNK reserved for ds64.
  #expect(String(decoding: header, as: UTF8.self) == "RIFF")
  let report = try Report.analyze(url)
  #expect(report.sampleRate == 48000)
  #expect(report.peaks.count == 2)
  #expect(abs(report.seconds - 480.0 / 48000.0) < 1e-6)
}

@Test func clockMapStaysNumericallyAccurateOverTwoHourThermalRampAndNonZeroAnchor() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }

  // 1. Reproduce Astra's exact 2-hour, 48 kHz, 20 ppm thermal ramp with
  // 256-frame blocks and 24 MHz Mach timestamps (345,600,000 frames, 1,350,000 blocks).
  // Previously failed with 6.855 ppm/s spurious slew due to fixed-origin cancellation.
  let sr = 48000.0
  let durationSec = 7200.0
  let blockFrames = 256
  let totalBlocks = Int(durationSec * sr) / blockFrames // 1,350,000
  let totalFrames = Int64(totalBlocks * blockFrames)
  let dummyAudio = folder.appendingPathComponent("twohour.wav")
  try Data().write(to: dummyAudio)
  let sidecar = folder.appendingPathComponent(ClockArchive.name(dummyAudio))

  // Write AFCLK001 directly with 24 MHz Mach clock (numer=125, denom=3 -> 41.6667 ns/tick).
  let numer: UInt64 = 125
  let denom: UInt64 = 3
  let ticksPerSecond = Double(denom) * 1e9 / Double(numer) // 24,000,000 Hz
  let startTick: UInt64 = 1_000_000_000
  let flags = AudioTimeStampFlags.sampleTimeValid.union(.hostTimeValid).rawValue

  FileManager.default.createFile(atPath: sidecar.path, contents: nil)
  let fh = try FileHandle(forWritingTo: sidecar)
  var header = Data("AFCLK001".utf8)
  var st = startTick
  var trim: UInt64 = 0
  var tb: UInt64 = numer | (denom << 32)
  withUnsafeBytes(of: &st) { header.append(contentsOf: $0) }
  withUnsafeBytes(of: &trim) { header.append(contentsOf: $0) }
  withUnsafeBytes(of: &tb) { header.append(contentsOf: $0) }
  try fh.write(contentsOf: header)

  let batchBlocks = 16384
  var chunk = Data(capacity: batchBlocks * 32)
  for base in stride(from: 0, to: totalBlocks, by: batchBlocks) {
    chunk.removeAll(keepingCapacity: true)
    let end = min(totalBlocks, base + batchBlocks)
    for b in base..<end {
      let frame = UInt64(b * blockFrames)
      let tNom = Double(frame) / sr
      // Smooth 20 ppm thermal ramp over 7200 s: drift rate(t) = 20e-6 * (t / 7200),
      // integral = 0.5 * 20e-6 * t^2 / 7200 (slew = 20 / 7200 = 0.0028 ppm/s << 5 ppm/s).
      let hostSec = tNom + 0.5 * 20e-6 * (tNom * tNom) / durationSec
      var fVal = frame
      var hVal = startTick + UInt64((hostSec * ticksPerSecond).rounded())
      var sVal = Double(frame)
      var nVal = UInt32(blockFrames)
      var flVal = flags
      withUnsafeBytes(of: &fVal) { chunk.append(contentsOf: $0) }
      withUnsafeBytes(of: &hVal) { chunk.append(contentsOf: $0) }
      withUnsafeBytes(of: &sVal) { chunk.append(contentsOf: $0) }
      withUnsafeBytes(of: &nVal) { chunk.append(contentsOf: $0) }
      withUnsafeBytes(of: &flVal) { chunk.append(contentsOf: $0) }
    }
    try fh.write(contentsOf: chunk)
  }
  try fh.close()

  var clk = TrackClock()
  clk.clockFile = sidecar.lastPathComponent
  clk.nominalRate = sr
  clk.estimatedRate = sr
  clk.offset = 0.0
  clk.blocks = totalBlocks
  clk.dropped = 0
  clk.lost = 0
  clk.sampleGaps = 0
  clk.sampleOverlaps = 0
  clk.hostJumps = 0

  let map = try ClockMap.load(for: dummyAudio, clock: clk, frames: totalFrames)
  #expect(map.maxSlewPPMPerSecond < 0.5)
  #expect(map.maxResidualFrames < 0.05)

  // 2. Non-first-track shared nonlinear anchor with distinct offsets:
  // Track 0 (offset=0.0) passes constant-rate checkFit;
  // Track 1 (offset=0.25) falls back to ClockMap (anchor = 0.25);
  // Track 2 (offset=0.50, shared clock) must compute advance relative to Track 1 (0.25), NOT Track 0 (0.0)!
  let subSR = 48000.0
  let blk = 512
  let nBlocks = 1200 // 12.8 seconds: constant-rate fit residual ~1.49 frames > 1.0 frame threshold
  let nFrames = nBlocks * blk
  let origin = mach_absolute_time()
  // Smooth nonlinear excursion (constant checkFit fails with ~1.49f residual,
  // while peak slew = 5.5e-5 * (2*pi/28)^2 * 1e6 = 2.77 ppm/s < 5 ppm/s).
  func nlHost(_ frame: Double, _ offsetSec: Double) -> Double {
    let t = offsetSec + frame / subSR
    return t + 5.5e-5 * sin(2.0 * .pi * t / 28.0)
  }
  let u0 = folder.appendingPathComponent("a0.wav")
  let u1 = folder.appendingPathComponent("a1.wav")
  let u2 = folder.appendingPathComponent("a2.wav")
  let uExt = folder.appendingPathComponent("ext.wav")

  func writeSine(_ url: URL, hostFn: (Double) -> Double) throws {
    let w = try Writer(url: url, rate: subSR, channels: 1)
    var s = [Float](repeating: 0, count: nFrames)
    for f in 0..<nFrames { s[f] = Float(sin(2.0 * .pi * 293.0 * hostFn(Double(f))) * 0.25) }
    try w.write(s[...])
    w.close()
  }
  // Track 0: constant rate (passes checkFit). Track 1 & 2: shared nonlinear clock with offsets 0.25s and 0.50s.
  try writeSine(u0) { $0 / subSR }
  try writeSine(u1) { nlHost($0, 0.25) }
  try writeSine(u2) { nlHost($0, 0.50) }
  try writeSine(uExt) { $0 / subSR }

  func makeClock(_ url: URL, shared: Bool, hostFn: (Double) -> Double) -> TrackClock {
    let stamps = (0..<nBlocks).map { b in
      let f = b * blk
      return AFStamp(
        frame: UInt64(f),
        host: origin + AVAudioTime.hostTime(forSeconds: hostFn(Double(f))),
        sample: Double(f), frames: UInt32(blk), flags: flags)
    }
    var c = ClockArchive(start: origin, first: 0, batches: [stamps], clock: TrackClock()).save(
      url, rate: subSR)
    c.onSharedTimeline = shared
    return c
  }
  let c0 = makeClock(u0, shared: true) { $0 / subSR }
  let c1 = makeClock(u1, shared: true) { nlHost($0, 0.25) }
  let c2 = makeClock(u2, shared: true) { nlHost($0, 0.50) }
  let cExt = makeClock(uExt, shared: false) { $0 / subSR }

  // Explicitly prove Track 0 passes constant-rate checkFit while Tracks 1 & 2
  // genuinely reject constant-rate fitting and force ClockMap nonlinear fallback!
  try c0.checkFit(for: u0, frames: Int64(nFrames))
  var c1FailedConst = false
  do { try c1.checkFit(for: u1, frames: Int64(nFrames)) } catch { c1FailedConst = true }
  var c2FailedConst = false
  do { try c2.checkFit(for: u2, frames: Int64(nFrames)) } catch { c2FailedConst = true }
  #expect(c1FailedConst && c2FailedConst)

  let jid = UUID()
  var sjob = Job(
    id: jid, routing: false,
    targets: [
      Target(pid: 1, birth: 1, bundle: nil),
      Target(pid: 2, birth: 2, bundle: nil),
      Target(pid: 3, birth: 3, bundle: nil),
    ],
    input: InputSpec(uid: "ext", name: "USB", channels: [1]), seconds: 15, bufferSeconds: 0)
  sjob.destination = folder
  try Data(jid.uuidString.utf8).write(to: folder.appendingPathComponent(".audioflow-id"))
  sjob.phase = .finished
  sjob.sharedAppClock = true
  sjob.tracks = [
    Track(file: u0.lastPathComponent, offset: 0.0, report: try Report.analyze(u0), timing: c0),
    Track(file: u1.lastPathComponent, offset: 0.25, report: try Report.analyze(u1), timing: c1),
    Track(file: u2.lastPathComponent, offset: 0.50, report: try Report.analyze(u2), timing: c2),
    Track(file: uExt.lastPathComponent, offset: 0.0, report: try Report.analyze(uExt), timing: cExt),
  ]
  let res = try SyncExport.session(sjob)
  #expect(res.clockModel == "piecewise-hermite")
  #expect((res.clockKnots?.count ?? 0) == 4)
  #expect(res.clockKnots?[0] == 0)
  #expect((res.clockKnots?[1] ?? 0) > 0)
  #expect((res.clockKnots?[2] ?? 0) > 0)
  #expect(res.clockKnots?[3] == 0)
  #expect(!(res.clockMapKnots?[1].isEmpty ?? true))
  #expect(!(res.clockMapKnots?[2].isEmpty ?? true))

  let lane1 = try AudioLane(url: res.folder.appendingPathComponent(res.files[1])).read(seconds: 5.0)
  let lane2 = try AudioLane(url: res.folder.appendingPathComponent(res.files[2])).read(seconds: 5.0)
  let mid = 256..<(min(lane1.samples.count, lane2.samples.count) - 256)
  let diff12 = zip(lane1.samples[mid], lane2.samples[mid]).map { abs($0 - $1) }.max() ?? 1
  #expect(diff12 < 0.001)
}

@Test func ioFramesOptionValidatesRangeAndDefaultsToNil() throws {
  let route = try #require(Command.catalog.first { $0.name == "route" })
  // Omitted --io-frames defaults to nil (zero hardware/aggregate property writes).
  let omitted = try CLI.parse(["--pid", "42", "--seconds", "10"], positional: false)
  try route.validate(omitted)
  #expect(omitted["ioFrames"] == nil)

  let valid = try CLI.parse(["--pid", "42", "--seconds", "10", "--io-frames", "32"], positional: false)
  try route.validate(valid)
  #expect(valid["ioFrames"] as? Int == 32)
  for bad in [0, 13, 4097, -1] {
    #expect(throws: Failure.self) {
      try route.validate(["pids": [42], "seconds": 10, "ioFrames": bad])
    }
  }
  // MCP tool count remains unchanged at 21.
  #expect(MCP.tools.count == 21)
}
