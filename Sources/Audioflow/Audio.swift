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

// Each block becomes immutable after delivery. A save holds references to the
// selected blocks while the producer continues evicting older ones.
struct History {
  let capacity: Int
  private var blocks = [ArraySlice<Float>]()
  private var head = 0
  private(set) var count = 0
  init(capacity: Int) { self.capacity = capacity }

  mutating func append(_ chunk: ArraySlice<Float>) {
    let block = Array(chunk.suffix(capacity))
    blocks.append(block[...])
    count += block.count
    while count > capacity {
      let trim = min(count - capacity, blocks[head].count)
      count -= trim
      blocks[head] = blocks[head].dropFirst(trim)
      if blocks[head].isEmpty {
        blocks[head] = []
        head += 1
      }
    }
    if head > 1024 {
      blocks.removeFirst(head)
      head = 0
    }
  }
  var ordered: [ArraySlice<Float>] { Array(blocks[head...]) }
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
    let writer = try Writer(url: url, rate: rate, channels: channels)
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
  let format: AVAudioFormat
  private let file: AVAudioFile
  private var converter: AVAudioConverter?
  init(url: URL, rate: Double, channels: Int) throws {
    guard let format = Self.pcm(rate: rate, channels: channels)
    else {
      throw Failure("Invalid sample rate or channel count.")
    }
    self.format = format
    if url.pathExtension == "m4a" {
      guard channels <= 2 else {
        throw Failure("For meeting audio, select one or two hardware channels.")
      }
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
      var settings = format.settings
      settings[AVLinearPCMIsNonInterleaved] = false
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

  func write(_ samples: ArraySlice<Float>) throws {
    let channels = Int(format.channelCount)
    let frames = samples.count / channels
    guard frames > 0 else { return }
    guard let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)),
      let data = block.floatChannelData
    else { throw Failure("Cannot allocate audio buffer.") }
    block.frameLength = UInt32(frames)
    for channel in 0..<channels {
      for i in 0..<frames {
        data[channel][i] = samples[samples.startIndex + i * channels + channel]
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
    let bytes = Int(rate) * channels * 4
    guard
      !keepAudio || url.pathExtension == "m4a"
        || bytes * (buffer > 0 ? buffer : seconds) < 4_200_000_000
    else {
      throw Failure("Recording exceeds WAV size limit. Shorten the session.")
    }
    if buffer > 0 {
      guard buffer * bytes <= 512_000_000 else { throw Failure("Reduce the rolling window size.") }
      history = History(capacity: buffer * bytes / 4)
    } else if keepAudio {
      writer = try Writer(url: url, rate: rate, channels: channels)
    }
    self.rate = rate
    self.channels = channels
    clock = CaptureClock(rate: rate, buffer: buffer, url: keepAudio ? url : nil)
    scratch = Array(repeating: 0, count: 8192 * channels)
    guard let r = af_create(UInt32(channels), UInt32(rate * 2)) else {
      throw Failure("Allocation failed.")
    }
    if !selection.isEmpty { af_select(r, UInt32(available), selection.map { UInt32($0 - 1) }) }
    ring = r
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
    // Bound each run-loop pass even if the producer outpaces disk I/O.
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
    guard let history, history.count > 0 else { throw Failure("No frames buffered yet.") }
    let skipped = totalFrames - history.count / channels
    let archive = clock.snapshot(ring, start: start, first: skipped)
    return Snapshot(
      file: url.lastPathComponent, rate: rate, channels: channels,
      blocks: history.ordered,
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
