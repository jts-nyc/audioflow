import CoreAudio
import Foundation

/// Validated piecewise-smooth clock map derived from an AFCLK001 sidecar log.
/// Preserves TrackClock.checkFit() for strict constant-rate checks while
/// supporting smooth multi-hour thermal crystal drift between independent
/// hardware clocks without ever hiding genuine gaps, overlaps, or clock jumps.
struct ClockMap: Sendable {
  struct Knot: Codable, Sendable {
    let frame: Double
    let hostSeconds: Double
    let slopeSecondsPerFrame: Double
  }

  let nominalRate: Double
  let totalFrames: Int64
  let knots: [Knot]
  let maxResidualFrames: Double
  let minPPM: Double
  let maxPPM: Double
  let maxSlewPPMPerSecond: Double

  var startHostSeconds: Double { knots.first!.hostSeconds }
  var endHostSeconds: Double { knots.last!.hostSeconds }

  /// Monotone cubic Hermite (PCHIP) evaluation mapping file frame -> session host seconds.
  func hostSeconds(atFrame frame: Double) -> Double {
    guard knots.count >= 2 else { return knots[0].hostSeconds }
    let x = min(max(frame, knots.first!.frame), knots.last!.frame)
    var lo = 0
    var hi = knots.count - 1
    while hi - lo > 1 {
      let mid = (lo + hi) >> 1
      if knots[mid].frame <= x { lo = mid } else { hi = mid }
    }
    let a = knots[lo]
    let b = knots[hi]
    let h = b.frame - a.frame
    guard h > 0 else { return a.hostSeconds }
    let t = (x - a.frame) / h
    let t2 = t * t
    let t3 = t2 * t
    let h00 = 2 * t3 - 3 * t2 + 1
    let h10 = t3 - 2 * t2 + t
    let h01 = -2 * t3 + 3 * t2
    let h11 = t3 - t2
    return h00 * a.hostSeconds + h10 * h * a.slopeSecondsPerFrame
      + h01 * b.hostSeconds + h11 * h * b.slopeSecondsPerFrame
  }

  /// Strict monotone inversion mapping session host seconds -> file frame.
  func frame(atHostSeconds host: Double) -> Double {
    guard knots.count >= 2 else { return knots[0].frame }
    if host <= knots.first!.hostSeconds { return knots.first!.frame }
    if host >= knots.last!.hostSeconds { return knots.last!.frame }
    var loIdx = 0
    var hiIdx = knots.count - 1
    while hiIdx - loIdx > 1 {
      let mid = (loIdx + hiIdx) >> 1
      if knots[mid].hostSeconds <= host { loIdx = mid } else { hiIdx = mid }
    }
    var a = knots[loIdx].frame
    var b = knots[hiIdx].frame
    // Bracketed bisection converges to relative precision max(1e-9, 1e-12 * |b|)
    // frames in <= 52 evaluations.
    let fa = knots[loIdx].hostSeconds - host
    let fb = knots[hiIdx].hostSeconds - host
    var x = a + (b - a) * (-fa / max(1e-18, fb - fa))
    let tol = max(1e-9, 1e-12 * max(1.0, abs(b)))
    for _ in 0..<52 {
      let fx = hostSeconds(atFrame: x) - host
      if abs(fx) * nominalRate < tol { return x }
      if fx < 0 { a = x } else { b = x }
      let next = 0.5 * (a + b)
      if abs(b - a) < tol { return next }
      x = next
    }
    return x
  }

  /// Local instantaneous ratio (file frames per host second) / nominalRate.
  var maxDownsampleRatio: Double {
    // Largest source frames per output host-second divided by nominalRate.
    1.0 + max(0.0, maxPPM) * 1e-6
  }

  /// Stage 1: raw AFCLK001 integrity gate (flags, sample counter continuity,
  /// frame continuity, monotonic host ticks, exact file length coverage).
  /// Stage 2: smoothness gate (bounded local rate +/- maxRatePPM, bounded slew
  /// <= maxSlewPPMPerSecond, monotone cubic Hermite spline with per-block
  /// residual <= maxResidualLimit frames).
  static func load(
    for audioURL: URL, clock: TrackClock, frames: Int64,
    maxRatePPM: Double = 500.0, maxSlewPPMPerSecond: Double = 5.0,
    maxResidualLimit: Double = 1.0
  ) throws -> ClockMap {
    guard let name = clock.clockFile, name == ClockArchive.name(audioURL),
      let rate = clock.nominalRate, (8000...192000).contains(rate),
      clock.warning == nil, clock.dropped == 0, clock.lost == 0,
      clock.sampleGaps == 0, clock.sampleOverlaps == 0, clock.hostJumps == 0,
      clock.blocks >= 4, Int64(clock.blocks) <= frames
    else { throw Failure("Missing or faulted clock log for piecewise sync.") }

    let sidecar = audioURL.deletingLastPathComponent().appendingPathComponent(name)
    guard
      let info = try? sidecar.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ]),
      info.isRegularFile == true, info.isSymbolicLink != true,
      info.fileSize == (clock.blocks + 1) * 32
    else { throw Failure("Invalid clock log.") }

    let file = try FileHandle(forReadingFrom: sidecar)
    defer { try? file.close() }
    guard let header = try file.read(upToCount: 32), header.count == 32,
      header.prefix(8) == Data("AFCLK001".utf8)
    else { throw Failure("Unknown clock log format.") }
    func u64(_ data: Data, _ offset: Int) -> UInt64 {
      data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
    }
    let startTick = u64(header, 8)
    let trim = u64(header, 16)
    let tb = u64(header, 24)
    let numer = Double(tb & 0xffff_ffff)
    let denom = Double(tb >> 32)
    guard numer > 0, denom > 0 else { throw Failure("Invalid clock log timebase.") }
    let scale = numer * 1e-9 / denom

    let validFlags = AudioTimeStampFlags.sampleTimeValid.union(.hostTimeValid).rawValue
    struct RawPoint {
      let fileFrame: Double
      let hostSeconds: Double
      let blockFrames: UInt32
    }
    var points = [RawPoint]()
    points.reserveCapacity(clock.blocks + 1)

    var lastFrameEnd: UInt64?
    var lastSampleEnd: Double?
    var lastHost: UInt64?
    for index in stride(from: 0, to: clock.blocks, by: 4096) {
      let count = min(clock.blocks - index, 4096)
      guard let bytes = try file.read(upToCount: count * 32), bytes.count == count * 32 else {
        throw Failure("Incomplete clock log.")
      }
      try bytes.withUnsafeBytes { raw in
        for i in stride(from: 0, to: raw.count, by: 32) {
          let frame = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
          let host = raw.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self)
          let sample = raw.loadUnaligned(fromByteOffset: i + 16, as: Double.self)
          let n = raw.loadUnaligned(fromByteOffset: i + 24, as: UInt32.self)
          let flags = raw.loadUnaligned(fromByteOffset: i + 28, as: UInt32.self)
          guard flags & validFlags == validFlags, host > 0, sample.isFinite, n > 0,
            frame < 1 << 52
          else { throw Failure("Invalid timestamp entry in clock log.") }
          if let expectedFrame = lastFrameEnd {
            guard frame == expectedFrame else {
              throw Failure("Non-contiguous frame counter in clock log.")
            }
          } else {
            guard frame <= trim && trim - frame < UInt64(n) else {
              throw Failure("First clock log block does not cover file start.")
            }
          }
          if let expectedSample = lastSampleEnd {
            guard abs(sample - expectedSample) <= 0.5 else {
              throw Failure("Device sample counter discontinuity in clock log.")
            }
          }
          if let prevHost = lastHost {
            guard host > prevHost else { throw Failure("Non-monotonic host clock in clock log.") }
          }
          lastFrameEnd = frame + UInt64(n)
          lastSampleEnd = sample + Double(n)
          lastHost = host
          let relHost =
            host >= startTick
            ? Double(host - startTick) * scale
            : -Double(startTick - host) * scale
          let relFrame = Double(Int64(frame) - Int64(trim))
          points.append(RawPoint(fileFrame: relFrame, hostSeconds: relHost, blockFrames: n))
        }
      }
    }
    guard let endFrame = lastFrameEnd, endFrame >= trim, endFrame - trim == UInt64(frames) else {
      throw Failure("Audio length does not match the clock log.")
    }

    // Extrapolate the final endpoint (fileFrame == Double(frames)) from the last local slope
    // using centered coordinates to avoid large-frame intercept cancellation.
    let tailCount = min(points.count, max(4, min(32, points.count / 4)))
    let tailSlice = Array(points.suffix(tailCount))
    let tailX0 = tailSlice[0].fileFrame
    let tailY0 = tailSlice[0].hostSeconds
    let tailFit = linearFit(tailSlice.map { ($0.fileFrame - tailX0, $0.hostSeconds - tailY0) })
    let endHost = tailY0 + tailFit.intercept + tailFit.slope * (Double(frames) - tailX0)
    let endPoint = RawPoint(fileFrame: Double(frames), hostSeconds: endHost, blockFrames: 0)

    // Choose knot spacing: at least ~0.25 s and at most ~2.0 s per knot,
    // ensuring >= 2 knots and >= 4 samples per window.
    let duration = Double(frames) / rate
    let targetSpan = min(2.0, max(0.25, duration / 12.0))
    let strideFrames = max(Double(points[0].blockFrames) * 4.0, targetSpan * rate)

    var knotPositions = [0.0]
    var cursor = strideFrames
    while cursor < Double(frames) - strideFrames * 0.5 {
      knotPositions.append(cursor)
      cursor += strideFrames
    }
    knotPositions.append(Double(frames))

    // Strictly O(N) sliding-window local OLS centered at each knot on
    // nominal-clock residuals (host - frame/rate), preventing floating-point
    // cancellation even across multi-hour recordings.
    let allPoints = points + [endPoint]
    let totalPts = allPoints.count
    var rawKnots = [(frame: Double, host: Double, slope: Double)]()
    rawKnots.reserveCapacity(knotPositions.count)
    let halfWindow = max(strideFrames * 0.75, Double(points[0].blockFrames) * 3.0)
    var winLo = 0
    var winHi = 0
    for pos in knotPositions {
      let loBound = pos - halfWindow
      let hiBound = pos + halfWindow
      while winHi < totalPts && allPoints[winHi].fileFrame <= hiBound {
        winHi += 1
      }
      while winLo < winHi && allPoints[winLo].fileFrame < loBound {
        winLo += 1
      }
      let loI: Int
      let hiI: Int
      if winHi - winLo >= 3 {
        loI = winLo
        hiI = winHi
      } else {
        loI = max(0, min(totalPts - 1, winLo) - 2)
        hiI = min(totalPts, loI + 4)
      }
      let count = hiI - loI
      let rAnchor = allPoints[loI].hostSeconds - allPoints[loI].fileFrame / rate
      var sx = 0.0
      var srSum = 0.0
      for idx in loI..<hiI {
        let pt = allPoints[idx]
        sx += pt.fileFrame - pos
        srSum += (pt.hostSeconds - pt.fileFrame / rate) - rAnchor
      }
      let mx = sx / Double(count)
      let mr = srSum / Double(count)
      var xx = 0.0
      var xr = 0.0
      for idx in loI..<hiI {
        let pt = allPoints[idx]
        let dx = (pt.fileFrame - pos) - mx
        let dr = ((pt.hostSeconds - pt.fileFrame / rate) - rAnchor) - mr
        xx += dx * dx
        xr += dx * dr
      }
      let resSlope = xx > 1e-12 ? xr / xx : 0.0
      let slope = (1.0 / rate) + resSlope
      let hostAtPos = pos / rate + rAnchor + (mr - resSlope * mx)
      guard slope > 0 else { throw Failure("Non-monotonic local clock slope.") }
      let ppm = (1.0 / (slope * rate) - 1.0) * 1e6
      guard abs(ppm) <= maxRatePPM else {
        throw Failure(
          String(format: "Clock rate offset (%.1f ppm) exceeds smooth drift bounds.", ppm))
      }
      rawKnots.append((pos, hostAtPos, slope))
    }

    // Check rate slew between consecutive knots AND between fine local windows
    // so abrupt slope kinks (e.g. sudden +/-200 ppm reversals) are always rejected.
    var minPPM = Double.infinity
    var maxPPM = -Double.infinity
    var maxSlew = 0.0
    for k in rawKnots {
      let ppm = (1.0 / (k.slope * rate) - 1.0) * 1e6
      minPPM = min(minPPM, ppm)
      maxPPM = max(maxPPM, ppm)
    }
    for i in 1..<rawKnots.count {
      let dt = (rawKnots[i].frame - rawKnots[i - 1].frame) / rate
      let ppm0 = (1.0 / (rawKnots[i - 1].slope * rate) - 1.0) * 1e6
      let ppm1 = (1.0 / (rawKnots[i].slope * rate) - 1.0) * 1e6
      let slew = abs(ppm1 - ppm0) / max(dt, 1e-6)
      maxSlew = max(maxSlew, slew)
      guard slew <= maxSlewPPMPerSecond else {
        throw Failure(
          String(
            format: "Clock drift changed too abruptly (%.1f ppm/s). Check device clock stability.",
            slew))
      }
    }

    // Also validate fine-grained overlapping secant slopes across raw blocks
    // to catch sharp kinks shorter than the knot spacing.
    let fineStep = max(2, min(16, points.count / 10))
    if points.count > fineStep * 2 {
      var prevFinePPM: Double?
      var prevFineTime: Double?
      for idx in stride(from: fineStep, to: points.count, by: fineStep) {
        let p0 = points[idx - fineStep]
        let p1 = points[idx]
        let df = p1.fileFrame - p0.fileFrame
        let dh = p1.hostSeconds - p0.hostSeconds
        guard df > 0, dh > 0 else { throw Failure("Invalid clock interval.") }
        let ppm = (df / (dh * rate) - 1.0) * 1e6
        guard abs(ppm) <= maxRatePPM else {
          throw Failure("Clock rate exceeded smooth drift bounds.")
        }
        let midTime = 0.5 * (p0.fileFrame + p1.fileFrame) / rate
        if let lastPPM = prevFinePPM, let lastTime = prevFineTime {
          let dt = max(midTime - lastTime, 1e-6)
          let localSlew = abs(ppm - lastPPM) / dt
          // Allow small timestamp quantization noise on short windows while
          // still catching genuine abrupt slope reversals.
          let quantizationAllowance = (2.0 / max(df, 1.0)) * 1e6 / dt
          if localSlew > maxSlewPPMPerSecond + quantizationAllowance {
            throw Failure("Clock drift is uneven or contains an abrupt slope change.")
          }
        }
        prevFinePPM = ppm
        prevFineTime = midTime
      }
    }

    // Fritsch-Carlson monotone cubic Hermite (PCHIP) tangent clamping ensures
    // strict monotonicity on every interval between knots.
    let n = rawKnots.count
    var deltas = [Double](repeating: 0, count: n - 1)
    for i in 0..<(n - 1) {
      let h = rawKnots[i + 1].frame - rawKnots[i].frame
      let dy = rawKnots[i + 1].host - rawKnots[i].host
      guard h > 0, dy > 0 else { throw Failure("Non-monotonic knot sequence in clock map.") }
      deltas[i] = dy / h
    }
    var tangents = [Double](repeating: 0, count: n)
    tangents[0] = deltas[0]
    tangents[n - 1] = deltas[n - 2]
    for i in 1..<(n - 1) {
      if deltas[i - 1] * deltas[i] <= 0 {
        tangents[i] = 0
      } else {
        let h0 = rawKnots[i].frame - rawKnots[i - 1].frame
        let h1 = rawKnots[i + 1].frame - rawKnots[i].frame
        let w1 = 2 * h1 + h0
        let w2 = h1 + 2 * h0
        tangents[i] = (w1 + w2) / (w1 / deltas[i - 1] + w2 / deltas[i])
      }
    }
    for i in 0..<(n - 1) {
      let d = deltas[i]
      let alpha = tangents[i] / d
      let beta = tangents[i + 1] / d
      let sq = alpha * alpha + beta * beta
      if sq > 9.0 {
        let tau = 3.0 / sqrt(sq)
        tangents[i] = tau * alpha * d
        tangents[i + 1] = tau * beta * d
      }
    }

    let knots = (0..<n).map {
      Knot(frame: rawKnots[$0].frame, hostSeconds: rawKnots[$0].host, slopeSecondsPerFrame: tangents[$0])
    }

    // Verify every logged block lies within maxResidualLimit samples of the smooth map
    // in strictly O(N) time using a monotonic knot cursor (no per-point binary search).
    var maxRes = 0.0
    var knotIdx = 0
    for p in points {
      let clampedFrame = min(max(0.0, p.fileFrame), knots.last!.frame)
      while knotIdx + 1 < knots.count - 1 && knots[knotIdx + 1].frame <= clampedFrame {
        knotIdx += 1
      }
      let a = knots[knotIdx]
      let b = knots[knotIdx + 1]
      let h = b.frame - a.frame
      let predicted: Double
      if h > 0 {
        let t = (clampedFrame - a.frame) / h
        let t2 = t * t
        let t3 = t2 * t
        predicted =
          (2 * t3 - 3 * t2 + 1) * a.hostSeconds
          + (t3 - 2 * t2 + t) * h * a.slopeSecondsPerFrame
          + (-2 * t3 + 3 * t2) * b.hostSeconds
          + (t3 - t2) * h * b.slopeSecondsPerFrame
      } else {
        predicted = a.hostSeconds
      }
      let actualAtClamped =
        p.fileFrame >= 0 ? p.hostSeconds : p.hostSeconds - p.fileFrame / rate
      let errFrames = abs(predicted - actualAtClamped) * rate
      maxRes = max(maxRes, errFrames)
      guard errFrames <= maxResidualLimit else {
        throw Failure(
          String(
            format: "Clock residual (%.2f samples) exceeded smooth drift tolerance.", errFrames))
      }
    }

    return ClockMap(
      nominalRate: rate, totalFrames: frames, knots: knots,
      maxResidualFrames: maxRes, minPPM: minPPM, maxPPM: maxPPM, maxSlewPPMPerSecond: maxSlew)
  }

  private static func linearFit(_ xy: [(Double, Double)]) -> (intercept: Double, slope: Double) {
    guard xy.count >= 2 else { return (xy.first?.1 ?? 0, 1.0 / 48000.0) }
    let x0 = xy[0].0
    let y0 = xy[0].1
    var sx = 0.0
    var sy = 0.0
    for (x, y) in xy {
      sx += x - x0
      sy += y - y0
    }
    let mx = sx / Double(xy.count)
    let my = sy / Double(xy.count)
    var xx = 0.0
    var xySum = 0.0
    for (x, y) in xy {
      let dx = (x - x0) - mx
      xx += dx * dx
      xySum += dx * ((y - y0) - my)
    }
    let slope = xx > 0 ? xySum / xx : 0
    let intercept = (y0 + my) - slope * (x0 + mx)
    return (intercept, slope)
  }
}
