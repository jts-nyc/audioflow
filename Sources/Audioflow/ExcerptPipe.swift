import Darwin
import Foundation

/// Session times are counted from capture start, not the time a permission dialog opened.
struct RecallWindow: Codable {
  var token = UUID()
  var seconds: Double
  var ago: Double?
  var sessionStart: Double?
  var track: Int?
  var channel: Int?
  var mix: Bool = false

  func validate() throws {
    guard (0.1...15).contains(seconds), (0...600).contains(ago ?? 0),
      (0...7201).contains(sessionStart ?? 0), sessionStart == nil || ago == nil,
      (1...5).contains(track ?? 1), (1...8).contains(channel ?? 1),
      !mix || (track == nil && channel == nil)
    else { throw Failure("Invalid excerpt. Use ago or sessionStart, and either mix or a track.") }
  }

  func select(_ inputs: [TrackInput], origin: UInt64) throws -> [Snapshot] {
    try validate()
    if mix { return try inputs.map { try $0.snapshot(start: origin) } }
    guard track != nil || inputs.count == 1 else {
      throw Failure("Choose a one-based track or explicitly request mix for all armed sources.")
    }
    let i = (track ?? 1) - 1
    guard inputs.indices.contains(i) else { throw Failure("No such armed track.") }
    return [try inputs[i].snapshot(start: origin)]
  }

  func render(_ snapshots: [Snapshot]) throws -> Clip {
    try validate()
    guard let end = snapshots.map(\.end).min() else { throw Failure("No frames buffered yet.") }
    let start = sessionStart ?? (end - (ago ?? 0) - seconds)
    let clips = try snapshots.map {
      try $0.excerpt(start: start, seconds: seconds, channel: channel)
    }
    return mix ? try Clip.mix(clips) : clips[0]
  }
}

/// Bounded, local IPC for memory-only excerpts. No audio bytes go into the
/// request file. A new FIFO with owner-only permissions is used for each reply.
enum ExcerptPipe {
  private static let maximum = 15 * 192000 * 2 * MemoryLayout<Float>.size + 4096
  private struct Header: Codable {
    var rate: Int = 0
    var channels: Int = 0
    var start: Double = 0
    var drops: UInt64 = 0
    var error: String?
  }

  static func encode(_ result: Result<Clip, Error>) throws -> Data {
    var header = Header()
    var pcm = [Float]()
    switch result {
    case .success(let c):
      header = Header(rate: c.rate, channels: c.channels, start: c.start, drops: c.drops)
      pcm = c.samples
    case .failure(let error): header.error = error.localizedDescription
    }
    var body = try JSONEncoder().encode(header)
    body.append(10)
    pcm.withUnsafeBytes { body.append(contentsOf: $0) }
    return body
  }

  static func decode(_ data: Data) throws -> Clip {
    guard data.count <= maximum, let split = data.firstIndex(of: 10), split < 4096 else {
      throw Failure("Missing or invalid excerpt from worker.")
    }
    let header = try JSONDecoder().decode(Header.self, from: data[..<split])
    if let problem = header.error { throw Failure(problem) }
    let bytes = data.count - split - 1
    guard bytes % 4 == 0 else { throw Failure("Incomplete excerpt.") }
    var samples = [Float](repeating: 0, count: bytes / 4)
    _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0, from: split + 1..<data.count) }
    return try Clip(
      rate: header.rate, channels: header.channels, start: header.start, drops: header.drops,
      samples: samples)
  }

  private static func fifo(_ job: Job, _ token: UUID) -> String {
    job.folder.appendingPathComponent("preview-" + token.uuidString).path
  }

  static func request(job: Job, window: RecallWindow) throws -> Clip {
    try window.validate()
    guard job.visibleToAgents, job.phase == .live, job.bufferSeconds > 0,
      job.listening != true, !job.routing
    else { throw Failure("Select a live, agent-visible rolling buffer.") }
    guard window.seconds + (window.ago ?? 0) <= Double(job.bufferSeconds) else {
      throw Failure("Requested interval exceeds the configured buffer.")
    }
    let path = fifo(job, window.token)
    let lock = open(
      job.folder.appendingPathComponent("preview.lock").path,
      O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard lock >= 0 else { throw Failure("Cannot open the excerpt lock.") }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
      throw Failure("Another excerpt is being prepared.")
    }
    guard mkfifo(path, 0o600) == 0 else { throw Failure("Cannot create a private audio pipe.") }
    defer { unlink(path) }
    let fd = open(path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Failure("Cannot open the private audio pipe.") }
    defer { close(fd) }
    let file = job.folder.appendingPathComponent("preview-request")
    try JSONEncoder().encode(window).write(to: file, options: .atomic)
    defer { unlink(file.path) }
    let deadline = ProcessInfo.processInfo.systemUptime + 8
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    var target = 4
    while data.count < target {
      var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ms = Int32(max(0, (deadline - ProcessInfo.processInfo.systemUptime) * 1000))
      guard ms > 0, poll(&pfd, 1, ms) > 0 else {
        throw Failure("Excerpt timed out. Check session status and worker version.")
      }
      let n = read(fd, &buffer, min(target - data.count, buffer.count))
      guard n > 0 else { throw Failure("Excerpt pipe closed.") }
      data.append(contentsOf: buffer.prefix(n))
      if data.count == 4 {
        let size = data.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        guard size > 0, size <= maximum else { throw Failure("Invalid excerpt length.") }
        target = size + 4
      }
    }
    return try decode(Data(data.dropFirst(4)))
  }

  static func respond(job: Job, token: UUID, result: Result<Clip, Error>) {
    let fd = open(fifo(job, token), O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFIFO, info.st_uid == getuid(),
      fcntl(fd, F_SETNOSIGPIPE, 1) == 0, let body = try? encode(result), body.count <= maximum
    else { return }
    var length = UInt32(body.count)
    guard write(fd, &length, 4) == 4 else { return }
    let deadline = ProcessInfo.processInfo.systemUptime + 6
    body.withUnsafeBytes { raw in
      guard let address = raw.baseAddress else { return }
      var sent = 0
      while sent < body.count && ProcessInfo.processInfo.systemUptime < deadline {
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, 500) > 0 else { return }
        let n = write(fd, address.advanced(by: sent), min(32768, body.count - sent))
        if n < 0 && errno == EAGAIN { continue }
        guard n > 0 else { return }
        sent += n
      }
    }
  }
}
