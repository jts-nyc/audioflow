import AVFoundation
import Foundation

struct SyncResult: Codable {
  let folder: URL
  let files: [String]
  let sampleRate: Double
  let frames: Int
  let start: Double
  let sourceStartFrames: [Double]
  let sourceSteps: [Double]
  let inverted: [Bool]
  let basis: String
  var clockModel: String? = nil
  var clockKnots: [Int]? = nil
  var clockMapKnots: [[ClockMap.Knot]]? = nil
  var maxClockResidualFrames: Double? = nil
}

enum SyncExport {
  static func newFolder(in destination: URL, name: String) throws -> URL {
    let url = destination.appendingPathComponent(
      "\(name) \(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    return url
  }

  static func render(
    _ sources: [PlacedAudio], in destination: URL, basis: String,
    clockModel: String? = nil, clockKnots: [Int]? = nil,
    clockMapKnots: [[ClockMap.Knot]]? = nil, maxClockResidualFrames: Double? = nil
  ) throws -> SyncResult {
    guard (2...16).contains(sources.count), let reference = sources.first,
      let start = sources.map(\.start).max(), let end = sources.map(\.end).min(), end > start
    else { throw Failure("Select tracks with overlapping audio.") }
    let frames: Int
    if let refMap = reference.clockMap {
      let f0 = refMap.frame(atHostSeconds: start)
      let f1 = refMap.frame(atHostSeconds: end)
      frames = Int(floor(f1 - f0 + 0.000001))
    } else {
      frames = Int(floor((end - start) * reference.measuredRate + 0.000001))
    }
    guard frames > 0 else { throw Failure("Select tracks with overlapping audio.") }
    let folder = try newFolder(in: destination, name: "Aligned")
    var completed = false
    defer { if !completed { try? FileManager.default.removeItem(at: folder) } }
    var files = [String]()
    for (i, source) in sources.enumerated() {
      let name = SaveRule.clean(source.url.deletingPathExtension().lastPathComponent)
      let file = "\(i + 1) · \(name).wav"
      try source.render(
        to: folder.appendingPathComponent(file), from: start, frames: frames,
        outputRate: reference.rate, clockRate: reference.measuredRate,
        referenceMap: reference.clockMap)
      files.append(file)
    }
    let result = SyncResult(
      folder: folder, files: files, sampleRate: reference.rate, frames: frames,
      start: start,
      sourceStartFrames: sources.map { src in
        if let m = src.clockMap { return m.frame(atHostSeconds: start) + src.mapFrameOffset }
        return (start - src.start) * src.measuredRate
      },
      sourceSteps: sources.map { $0.measuredRate / reference.measuredRate },
      inverted: sources.map(\.invert), basis: basis,
      clockModel: clockModel, clockKnots: clockKnots, clockMapKnots: clockMapKnots,
      maxClockResidualFrames: maxClockResidualFrames)
    try JSONEncoder().encode(result).write(
      to: folder.appendingPathComponent("alignment.json"), options: .atomic)
    completed = true
    return result
  }

  static func session(_ job: Job) throws -> SyncResult {
    guard job.phase == .finished, job.tracks.count >= 2,
      job.tracks.count == job.targets.count + (job.input == nil ? 0 : 1)
    else { throw Failure("Choose a complete multitrack recording or saved rolling window.") }
    let folder = try job.checkedMediaFolder()
    let shared = job.sharedAppClock == true && job.targets.count > 1
    let appsOnly = shared && job.input == nil
    var placed = [PlacedAudio]()
    var usedPiecewise = false
    var knotCounts = [Int]()
    var mapKnotsList = [[ClockMap.Knot]]()
    var maxResidual = 0.0
    var sharedMap: ClockMap?
    var sharedAnchorOffset: Double?
    for (i, track) in job.tracks.enumerated() {
      let url = try track.original(in: folder)
      guard url.pathExtension == "wav", track.report.droppedFrames == 0, let clock = track.timing,
        clock.warning == nil, let hz = clock.estimatedRate, let host = clock.offset,
        clock.nominalRate == track.report.sampleRate
      else {
        throw Failure(
          "Track \(i + 1) needs an intact WAV and reliable Audioflow clock data. Check the timing report."
        )
      }
      let same = shared && i < job.targets.count
      guard !same || clock.onSharedTimeline == true else {
        throw Failure("Shared sample timeline not verified.")
      }
      let measured =
        same ? (appsOnly ? track.report.sampleRate : placed.first?.measuredRate ?? hz) : hz
      let position =
        same
        ? (track.offset - job.tracks[0].offset) * track.report.sampleRate / measured
          + (placed.first?.start ?? host) : host
      let probeFile = try AVAudioFile(forReading: url)
      let fileLength = probeFile.length
      var map: ClockMap? = nil
      var mapAdvance = 0.0
      var ownBounds: (start: Double, end: Double)? = nil
      if !appsOnly {
        if same, let sharedMap, let anchorOffset = sharedAnchorOffset {
          // Always validate this track's own sidecar clock log (never skip
          // integrity verification or mask a missing/corrupt companion file),
          // and compute mapAdvance relative to the exact sharedMap anchor!
          let ownMap = try ClockMap.load(for: url, clock: clock, frames: fileLength)
          map = sharedMap
          mapAdvance = (anchorOffset - track.offset) * track.report.sampleRate
          ownBounds = (ownMap.startHostSeconds, ownMap.endHostSeconds)
          knotCounts.append(sharedMap.knots.count)
          mapKnotsList.append(sharedMap.knots)
          maxResidual = max(maxResidual, ownMap.maxResidualFrames)
        } else {
          do {
            try clock.checkFit(for: url, frames: fileLength)
            knotCounts.append(0)
            mapKnotsList.append([])
          } catch {
            // Smooth nonlinear thermal drift falls back to validated monotone
            // cubic Hermite clock mapping; hard discontinuities still fail.
            let fitted = try ClockMap.load(for: url, clock: clock, frames: fileLength)
            map = fitted
            if same {
              sharedMap = fitted
              sharedAnchorOffset = track.offset
            }
            usedPiecewise = true
            knotCounts.append(fitted.knots.count)
            mapKnotsList.append(fitted.knots)
            maxResidual = max(maxResidual, fitted.maxResidualFrames)
          }
        }
      }
      let source = try PlacedAudio(
        url, start: position, rate: measured, advance: mapAdvance, clockMap: map,
        ownBounds: ownBounds)
      guard source.rate == track.report.sampleRate, source.channels == track.report.peaks.count,
        abs(Double(source.file.length) - track.report.seconds * source.rate) < 0.01
      else {
        throw Failure("An original track changed. Its clock data cannot be applied.")
      }
      placed.append(source)
    }
    let model =
      appsOnly
      ? "shared-sample-counter"
      : usedPiecewise ? "piecewise-hermite" : "constant-rate"
    let basis =
      appsOnly
      ? "Shared device sample counters"
      : usedPiecewise
        ? "Validated piecewise-smooth host clock map. Verify electronic latency with a probe."
        : "Estimated host clock fit. Verify electronic latency with a probe."
    return try render(
      placed, in: folder, basis: basis,
      clockModel: model,
      clockKnots: usedPiecewise ? knotCounts : nil,
      clockMapKnots: usedPiecewise ? mapKnotsList : nil,
      maxClockResidualFrames: usedPiecewise ? maxResidual : nil)
  }
}

extension TrackClock {
  /// Fit a constant rate correction only if every logged timestamp agrees
  /// with the fitted clock to within a sample. Process large logs in chunks.
  func checkFit(for url: URL, frames: Int64) throws {
    guard let name = clockFile, name == ClockArchive.name(url),
      let offset, let estimatedRate, blocks > 1, blocks <= frames
    else { throw Failure("Missing clock log.") }
    let sidecar = url.deletingLastPathComponent().appendingPathComponent(name)
    let info = try sidecar.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard info.isRegularFile == true, info.isSymbolicLink != true,
      info.fileSize == (blocks + 1) * 32
    else { throw Failure("Invalid clock log.") }
    let file = try FileHandle(forReadingFrom: sidecar)
    defer { try? file.close() }
    guard let header = try file.read(upToCount: 32), header.count == 32,
      header.prefix(8) == Data("AFCLK001".utf8)
    else { throw Failure("Unknown clock log format.") }
    func u64(_ i: Int) -> UInt64 {
      header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt64.self) }
    }
    let start = u64(8)
    let trim = u64(16)
    let scale = Double(u64(24) & 0xffff_ffff) * 1e-9 / Double(u64(24) >> 32)
    var last: UInt64?
    for index in stride(from: 0, to: blocks, by: 4096) {
      let count = min(blocks - index, 4096)
      guard let bytes = try file.read(upToCount: count * 32), bytes.count == count * 32 else {
        throw Failure("Incomplete clock log.")
      }
      try bytes.withUnsafeBytes { raw in
        for i in stride(from: 0, to: raw.count, by: 32) {
          let frame = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
          let host = raw.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self)
          let n = UInt64(raw.loadUnaligned(fromByteOffset: i + 24, as: UInt32.self))
          let position = (Double(host) - Double(start)) * scale
          let error = (position - offset) * estimatedRate - (Double(frame) - Double(trim))
          guard n > 0, frame < 1 << 52,
            last.map({ frame == $0 }) ?? (frame <= trim && trim - frame < n),
            abs(error) <= 1
          else {
            throw Failure(
              "Clock drift is uneven or the log is incomplete. A constant correction would be unreliable."
            )
          }
          last = frame + n
        }
      }
    }
    guard let last, last >= trim, last - trim == UInt64(frames) else {
      throw Failure("Audio length does not match the clock log.")
    }
  }
}
