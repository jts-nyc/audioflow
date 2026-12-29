import Darwin
import Foundation
import Ring
import os

/// Incremental, lock-protected cache for `Takes/<UUID>/session.json`.
/// Avoids re-reading and re-decoding unchanged historical sessions on every UI poll tick.
final class SessionCache: @unchecked Sendable {
  static let shared = SessionCache()

  private struct Entry {
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: off_t
    let job: Job
  }

  private struct State {
    var entries: [String: Entry] = [:]
    var decodeCount: Int = 0
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  var decodeCount: Int {
    state.withLock { $0.decodeCount }
  }

  func reset() {
    state.withLock {
      $0.entries.removeAll()
      $0.decodeCount = 0
    }
  }

  private static func readNoFollow(_ url: URL) throws -> (Data, stat) {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Failure("Unknown session.") }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 16 * 1024 * 1024
    else {
      throw Failure("Invalid session metadata.")
    }
    var data = Data()
    data.reserveCapacity(Int(info.st_size))
    var buf = [UInt8](repeating: 0, count: 16384)
    while true {
      let n = read(fd, &buf, buf.count)
      if n > 0 {
        data.append(buf, count: n)
      } else if n == 0 {
        break
      } else if errno == EINTR {
        continue
      } else {
        throw Failure("Failed reading session metadata.")
      }
    }
    return (data, info)
  }

  private static func applyLiveness(_ job: inout Job) {
    if job.unclaimed {
      job.phase = .failed
      job.error = "Audioflow did not start. Try again."
    }
    if job.active, let pid = job.worker, let birth = job.workerBirth, af_birth(pid) != birth {
      job.phase = .failed
      job.error = "Worker exited unexpectedly. Check the session folder for partial audio."
    }
  }

  func record(_ job: Job, at url: URL) {
    var info = stat()
    guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return }
    let entry = Entry(
      mtimeSec: info.st_mtimespec.tv_sec,
      mtimeNsec: info.st_mtimespec.tv_nsec,
      size: info.st_size,
      job: job)
    state.withLock { $0.entries[url.path] = entry }
  }

  func load(_ id: String, root: URL) throws -> Job {
    guard let uuid = UUID(uuidString: id) else { throw Failure("Expected a session UUID.") }
    let url = root.appendingPathComponent(uuid.uuidString).appendingPathComponent("session.json")
    let (data, info) = try Self.readNoFollow(url)
    guard var job = try? JSONDecoder().decode(Job.self, from: data), job.id == uuid else {
      throw Failure("Unknown session.")
    }
    Self.applyLiveness(&job)
    let entry = Entry(
      mtimeSec: info.st_mtimespec.tv_sec,
      mtimeNsec: info.st_mtimespec.tv_nsec,
      size: info.st_size,
      job: job)
    state.withLock {
      $0.decodeCount += 1
      $0.entries[url.path] = entry
    }
    return job
  }

  func history(root: URL) throws -> [Job] {
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
    var seenPaths = Set<String>()
    var jobs = [Job]()
    jobs.reserveCapacity(names.count)

    for name in names {
      guard let uuid = UUID(uuidString: name) else { continue }
      let url = root.appendingPathComponent(uuid.uuidString).appendingPathComponent("session.json")
      let path = url.path
      var info = stat()
      guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
      seenPaths.insert(path)

      if let cached = state.withLock({ $0.entries[path] }),
        !cached.job.active,
        cached.mtimeSec == info.st_mtimespec.tv_sec,
        cached.mtimeNsec == info.st_mtimespec.tv_nsec,
        cached.size == info.st_size
      {
        jobs.append(cached.job)
        continue
      }

      if let loaded = try? load(uuid.uuidString, root: root) {
        jobs.append(loaded)
      }
    }

    let rootPrefix = root.path + "/"
    let observedPaths = seenPaths
    state.withLock { s in
      for key in Array(s.entries.keys)
      where key.hasPrefix(rootPrefix) && !observedPaths.contains(key) {
        s.entries.removeValue(forKey: key)
      }
    }
    return jobs.sorted { ($0.began ?? .distantPast) > ($1.began ?? .distantPast) }
  }

  func activeJobs(root: URL) throws -> [Job] {
    try history(root: root).filter(\.active)
  }
}

// ============================================================================
// Authenticated Owner-Only Unix Domain Socket Control Channel
// ============================================================================

struct ControlRequest: Codable {
  let verb: String
  var targets: [Target] = []
  var fromAgent: Bool = false
}

struct ControlResponse: Codable {
  var job: Job?
  var savedID: UUID?
  var error: String?
  var incompatibleRoute: Bool?
}

enum SessionIPC {
  private static let maxMessageBytes = 16 * 1024

  /// Returns an owner-only socket path guaranteed < 104 bytes (`sockaddr_un.sun_path` limit)
  /// inside macOS's per-user `DARWIN_USER_TEMP_DIR`.
  static func socketDirectory() throws -> URL {
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    let len = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
    let base: URL
    if len > 0 && len < buf.count {
      base = URL(fileURLWithPath: String(cString: buf), isDirectory: true)
    } else {
      base = FileManager.default.temporaryDirectory
    }
    let dir = base.appendingPathComponent("af", isDirectory: true)
    let fm = FileManager.default
    if !fm.fileExists(atPath: dir.path) {
      try fm.createDirectory(
        at: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    }
    var info = stat()
    guard lstat(dir.path, &info) == 0,
      (info.st_mode & S_IFMT) == S_IFDIR,
      info.st_uid == getuid()
    else {
      throw Failure("Unsafe Audioflow control socket directory.")
    }
    _ = chmod(dir.path, 0o700)
    return dir
  }

  static func socketPath(for id: UUID) throws -> String {
    let hex = id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let path = try socketDirectory().appendingPathComponent(hex + ".s").path
    guard path.utf8.count < 103 else {
      throw Failure("Control socket path exceeds macOS sun_path limit.")
    }
    return path
  }

  private static func makeAddress(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < cap else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.initializeMemory(as: UInt8.self, repeating: 0)
      for i in bytes.indices { raw[i] = bytes[i] }
    }
    return addr
  }

  static func readBoundedLine(fd: Int32, timeoutSeconds: Double) -> Data? {
    let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while data.count < maxMessageBytes {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      let ms = Int32(max(0, remaining * 1000))
      if ms == 0 { return nil }
      var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&pfd, 1, ms)
      if ready < 0 && errno == EINTR { continue }
      guard ready > 0 else { return nil }
      let n = read(fd, &buf, min(buf.count, maxMessageBytes - data.count))
      if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
      if n <= 0 { break }
      data.append(buf, count: n)
      if let nl = data.firstIndex(of: 10) {
        return Data(data[..<nl])
      }
    }
    return data.isEmpty ? nil : data
  }

  @discardableResult
  static func writeAll(fd: Int32, data: Data, timeoutSeconds: Double) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
    return data.withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return true }
      var sent = 0
      while sent < data.count {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        let ms = Int32(max(0, remaining * 1000))
        if ms == 0 { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, ms)
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0 else { return false }
        let n = write(fd, base.advanced(by: sent), data.count - sent)
        if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        guard n > 0 else { return false }
        sent += n
      }
      return true
    }
  }

  /// Sends a control command over the session's Unix domain socket.
  /// Returns `nil` ONLY if the socket does not yet exist (e.g. worker still in startup modal),
  /// allowing a clean fallback; throws on protocol/timeout errors once connected.
  static func send(
    to id: UUID,
    request: ControlRequest,
    timeoutSeconds: Double = 6.0
  ) throws -> ControlResponse? {
    let path = try socketPath(for: id)
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid() else {
      throw Failure("Control socket failed ownership verification.")
    }
    guard var addr = makeAddress(path) else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }

    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

    let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connected == 0 else { return nil }

    var payload = try JSONEncoder().encode(request)
    payload.append(10)
    guard writeAll(fd: fd, data: payload, timeoutSeconds: 2.0) else {
      throw Failure("Control request timed out while sending.")
    }
    guard let replyData = readBoundedLine(fd: fd, timeoutSeconds: timeoutSeconds) else {
      throw Failure("Control request timed out waiting for worker response.")
    }
    return try JSONDecoder().decode(ControlResponse.self, from: replyData)
  }

  final class ControlServer {
    private let path: String
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?

    init(id: UUID, queue: DispatchQueue = .main, handler: @escaping (ControlRequest) -> ControlResponse)
      throws
    {
      path = try SessionIPC.socketPath(for: id)
      _ = unlink(path)
      guard var addr = SessionIPC.makeAddress(path) else {
        throw Failure("Cannot construct control socket address.")
      }
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { throw Failure("Cannot create control socket.") }
      _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
      _ = fcntl(fd, F_SETFL, O_NONBLOCK)

      let bound = withUnsafePointer(to: &addr) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
          bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard bound == 0 else {
        Darwin.close(fd)
        throw Failure("Cannot bind control socket.")
      }
      _ = chmod(path, 0o600)
      guard listen(fd, 8) == 0 else {
        Darwin.close(fd)
        _ = unlink(path)
        throw Failure("Cannot listen on control socket.")
      }
      listenFD = fd

      let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
      readSource.setEventHandler { [weak self] in
        self?.acceptPending(handler: handler)
      }
      readSource.setCancelHandler {
        Darwin.close(fd)
      }
      source = readSource
      readSource.resume()
    }

    private func acceptPending(handler: (ControlRequest) -> ControlResponse) {
      while true {
        let client = accept(listenFD, nil, nil)
        if client < 0 {
          if errno == EINTR { continue }
          break
        }
        defer { Darwin.close(client) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(
          client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)

        // Authenticate peer effective UID via kernel socket credentials.
        var euid: uid_t = uid_t.max
        var egid: gid_t = gid_t.max
        guard getpeereid(client, &euid, &egid) == 0, euid == getuid() else { continue }

        let response: ControlResponse
        if let line = SessionIPC.readBoundedLine(fd: client, timeoutSeconds: 1.0),
          let req = try? JSONDecoder().decode(ControlRequest.self, from: line)
        {
          response = handler(req)
        } else {
          response = ControlResponse(error: "Malformed control request.")
        }
        if var bytes = try? JSONEncoder().encode(response) {
          bytes.append(10)
          _ = SessionIPC.writeAll(fd: client, data: bytes, timeoutSeconds: 1.0)
        }
      }
    }

    func close() {
      if let s = source {
        s.cancel()
        source = nil
        listenFD = -1
      } else if listenFD >= 0 {
        Darwin.close(listenFD)
        listenFD = -1
      }
      _ = unlink(path)
    }

    deinit {
      close()
    }
  }
}
