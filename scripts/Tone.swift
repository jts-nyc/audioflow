// A quiet test generator for the opt-in hardware smoke test.
import AVFoundation
import CoreAudio
import Foundation

// Optional extra guard for unattended local test runs. Never change volume.
func verifyMute() {
  if ProcessInfo.processInfo.environment["AUDIOFLOW_TEST_REQUIRE_MUTE"] != "1" { return }
  for key in [
    kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice,
  ] {
    var lookup = AudioObjectPropertyAddress(
      mSelector: key, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var status = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var device: UInt32 = 0
    var muted: UInt32 = 0
    var size: UInt32 = 4
    if AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &lookup, 0, nil, &size, &device) != 0
      || AudioObjectGetPropertyData(device, &status, 0, nil, &size, &muted) != 0 || muted != 1
    {
      exit(2)
    }
  }
}
verifyMute()

let bursts = CommandLine.arguments[1] == "bursts"
let hz = bursts ? 0 : Double(CommandLine.arguments[1])!
let engine = AVAudioEngine()
let player = AVAudioPlayerNode()
let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
let tone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
tone.frameLength = tone.frameCapacity
for index in 0..<48000 {
  let sample = Float(0.001 * sin(2 * Double.pi * hz * Double(index) / 48000))
  tone.floatChannelData![0][index] = sample
  tone.floatChannelData![1][index] = sample / 2
}
if bursts {
  var seed: UInt32 = 123
  for hit in 0..<5 {
    for frame in 0..<3000 {
      seed = 1_664_525 &* seed &+ 1_013_904_223
      let i = hit * 9600 + 1800 + frame
      let v = Float(
        0.0005 * Double(Int32(bitPattern: seed)) / 2147483648.0 * exp(-Double(frame) / 500))
      tone.floatChannelData![0][i] = v
      tone.floatChannelData![1][i + 24] = -v / 2
    }
  }
}
engine.attach(player)
engine.connect(player, to: engine.mainMixerNode, format: format)
try engine.start()
player.scheduleBuffer(tone, at: nil, options: .loops)
player.play()
let end = Date(timeIntervalSinceNow: 30)
while end.timeIntervalSinceNow > 0 {
  verifyMute()
  Thread.sleep(forTimeInterval: 0.05)
}
