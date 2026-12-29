import AVFoundation
import CoreAudio
import Foundation
import Ring

/// Positive drift means a device delivered more frames per host second than nominal.
/// The fit is an estimate of the capture clock. A clean fit says nothing about
/// unreported latency in an app, converter, tap, or receiver.
struct TrackClock: Codable {
  var blocks = 0
  var missing = 0
  var lost: UInt64 = 0
  var dropped: UInt64 = 0
  var sampleGaps = 0
  var sampleOverlaps = 0
  var hostJumps = 0
  var hostJitterBlocks = 0
  var firstSample: Double?
  var firstHostOffset: Double?
  var nominalRate: Double?
  var onSharedTimeline: Bool?
  var maxHostStepErrorFrames = 0.0
  var driftPPM: Double?
  var driftFrames: Double?
  var estimatedRate: Double?
  var offset: Double?
  var clockFile: String?
  var archiveError = false

  var placement: Double? {
    guard warning == nil, let offset else { return nil }
    return max(0, offset)
  }

  var warning: String? {
    if dropped > 0 { return "\(dropped) audio frames dropped. Check the original recording." }
    if sampleGaps > 0 || sampleOverlaps > 0 {
      return "The device clock skipped or repeated frames. Alignment is unreliable."
    }
    if hostJumps > 0 {
      return "The host clock jumped. Check sync before using these tracks together."
    }
    if lost > 0 || missing > 0 {
      return "Some blocks have no valid timestamps. Cannot verify sync."
    }
    if archiveError { return "Could not save all block timestamps. Audio capture continued." }
    if hostJitterBlocks > 0, onSharedTimeline != true {
      return
        "Host timestamps varied by more than a sample. Verify independent tracks against a recorded signal."
    }
    if blocks < 2 || estimatedRate == nil { return "Waiting for enough clock data to check sync." }
    return nil
  }
}

struct ClockFit {
  private var previous: AFStamp?
  private var metrics = TrackClock()
  private var n = 0
  private var meanX = 0.0
  private var meanY = 0.0
  private var xx = 0.0
  private var xy = 0.0
  private var firstFrame: UInt64 = 0
  private var endFrame: UInt64 = 0

  static func elapsed(_ host: UInt64, since origin: UInt64) -> Double {
    host >= origin
      ? AVAudioTime.seconds(forHostTime: host - origin)
      : -AVAudioTime.seconds(forHostTime: origin - host)
  }

  mutating func add(_ stamp: AFStamp, start: UInt64, rate: Double) {
    metrics.blocks += 1
    // sampleTimeValid and hostTimeValid are independent bits.
    let valid = AudioTimeStampFlags.sampleTimeValid.union(.hostTimeValid).rawValue
    guard stamp.flags & valid == valid, stamp.host > 0, stamp.sample.isFinite, stamp.frames > 0
    else {
      metrics.missing += 1
      previous = nil
      return
    }
    if let last = previous {
      let expected = Double(last.frames)
      let gap = stamp.sample - last.sample - expected
      if gap > 0.5 { metrics.sampleGaps += 1 }
      if gap < -0.5 { metrics.sampleOverlaps += 1 }
      let step = Self.elapsed(stamp.host, since: last.host) * rate
      let error = abs(step - expected)
      metrics.maxHostStepErrorFrames = max(metrics.maxHostStepErrorFrames, error)
      if error > 1 { metrics.hostJitterBlocks += 1 }
      if step <= 0 || error > max(4, rate * 0.0001) { metrics.hostJumps += 1 }
    }
    previous = stamp
    if n == 0 {
      firstFrame = stamp.frame
      metrics.firstSample = stamp.sample
      metrics.firstHostOffset = Self.elapsed(stamp.host, since: start)
    }
    endFrame = stamp.frame
    // Online least squares in session-relative seconds. Subtract the
    // nominal clock first to keep precision over a two-hour recording.
    n += 1
    let x = Double(stamp.frame) / rate
    let y = Self.elapsed(stamp.host, since: start) - x
    let dx = x - meanX
    meanX += dx / Double(n)
    meanY += (y - meanY) / Double(n)
    xx += dx * (x - meanX)
    xy += dx * (y - meanY)
  }

  func report(rate: Double, first: Int = 0, dropped: UInt64 = 0, lost: UInt64 = 0) -> TrackClock {
    var result = metrics
    result.dropped = dropped
    result.lost = lost
    result.nominalRate = rate
    if let firstSample = metrics.firstSample, let host = metrics.firstHostOffset {
      let trim = Double(first) - Double(firstFrame)
      result.firstSample = firstSample + trim
      result.firstHostOffset = host + trim / rate
    }
    guard n >= 2, xx > 0 else { return result }
    let slope = xy / xx
    guard abs(slope) < 0.01 else {
      result.hostJumps += 1
      return result
    }
    let measured = rate / (1 + slope)
    result.offset = meanY - meanX * slope + Double(first) / measured
    result.estimatedRate = measured
    if Double(endFrame) - Double(firstFrame) >= rate * 0.5 {
      result.driftPPM = (measured / rate - 1) * 1e6
      result.driftFrames = -slope * (Double(endFrame) - Double(firstFrame))
    }
    return result
  }
}

/// The capture worker serializes reads. Each batch is immutable once delivered.
/// No disk I/O, floating-point statistics or Swift allocations run on the HAL thread.
final class CaptureClock {
  private var fit = ClockFit()
  private var scratch = [AFStamp](repeating: AFStamp(), count: 512)
  private var history = [[AFStamp]]()
  private var head = 0
  private let capacity: Int
  private let destination: URL?
  private var writer: FileHandle?
  private var failed = false
  private let rate: Double

  init(rate: Double, buffer: Int, url: URL?) {
    self.rate = rate
    capacity = Int(rate) * buffer
    destination = url?.pathExtension == "wav" && buffer == 0 ? url : nil
  }

  func consume(_ ring: OpaquePointer, start: UInt64, through frames: Int) {
    while true {
      let count = Int(af_read_stamps(ring, &scratch, UInt32(scratch.count)))
      guard count > 0 else { return }
      let batch = scratch.prefix(count)
      for item in batch { fit.add(item, start: start, rate: rate) }
      if capacity > 0 {
        history.append(Array(batch))
        let cutoff = UInt64(max(0, frames - capacity))
        while head < history.count, let last = history[head].last,
          last.frame + UInt64(last.frames) <= cutoff
        {
          history[head] = []
          head += 1
        }
        if head > 256 {
          history.removeFirst(head)
          head = 0
        }
      } else if let destination, !failed {
        do {
          if writer == nil { writer = try ClockArchive.open(destination, start: start, first: 0) }
          try batch.withUnsafeBytes { try writer?.write(contentsOf: $0) }
        } catch { failed = true }
      }
    }
  }

  func report(_ ring: OpaquePointer, first: Int = 0) -> TrackClock {
    var result = fit.report(
      rate: rate, first: first, dropped: af_drops(ring), lost: af_lost_stamps(ring))
    result.archiveError = failed
    if let destination, writer != nil && !failed {
      result.clockFile = ClockArchive.name(destination)
    }
    return result
  }

  func snapshot(_ ring: OpaquePointer, start: UInt64, first: Int) -> ClockArchive {
    ClockArchive(
      start: start, first: first, batches: Array(history[head...]),
      clock: report(ring, first: first))
  }

  func finish() {
    do { try writer?.close() } catch { failed = true }
  }
}

/// Hidden PCM companion in little-endian form. The first retained frame can be
/// inside the first block of a rolling save. Preserve that block without rounding.
struct ClockArchive {
  let start: UInt64
  let first: Int
  let batches: [[AFStamp]]
  let clock: TrackClock

  static func name(_ track: URL) -> String { ".\(track.lastPathComponent).afclock" }

  static func open(_ track: URL, start: UInt64, first: Int) throws -> FileHandle {
    let url = track.deletingLastPathComponent().appendingPathComponent(name(track))
    let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Failure("Could not create a clock log.") }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    var header = Data("AFCLK001".utf8)
    for value in [start, UInt64(first), UInt64(timebase.numer) | (UInt64(timebase.denom) << 32)] {
      withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
    }
    try output.write(contentsOf: header)
    return output
  }

  func save(_ url: URL, rate: Double) -> TrackClock {
    var local = ClockFit()
    var result = clock
    do {
      let file = try Self.open(url, start: start, first: first)
      for batch in batches {
        let kept = batch.drop { $0.frame + UInt64($0.frames) <= UInt64(first) }
        for stamp in kept { local.add(stamp, start: start, rate: rate) }
        try kept.withUnsafeBytes { try file.write(contentsOf: $0) }
      }
      try file.close()
      // Dropped audio and metadata are counted conservatively over the parent
      // session. Refit the saved interval for placement and drift.
      result = local.report(rate: rate, first: first, dropped: clock.dropped, lost: clock.lost)
      result.clockFile = Self.name(url)
    } catch { result.archiveError = true }
    return result
  }
}

extension Job {
  mutating func checkClocks() {
    var clocks = captureClocks ?? tracks.compactMap(\.timing)
    if phase == .live, clocks.contains(where: { $0.blocks < 2 && $0.dropped == 0 }) {
      timingNotice = "Waiting for capture clocks."
      return
    }
    if sharedAppClock == true, targets.count > 1 {
      guard clocks.count >= targets.count,
        let placements = TrackClock.sharedOffsets(Array(clocks.prefix(targets.count)))
      else {
        timingNotice =
          "The app sample counters and host times disagree or are incomplete. Check the original audio before aligning."
        return
      }
      for i in placements.indices {
        clocks[i].onSharedTimeline = true
        if captureClocks == nil, tracks.indices.contains(i), tracks[i].timing != nil {
          tracks[i].offset = placements[i]
          tracks[i].timing = clocks[i]
        }
      }
      if captureClocks != nil { captureClocks = clocks }
    }
    timingNotice = nil
    for (index, clock) in clocks.enumerated() {
      if let warning = clock.warning {
        timingNotice = "Track \(index + 1) • \(warning)"
        return
      }
    }
    if routing {
      timingNotice =
        routeTiming?.notice
        ?? "Verify this route with a recorded return before phase-critical work."
    } else if clocks.count > 1 {
      if input == nil && sharedAppClock == true { return }
      let drift = clocks.compactMap { clock -> Double? in
        guard let frames = clock.driftFrames, let hz = clock.nominalRate else { return nil }
        return frames / hz
      }
      let highestRate = clocks.compactMap(\.nominalRate).max() ?? 48000
      if let high = drift.max(), let low = drift.min(), (high - low) * highestRate > 1 {
        timingNotice =
          "These clocks diverged by more than a frame. Export synchronized copies and verify with a reference signal."
      } else if input != nil || sharedAppClock != true {
        timingNotice =
          "Separate capture clocks. Verify placement with a shared signal before combining tracks."
      }
    }
  }
}

extension TrackClock {
  /// Only call for distinct single-stream taps on the *same* stereo device.
  /// Neither a common sample rate nor two similar waveforms prove a shared
  /// sample counter. Require independent corroboration from the host clock.
  static func sharedOffsets(_ clocks: [TrackClock]) -> [Double]? {
    guard let reference = clocks.first, let base = reference.firstSample,
      let host = reference.firstHostOffset, let rate = reference.nominalRate,
      (8000...192000).contains(rate)
    else { return nil }
    let origin = reference.offset ?? host
    var offsets = [Double]()
    for c in clocks {
      guard c.nominalRate == rate, let sample = c.firstSample, let time = c.firstHostOffset,
        abs(sample - sample.rounded()) < 0.001, abs(sample) < 9e15,
        abs((time - host) * rate - (sample - base)) <= max(4, rate * 0.0001)
      else { return nil }
      offsets.append(origin + (sample - base).rounded() / rate)
    }
    let correction = min(0, offsets.min() ?? 0)
    return offsets.map { $0 - correction }
  }
}

struct RouteTiming: Codable, Equatable {
  let sampleRate: Double
  let bufferFrames: Int
  var requestedBufferFrames: Int? = nil
  var sourceBufferFrames: Int? = nil
  let sourceRate: Double?
  let defaultOutputRate: Double?
  let split: Bool
  var changed = false

  init(tap: Tap) throws {
    sampleRate = try tap.device.nominalSampleRate
    bufferFrames = try tap.device.bufferFrameSize
    guard sampleRate.isFinite, sampleRate > 0, bufferFrames > 0 else {
      throw Failure("Cannot read the current virtual input format.")
    }
    requestedBufferFrames = tap.requestedBufferFrames
    sourceBufferFrames = tap.sourceBufferFramesAfter
    sourceRate = tap.sourceDevice.flatMap { try? AudioHardwareDevice(id: $0).nominalSampleRate }
    defaultOutputRate = try? AudioHardwareSystem.shared.defaultOutputDevice?.nominalSampleRate
    split =
      (try? tap.device.inputStreamConfiguration.reduce(0) { $0 + Int($1.mNumberChannels) }) ?? 0 > 2
  }

  var notice: String {
    let quantumMS = String(format: "%.2f ms", 1000.0 * Double(bufferFrames) / sampleRate)
    let fmt = "\(Int(sampleRate)) Hz · \(bufferFrames) frames (\(quantumMS)). "
    if changed { return fmt + "Format changed. Recheck latency before using this path." }
    if let requested = requestedBufferFrames, requested != bufferFrames {
      return fmt + "Requested \(requested) frames; Core Audio applied \(bufferFrames) frames."
    }
    if let hz = sourceRate, hz != sampleRate {
      return fmt + "Source and input rates differ. Verify the return before recording."
    }
    if let hz = defaultOutputRate, hz != sampleRate {
      return fmt + "The default output rate differs. Some DAWs may switch it."
    }
    if split {
      return fmt + "Separate virtual channels may arrive at different times. Check each path."
    }
    return fmt + "Measure a recorded return before using this for live monitoring."
  }
}
