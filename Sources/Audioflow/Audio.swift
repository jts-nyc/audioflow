import AVFoundation
import Accelerate
import CoreAudio
import Foundation
import Ring

struct Report: Codable {
  let seconds: Double
  let sampleRate: Double
  let peaks: [Float]
  let fullScaleSamples: [Int]
  let silentChannels: [Int]
  let droppedFrames: UInt64

  static func analyze(_ url: URL, dropped: UInt64 = 0) throws -> Report {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    let count = Int(format.channelCount)
    guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
      let data = buffer.floatChannelData
    else { throw Failure("Unsupported audio format.") }
    var peaks = [Float](repeating: 0, count: count)
    var clipped = [Int](repeating: 0, count: count)
    var frames = 0
    while file.framePosition < file.length {
      try file.read(into: buffer)
      if buffer.frameLength == 0 { break }
      frames += Int(buffer.frameLength)
      for ch in 0..<count {
        var peak = peaks[ch]
        var clips = 0
        for i in 0..<Int(buffer.frameLength) {
          let v = abs(data[ch][i])
          guard v.isFinite else { throw Failure("Non-finite sample in audio file.") }
          peak = max(v, peak)
          if v >= 1 { clips += 1 }
        }
        peaks[ch] = peak
        clipped[ch] += clips
      }
    }
    guard frames > 0 else {
      throw Failure("No audio frames received. Check permissions and playback.")
    }
    return Report(
      seconds: Double(frames) / format.sampleRate, sampleRate: format.sampleRate,
      peaks: peaks, fullScaleSamples: clipped,
      silentChannels: peaks.indices.filter { peaks[$0] < 0.00001 }.map { $0 + 1 },
      droppedFrames: dropped)
  }
}

/// Fixed-capacity slab ring for rolling PCM history. Steady-state appends pack
/// into preallocated slabs and recycle unshared evicted buffers via Swift COW
/// without overwriting any slab leased to an in-flight snapshot or preview.
struct History {
  private struct Slab {
    var storage: [Float]
    var start: Int
    var end: Int
    var count: Int { end - start }
    var slice: ArraySlice<Float> { storage[start..<end] }
  }

  let capacity: Int
  let channels: Int
  private let slabSize: Int
  private var slabs = [Slab]()
  private var pool = [[Float]]()
  private var head = 0
  private(set) var count = 0

  init(capacity: Int, channels: Int = 1, slabSize: Int = 8192) {
    let ch = max(1, channels)
    self.channels = ch
    let alignedCap = max(ch, (max(ch, capacity) / ch) * ch)
    self.capacity = alignedCap
    let rawSlab = max(ch, min(alignedCap, slabSize))
    self.slabSize = max(ch, (rawSlab / ch) * ch)
  }

  private mutating func acquireSlab() -> [Float] {
    if var recycled = pool.popLast() {
      recycled.removeAll(keepingCapacity: true)
      return recycled
    }
    var fresh = [Float]()
    fresh.reserveCapacity(slabSize)
    return fresh
  }

  private mutating func sealTailIfNeeded() {
    guard head < slabs.count else { return }
    let idx = slabs.count - 1
    if slabs[idx].end < slabs[idx].storage.capacity {
      // Mark sealed by shrinking logical capacity tracking on next append via
      // sealed flag—represented cleanly by ensuring ordered snapshots never
      // mutate a published slab.
      sealedTail = true
    }
  }

  private var sealedTail = false

  mutating func append(_ chunk: ArraySlice<Float>) {
    let alignedLen = (chunk.count / channels) * channels
    guard alignedLen > 0 else { return }
    let alignedChunk = chunk.prefix(alignedLen)
    var input = alignedChunk.count > capacity ? alignedChunk.suffix(capacity) : alignedChunk
    while !input.isEmpty {
      if head == slabs.count || sealedTail || slabs[slabs.count - 1].end >= slabSize {
        var buf = acquireSlab()
        let take = min(slabSize, input.count)
        let prefix = input.prefix(take)
        buf.append(contentsOf: prefix)
        slabs.append(Slab(storage: buf, start: 0, end: take))
        sealedTail = false
        count += take
        input = input.dropFirst(take)
      } else {
        let idx = slabs.count - 1
        let room = slabSize - slabs[idx].end
        let take = min(room, input.count)
        let prefix = input.prefix(take)
        slabs[idx].storage.append(contentsOf: prefix)
        slabs[idx].end += take
        count += take
        input = input.dropFirst(take)
      }
    }
    while count > capacity, head < slabs.count {
      let excess = count - capacity
      let alignedExcess = ((excess + channels - 1) / channels) * channels
      let trim = min(alignedExcess, slabs[head].count)
      count -= trim
      slabs[head].start += trim
      if slabs[head].count == 0 {
        let evicted = slabs[head].storage
        slabs[head].storage = []
        if evicted.capacity == slabSize && pool.count < 8 {
          pool.append(evicted)
        }
        head += 1
      }
    }
    if head > 1024 {
      slabs.removeFirst(head)
      head = 0
    }
  }

  mutating func snapshotBlocks() -> [ArraySlice<Float>] {
    sealTailIfNeeded()
    return Array(slabs[head...].map(\.slice))
  }

  var ordered: [ArraySlice<Float>] {
    Array(slabs[head...].map(\.slice))
  }
}

struct Snapshot {
  let file: String
  let rate: Double
  let channels: Int
  let blocks: [ArraySlice<Float>]
  var offset: Double
  let dropped: UInt64
  var archive: ClockArchive? = nil

  func write(to folder: URL) throws -> Track {
    let url = folder.appendingPathComponent(file)
    let estimatedBytes = blocks.reduce(Int64(0)) { $0 + Int64($1.count) * 4 }
    let writer = try Writer(
      url: url, rate: rate, channels: channels, rf64: estimatedBytes >= Writer.rf64ThresholdBytes)
    for chunk in blocks { try writer.write(chunk) }
    writer.close()
    let clock = archive?.save(url, rate: rate)
    return Track(
      file: file, offset: clock?.placement ?? offset,
      report: try Report.analyze(url, dropped: dropped), timing: clock)
  }
}

struct Track: Codable {
  let file: String
  var offset: Double
  let report: Report
  var timing: TrackClock? = nil
}

final class Writer {
  /// Switch to Apple's RF64-capable WAVE container (RIFF below 4 GB, automatic
  /// RF64+ds64 promotion past 4 GB) whenever estimated payload approaches 4 GB.
  static let rf64ThresholdBytes: Int64 = 3_800_000_000

  let format: AVAudioFormat
  let usesRF64: Bool
  private let file: AVAudioFile
  private var converter: AVAudioConverter?
  private var reusablePCM: AVAudioPCMBuffer?

  init(url: URL, rate: Double, channels: Int, rf64: Bool = false) throws {
    guard let format = Self.pcm(rate: rate, channels: channels)
    else {
      throw Failure("Invalid sample rate or channel count.")
    }
    self.format = format
    if url.pathExtension == "m4a" {
      guard channels <= 2 else {
        throw Failure("For meeting audio, select one or two hardware channels.")
      }
      self.usesRF64 = false
      let encoderRate: Double = [44100.0, 48000.0].contains(rate) ? rate : 48000
      guard
        let input = AVAudioFormat(
          standardFormatWithSampleRate: encoderRate, channels: UInt32(channels))
      else {
        throw Failure("Cannot configure AAC.")
      }
      if rate != encoderRate {
        guard let converter = AVAudioConverter(from: format, to: input) else {
          throw Failure("Cannot resample for AAC.")
        }
        self.converter = converter
      }
      file = try AVAudioFile(
        forWriting: url,
        settings: [
          AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: encoderRate,
          AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: channels * 96000,
        ])
    } else {
      self.usesRF64 = rf64
      var settings = format.settings
      settings[AVLinearPCMIsNonInterleaved] = false
      if rf64 {
        settings[AVAudioFileTypeKey] = kAudioFileRF64Type
      }
      file = try AVAudioFile(forWriting: url, settings: settings)
    }
  }

  static func pcm(rate: Double, channels: Int) -> AVAudioFormat? {
    guard (1...8).contains(channels) else { return nil }
    if channels <= 2 {
      return AVAudioFormat(standardFormatWithSampleRate: rate, channels: UInt32(channels))
    }
    guard
      let layout = AVAudioChannelLayout(
        layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))
    else { return nil }
    return AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
  }

  func close() { file.close() }

  private func buffer(for frames: Int) throws -> AVAudioPCMBuffer {
    let needed = UInt32(frames)
    if let existing = reusablePCM, existing.frameCapacity >= needed {
      existing.frameLength = needed
      return existing
    }
    let capacity = max(needed, 8192)
    guard let created = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
      throw Failure("Cannot allocate audio buffer.")
    }
    created.frameLength = needed
    reusablePCM = created
    return created
  }

  func write(_ samples: ArraySlice<Float>) throws {
    let channels = Int(format.channelCount)
    let frames = samples.count / channels
    guard frames > 0 else { return }
    let block = try buffer(for: frames)
    guard let data = block.floatChannelData else {
      throw Failure("Cannot allocate audio buffer.")
    }
    if channels == 1 {
      samples.withUnsafeBufferPointer { src in
        if let base = src.baseAddress {
          data[0].update(from: base, count: frames)
        }
      }
    } else {
      for channel in 0..<channels {
        for i in 0..<frames {
          data[channel][i] = samples[samples.startIndex + i * channels + channel]
        }
      }
    }
    if let converter {
      let size = ceil(Double(frames) * converter.outputFormat.sampleRate / format.sampleRate) + 256
      guard
        let converted = AVAudioPCMBuffer(
          pcmFormat: converter.outputFormat, frameCapacity: UInt32(size))
      else { throw Failure("Cannot allocate AAC buffer.") }
      var error: NSError?
      var used = false
      let status = converter.convert(to: converted, error: &error) { _, state in
        if used {
          state.pointee = .noDataNow
          return nil
        }
        used = true
        state.pointee = .haveData
        return block
      }
      if let error { throw error }
      guard status != .error else { throw Failure("AAC conversion failed.") }
      if converted.frameLength > 0 { try file.write(from: converted) }
    } else {
      try file.write(from: block)
    }
  }
}

final class TrackInput {
  let device: AudioHardwareDevice
  let rate: Double
  let channels: Int
  let url: URL
  let ringMlocked: Bool
  private let ring: OpaquePointer
  private var callback: AudioDeviceIOProcID?
  private var scratch: [Float]
  private let clock: CaptureClock
  var timing: TrackClock { clock.report(ring) }
  var speech: SpeechSink?
  var sessionStart: UInt64 = 0
  private var writer: Writer?
  private var history: History?
  private var totalFrames = 0
  private(set) var finishWarning: String?
  private(set) var peak: Float = 0

  init(
    _ device: AudioHardwareDevice, url: URL, buffer: Int, seconds: Int, selection: [Int] = [],
    keepAudio: Bool = true
  )
    throws
  {
    self.device = device
    self.url = url
    let streams = try device.streams.filter { try $0.direction == .input }.map {
      try $0.virtualFormat
    }
    let rate = try device.nominalSampleRate
    let available = streams.reduce(0) { $0 + Int($1.mChannelsPerFrame) }
    let channels = selection.isEmpty ? available : selection.count
    guard selection.allSatisfy({ $0 > 0 && $0 <= available }) else {
      throw Failure("Input channel no longer available.")
    }
    guard rate >= 8000, rate <= 192000, (1...8).contains(channels),
      streams.allSatisfy({
        $0.mFormatID == kAudioFormatLinearPCM && $0.mBitsPerChannel == 32
          && $0.mFormatFlags & kAudioFormatFlagIsFloat != 0 && $0.mSampleRate == rate
      })
    else {
      throw Failure("Input must supply 1–8 channels of Float32 PCM at 8–192 kHz.")
    }
    let bytesPerSecond = Int64(rate) * Int64(channels) * 4
    let estimatedBytes = bytesPerSecond * Int64(buffer > 0 ? buffer : seconds)
    let useRF64 = url.pathExtension != "m4a" && estimatedBytes >= Writer.rf64ThresholdBytes
    if buffer > 0 {
      guard estimatedBytes <= 512_000_000 else {
        throw Failure("Reduce the rolling window size.")
      }
      history = History(capacity: Int(estimatedBytes / 4), channels: channels)
    } else if keepAudio {
      writer = try Writer(url: url, rate: rate, channels: channels, rf64: useRF64)
    }
    self.rate = rate
    self.channels = channels
    clock = CaptureClock(rate: rate, buffer: buffer, url: keepAudio ? url : nil)
    scratch = Array(repeating: 0, count: 8192 * channels)
    let ringFrames = UInt32(rate * 2)
    // Size stamp queue for down to 12-frame callbacks across the full 2-second ring.
    let stampCapacity = max(UInt32(256), ringFrames / 12 + 128)
    guard let r = af_create_sized(UInt32(channels), ringFrames, stampCapacity) else {
      throw Failure("Allocation failed.")
    }
    if !selection.isEmpty { af_select(r, UInt32(available), selection.map { UInt32($0 - 1) }) }
    ring = r
    ringMlocked = af_ring_mlocked(r)
  }

  func start() throws {
    try checkHAL(af_attach(device.id, ring, &callback), "Attach input")
    try checkHAL(AudioDeviceStart(device.id, callback), "Start audio")
  }

  func stop() {
    if let callback {
      AudioDeviceStop(device.id, callback)
      AudioDeviceDestroyIOProcID(device.id, callback)
      self.callback = nil
    }
  }

  func drain() throws {
    peak = 0
    // Bound each drain pass even if the producer outpaces disk I/O.
    for _ in 0...Int(rate * 2 / 8192) {
      let frames = Int(af_read(ring, &scratch, 8192))
      if frames == 0 { break }
      totalFrames += frames
      clock.consume(ring, start: sessionStart, through: totalFrames)
      let chunk = scratch.prefix(frames * channels)
      var blockPeak: Float = 0
      vDSP_maxmgv(scratch, 1, &blockPeak, vDSP_Length(chunk.count))
      peak = max(peak, blockPeak)
      do { try speech?.send(chunk, offset: offset(sessionStart)) } catch {
        speech?.end()
        speech = nil
        try writer?.write(chunk)
        throw error
      }
      if history != nil { history?.append(chunk) } else { try writer?.write(chunk) }
    }
  }

  private func offset(_ start: UInt64) -> Double {
    let origin = af_origin(ring)
    return origin > start ? AVAudioTime.seconds(forHostTime: origin - start) : 0
  }

  func snapshot(start: UInt64) throws -> Snapshot {
    guard history != nil, let count = history?.count, count > 0 else {
      throw Failure("No frames buffered yet.")
    }
    let blocks = history!.snapshotBlocks()
    let skipped = totalFrames - count / channels
    let archive = clock.snapshot(ring, start: start, first: skipped)
    return Snapshot(
      file: url.lastPathComponent, rate: rate, channels: channels,
      blocks: blocks,
      offset: archive.clock.placement ?? (offset(start) + Double(skipped) / rate),
      dropped: af_drops(ring), archive: archive)
  }

  func finish(start: UInt64) throws -> Track? {
    stop()
    var failure: Error?
    do { try drain() } catch { failure = error }
    clock.finish()
    speech?.end()
    guard history == nil, writer != nil else {
      history = nil
      if let failure { throw failure }
      if totalFrames == 0, speech != nil {
        throw Failure("No audio arrived. Check playback and system audio recording permissions.")
      }
      return nil
    }
    finishWarning = failure?.localizedDescription
    writer?.close()
    writer = nil
    return Track(
      file: url.lastPathComponent, offset: timing.placement ?? offset(start),
      report: try Report.analyze(url, dropped: af_drops(ring)), timing: timing)
  }

  deinit {
    stop()
    af_destroy(ring)
  }
}
