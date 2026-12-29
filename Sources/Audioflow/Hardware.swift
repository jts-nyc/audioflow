import AppKit
import CoreAudio
import Foundation
import Ring

struct Device: Encodable {
  var uid: String = ""
  enum CodingKeys: String, CodingKey {
    case name, inputChannels, outputChannels, sampleRateHz, isAlive, isDefaultInput, isDefaultOutput
  }
  let name: String
  let inputChannels: Int?
  let outputChannels: Int?
  let sampleRateHz: Double?
  let isAlive: Bool?
  let isDefaultInput: Bool
  let isDefaultOutput: Bool

  // These counts describe the device from the perspective of a client application.
  static func list() throws -> [Device] {
    let system = AudioHardwareSystem.shared
    let input = try? system.defaultInputDevice?.id
    let output = try? system.defaultOutputDevice?.id
    return try system.devices.map { device in
      Device(
        uid: (try? device.uid) ?? "", name: (try? device.name) ?? "(unavailable)",
        inputChannels: try? channels(device.inputStreamConfiguration),
        outputChannels: try? channels(device.outputStreamConfiguration),
        sampleRateHz: try? device.nominalSampleRate,
        isAlive: try? device.isAlive,
        isDefaultInput: input == device.id, isDefaultOutput: output == device.id)
    }.sorted { $0.name < $1.name }
  }

  private static func channels(_ buffers: [AudioBuffer]) -> Int {
    buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
  }
}

struct Source: Encodable {
  let pid: Int32
  let name: String?
  let bundleID: String?
  let outputActive: Bool

  static func list() throws -> [Source] {
    try AudioHardwareSystem.shared.processes.compactMap { process -> Source? in
      // A helper can exit between enumeration and the property reads.
      guard let pid = try? process.pid, pid > 0,
        let active = try? process.isRunningOutput
      else { return nil }
      return Source(
        pid: pid, name: NSRunningApplication(processIdentifier: pid)?.localizedName,
        bundleID: try? process.bundleID, outputActive: active)
    }.sorted { $0.pid < $1.pid }
  }
}

struct Failure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

func checkHAL(_ result: OSStatus, _ operation: String) throws {
  guard result == noErr else { throw Failure("\(operation) failed (Core Audio \(result))") }
}

struct Target: Codable, Equatable {
  let pid: Int32
  let birth: UInt64
  let bundle: String?

  static func resolve(_ pid: Int32) throws -> Target {
    let birth = af_birth(pid)
    guard birth != 0 else { throw Failure("PID \(pid) is unavailable. Refresh sources.") }
    let client = try Self.client(pid)
    return Target(pid: pid, birth: birth, bundle: try? client.bundleID)
  }

  private static func client(_ pid: Int32) throws -> AudioHardwareProcess {
    let matches = try AudioHardwareSystem.shared.processes.filter { (try? $0.pid) == pid }
    guard pid > 0, matches.count == 1, let process = matches.first else {
      throw Failure(
        "PID \(pid) has no unique Core Audio client. Start playback and refresh sources.")
    }
    return process
  }

  @discardableResult func verify() throws -> AudioObjectID {
    let client = try Self.client(pid)
    guard birth != 0, af_birth(pid) == birth, (try? client.bundleID) == bundle else {
      throw Failure("Source changed. Refresh sources.")
    }
    return client.id
  }
}

struct IncompatibleRouteChange: LocalizedError {
  var errorDescription: String? {
    "The new apps use a different output. The existing route is still active. Restart it to follow the new output."
  }
}

final class Tap {
  static let routeName = "Audioflow Input"
  static let routeUID = "io.github.jts-nyc.Audioflow.Input"
  private let system = AudioHardwareSystem.shared
  private var taps = [AudioHardwareTap]()
  private(set) var sourceDevice: AudioDeviceID?
  private var sourceProcesses = [AudioObjectID]()

  // Ask for *outputs* only. The unscoped list may also contain microphones.
  private static func outputs(_ client: AudioObjectID) throws -> [AudioDeviceID] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioProcessPropertyDevices,
      mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    try checkHAL(
      AudioObjectGetPropertyDataSize(client, &address, 0, nil, &size), "Find app outputs")
    guard size > 0 else { return [] }
    var result = [AudioDeviceID](
      repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.stride)
    try checkHAL(
      AudioObjectGetPropertyData(client, &address, 0, nil, &size, &result), "Read app outputs")
    return Array(result.prefix(Int(size) / MemoryLayout<AudioDeviceID>.stride))
  }

  private static func stereoOutput(_ client: AudioObjectID) throws -> AudioHardwareDevice? {
    let ids = try outputs(client)
    guard ids.count == 1 else { return nil }
    let hardware = AudioHardwareDevice(id: ids[0])
    let streams = try hardware.streams.filter { try $0.direction == .output }
    guard try hardware.isAlive, streams.count == 1,
      try streams[0].virtualFormat.mChannelsPerFrame == 2
    else { return nil }
    return hardware
  }

  func checkSourceClock() throws {
    guard let sourceDevice else { return }
    for sourceProcess in sourceProcesses {
      let ids = try Self.outputs(sourceProcess)
      if !ids.isEmpty && ids != [sourceDevice] {
        throw Failure(
          "An app changed its output. The session stopped to protect track timing. Start again on the new output."
        )
      }
    }
  }
  private(set) var requestedBufferFrames: Int?
  private(set) var negotiatedBufferFrames: Int?
  private(set) var sourceBufferFramesBefore: Int?
  private(set) var sourceBufferFramesAfter: Int?
  private var aggregate: AudioHardwareAggregateDevice?
  var device: AudioHardwareDevice { aggregate! }

  private static func readBufferFrames(_ id: AudioDeviceID) -> Int? {
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyBufferFrameSize,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, value > 0
    else { return nil }
    return Int(value)
  }

  private static func bufferRange(_ id: AudioDeviceID) -> ClosedRange<Int>? {
    var range = AudioValueRange()
    var size = UInt32(MemoryLayout<AudioValueRange>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyBufferFrameSizeRange,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &range) == noErr,
      range.mMinimum.isFinite, range.mMaximum.isFinite,
      range.mMinimum >= 1, range.mMaximum >= range.mMinimum
    else { return nil }
    return Int(ceil(range.mMinimum))...Int(floor(range.mMaximum))
  }

  /// Never touches physical hardware devices. Only requests a smaller I/O
  /// quantum on Audioflow's own virtual aggregate device when explicitly asked.
  private func negotiateBuffer(_ target: Int, on aggregateID: AudioDeviceID) {
    requestedBufferFrames = target
    sourceBufferFramesBefore = sourceDevice.flatMap(Self.readBufferFrames)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyBufferFrameSize,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var settable: DarwinBoolean = false
    if AudioObjectIsPropertySettable(aggregateID, &address, &settable) == noErr,
      settable.boolValue
    {
      let clamped: Int
      if let range = Self.bufferRange(aggregateID) {
        clamped = min(max(target, range.lowerBound), range.upperBound)
      } else {
        clamped = target
      }
      var frames = UInt32(clamped)
      _ = AudioObjectSetPropertyData(
        aggregateID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
      // Wait briefly for Core Audio's asynchronous property propagation.
      for _ in 0..<20 {
        if let observed = Self.readBufferFrames(aggregateID), observed == clamped {
          negotiatedBufferFrames = observed
          sourceBufferFramesAfter = sourceDevice.flatMap(Self.readBufferFrames)
          return
        }
        Thread.sleep(forTimeInterval: 0.01)
      }
    }
    negotiatedBufferFrames = Self.readBufferFrames(aggregateID)
    sourceBufferFramesAfter = sourceDevice.flatMap(Self.readBufferFrames)
  }

  init(
    targets: [Target], publish: Bool, id: String, plan: RoutePlan? = nil,
    hardware: InputSpec? = nil, followOutputClock: Bool = false, split: Bool = false,
    ioFrames: Int? = nil
  ) throws {
    guard !targets.isEmpty || hardware != nil else { throw Failure("Choose at least one source.") }
    let ids = try targets.map { try $0.verify() }
    let name = publish ? (plan?.name ?? Self.routeName) : "Audioflow \(id)"
    let uid = publish ? (plan?.uid ?? Self.routeUID) : "audioflow.\(id).\(UUID().uuidString)"
    if publish,
      try system.devices.contains(where: { (try? $0.uid) == uid || (try? $0.name) == name })
    {
      throw Failure("\(name) is already in use. Stop it or choose a different name.")
    }
    do {
      let groups = (plan?.split ?? split) ? ids.map { [$0] } : (ids.isEmpty ? [] : [ids])
      var pinnedUID: String?
      if publish || followOutputClock, hardware == nil, let first = ids.first,
        let output = try? Self.stereoOutput(first),
        ids.dropFirst().allSatisfy({ (try? Self.stereoOutput($0)?.id) == output.id }),
        let uid = try? output.uid
      {
        pinnedUID = uid
        sourceDevice = output.id
        sourceProcesses = ids
      }
      for group in groups {
        let description: CATapDescription
        if let uid = pinnedUID {
          // A separate one-tap aggregate per app keeps the original stream
          // format and timing. A shared aggregate can disguise per-tap skew.
          description = CATapDescription(processes: group, deviceUID: uid, stream: 0)
        } else {
          description = CATapDescription(stereoMixdownOfProcesses: group)
        }
        description.name = name
        description.isPrivate = !publish
        description.muteBehavior = .unmuted
        guard let made = try system.makeProcessTap(description: description) else {
          throw Failure("Could not create the app audio tap.")
        }
        taps.append(made)
      }
      var settings: [String: Any] = [
        kAudioAggregateDeviceNameKey: name,
        kAudioAggregateDeviceUIDKey: uid,
        kAudioAggregateDeviceIsPrivateKey: !publish,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceTapListKey: try taps.map { tap -> [String: Any] in
          // All pinned taps observe the very same hardware stream. An
          // independent drift corrector on each additional pair can shift it.
          [kAudioSubTapUIDKey: try tap.uid, kAudioSubTapDriftCompensationKey: pinnedUID == nil]
        },
      ]
      var expected = groups.count * 2
      if let hardware {
        let device = try hardware.pinnedDevice()
        let count = try device.inputStreamConfiguration.reduce(0) { $0 + Int($1.mNumberChannels) }
        guard count > 0, hardware.channels == Array(1...count) else {
          throw Failure("Routing requires all input channels of the selected device.")
        }
        expected += count
        settings[kAudioAggregateDeviceMainSubDeviceKey] = hardware.uid
        settings[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: hardware.uid]]
      }
      guard let created = try system.makeAggregateDevice(description: settings) else {
        throw Failure("Could not create a Core Audio input.")
      }
      aggregate = created
      for _ in 0..<40 {
        if (try? created.inputStreamConfiguration.reduce(0, { $0 + Int($1.mNumberChannels) }))
          == expected
        {
          if let ioFrames = ioFrames ?? plan?.ioFrames {
            negotiateBuffer(ioFrames, on: created.id)
          }
          return
        }
        Thread.sleep(forTimeInterval: 0.05)
      }
      throw Failure("The new input did not expose the requested channels. Check audio permissions.")
    } catch {
      try? close()
      throw error
    }
  }

  func change(to targets: [Target]) throws {
    guard taps.count == 1, let tap = taps.first, !targets.isEmpty else {
      throw Failure("No live tap or selected apps.")
    }
    let ids = try targets.map { try $0.verify() }
    if let sourceDevice, !ids.allSatisfy({ (try? Self.stereoOutput($0)?.id) == sourceDevice }) {
      throw IncompatibleRouteChange()
    }
    let description = try tap.description
    description.processes = ids
    try tap.setDescription(description)
    guard Set(try tap.description.processes) == Set(ids) else {
      throw Failure("Core Audio did not confirm the new sources.")
    }
    sourceProcesses = ids
  }

  func close() throws {
    if let aggregate {
      try system.destroyAggregateDevice(aggregate)
      self.aggregate = nil
    }
    while let tap = taps.last {
      try system.destroyProcessTap(tap)
      taps.removeLast()
    }
  }
  deinit { try? close() }
}

struct InputSpec: Codable {
  let uid: String
  let name: String
  let channels: [Int]

  static func select(name: String?, channels: [Int], uid: String? = nil) throws -> InputSpec {
    let system = AudioHardwareSystem.shared
    let device: AudioHardwareDevice
    if let uid {
      guard !uid.isEmpty, let selected = try system.device(forUID: uid), try selected.isAlive else {
        throw Failure("The selected input is no longer connected.")
      }
      device = selected
    } else if let name {
      let matches = try system.devices.filter { (try? $0.name) == name }
      guard matches.count == 1 else { throw Failure("Expected one exact input device name.") }
      device = matches[0]
    } else {
      guard let mic = try system.defaultInputDevice else {
        throw Failure("No default input available.")
      }
      device = mic
    }
    let count = try device.inputStreamConfiguration.reduce(0) { $0 + Int($1.mNumberChannels) }
    guard count > 0 else { throw Failure("Device has no input channels.") }
    return try InputSpec(
      uid: device.uid, name: device.name,
      channels: channelSelection(channels, available: count))
  }

  static func channelSelection(_ channels: [Int], available: Int) throws -> [Int] {
    guard available > 0, !channels.isEmpty || available <= 2 else {
      throw Failure("For multi-input devices select channels explicitly with --channel.")
    }
    let selected = channels.isEmpty ? Array(1...available) : channels
    guard selected.count <= 8, Set(selected).count == selected.count,
      selected.allSatisfy({ $0 > 0 && $0 <= available })
    else {
      throw Failure("Choose up to eight distinct input channels within the device range.")
    }
    return selected
  }

  func pinnedDevice() throws -> AudioHardwareDevice {
    guard
      let device = try AudioHardwareSystem.shared.devices.first(where: { (try? $0.uid) == uid }),
      try device.isAlive
    else { throw Failure("The selected input disconnected.") }
    return device
  }
}
