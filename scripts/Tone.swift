// A quiet test generator for the opt-in hardware smoke test.
import AVFoundation
import Foundation

let hz = Double(CommandLine.arguments[1])!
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
engine.attach(player)
engine.connect(player, to: engine.mainMixerNode, format: format)
try engine.start()
player.scheduleBuffer(tone, at: nil, options: .loops)
player.play()
Thread.sleep(forTimeInterval: 30)
