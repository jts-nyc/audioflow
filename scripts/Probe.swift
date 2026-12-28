// A separate process verifies only the temporary public virtual input.
// This is an integration probe, not a production real-time callback.
import CoreAudio
import Foundation

final class Samples: @unchecked Sendable {
  var frames: [Float] = []
  let lock = NSLock()
  func append(_ list: AudioBufferList) {
    let b = list.mBuffers
    guard let raw = b.mData, b.mNumberChannels > 0 else { return }
    let p = raw.assumingMemoryBound(to: Float.self)
    lock.lock()
    defer { lock.unlock() }
    if frames.count > 1_000_000 { return }
    for i in stride(from: 0, to: Int(b.mDataByteSize) / 4, by: Int(b.mNumberChannels)) {
      frames.append(p[i])
    }
  }
  func take() -> [Float] {
    lock.lock()
    defer { lock.unlock() }
    let data = frames
    frames = []
    return data
  }
}

func measure(_ data: [Float], rate: Double, frequency: Double) -> Double {
  let chunk = data.suffix(Int(rate * 0.4))
  var real = 0.0
  var imag = 0.0
  for (i, sample) in chunk.enumerated() {
    let angle = 2 * Double.pi * frequency * Double(i) / rate
    real += cos(angle) * Double(sample)
    imag += sin(angle) * Double(sample)
  }
  return 2 * hypot(real, imag) / Double(max(1, chunk.count))
}

@available(macOS 15, *)
func probe() throws {
  let devices = try AudioHardwareSystem.shared.devices
  guard let device = devices.first(where: { (try? $0.uid) == "io.github.jts-nyc.Audioflow.Input" }),
    try device.name == "Audioflow Input",
    try device.inputStreamConfiguration.reduce(0, { $0 + $1.mNumberChannels }) == 2
  else { exit(2) }
  let sampleRate = try device.nominalSampleRate
  var token: AudioDeviceIOProcID?
  let samples = Samples()
  let status = AudioDeviceCreateIOProcIDWithBlock(&token, device.id, nil) { _, input, _, _, _ in
    samples.append(input.pointee)
  }
  guard status == noErr, let token else { exit(3) }
  defer { AudioDeviceDestroyIOProcID(device.id, token) }
  guard AudioDeviceStart(device.id, token) == noErr else { exit(4) }
  defer { AudioDeviceStop(device.id, token) }
  for i in 0..<2 {
    _ = samples.take()
    Thread.sleep(forTimeInterval: 1.2)
    let data = samples.take()
    let values = [440.0, 910.0].map { measure(data, rate: sampleRate, frequency: $0) }
    print(values)
    fflush(stdout)
    if i == 0, readLine() == nil { return }
  }
}

if #available(macOS 15, *) { try probe() }
