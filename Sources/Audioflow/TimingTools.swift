import Foundation

/// Pairwise analysis is limited to declared channels of one shared, finished
/// take. Raw file paths, profile imports and stereo beds are local GUI/CLI only.
enum TimingTools {
  static func call(_ name: String, _ args: JSON) throws -> JSON {
    let preview = name == "audioflow_phase_preview"
    if preview { try Listening.authorize(Listening.enabled) }
    let job = try Listening.visible(args)
    guard job.phase == .finished, !job.routing, !job.tracks.isEmpty else {
      throw Failure("Choose a finished, shared recording.")
    }
    let folder = try job.checkedMediaFolder()
    let start = args["start"] as? Double ?? 0
    let length = (args["seconds"] as! NSNumber).doubleValue
    let trackA = (args["referenceTrack"] as! Int) - 1
    let trackB = (args["targetTrack"] as! Int) - 1
    let channelA = args["referenceChannel"] as! Int
    let channelB = args["targetChannel"] as! Int
    guard job.tracks.indices.contains(trackA), job.tracks.indices.contains(trackB),
      trackA != trackB || channelA != channelB
    else { throw Failure("Select two distinct channels in this take.") }
    let a = job.tracks[trackA]
    let b = job.tracks[trackB]
    guard a.report.sampleRate == b.report.sampleRate, a.file.hasSuffix(".wav"),
      b.file.hasSuffix(".wav"),
      a.report.droppedFrames == 0, b.report.droppedFrames == 0,
      [a, b].allSatisfy({
        ($0.timing?.sampleGaps ?? 0) == 0 && ($0.timing?.sampleOverlaps ?? 0) == 0
      })
    else {
      throw Failure("Use intact WAV tracks at the same rate without dropped or repeated frames.")
    }
    if trackA != trackB {
      guard a.timing?.onSharedTimeline == true, b.timing?.onSharedTimeline == true,
        a.timing?.warning == nil, b.timing?.warning == nil
      else {
        throw Failure(
          "Separate tracks need verified shared sample counters. Calibrate independent paths locally first."
        )
      }
    }
    let common = max(a.offset, b.offset) + start
    func read(_ track: Track, _ channel: Int) throws -> Signal {
      let clip = try Clip.read(
        track: track, folder: folder, start: max(0, common - track.offset), seconds: length,
        channel: channel)
      return try Signal(clip.samples, rate: clip.rate)
    }
    let reference = try read(a, channelA)
    let target = try read(b, channelB)
    let range = (args["rangeMS"] as? NSNumber)?.doubleValue
    var metadata: JSON = ["source": args, "sessionStart": common]
    if name == "audioflow_calibrate" {
      let result = try Calibration.measure(reference, target, rangeMS: range ?? 250)
      metadata["calibration"] = try json(result)
    } else {
      guard let mode = SoundcheckMode(rawValue: args["mode"] as? String ?? "drums") else {
        throw Failure("Choose a soundcheck mode.")
      }
      let preserve = args["preserveTarget"] as? Bool == true || MicRole.protected(b.file)
      let study = try Soundcheck(reference, target, mode: mode, protected: preserve, rangeMS: range)
      metadata["soundcheck"] = try json(study.report)
      if preview {
        let clips = try study.clips(args["choice"] as! Int, stereo: args["stereo"] as? Bool == true)
        metadata["layout"] = clips[0].channels == 2 ? "Reference left, target right" : "Mono sum"
        return try Listening.response(clips, metadata: metadata, allowNull: true)
      }
    }
    return ["content": [["type": "text", "text": try string(metadata)]], "isError": false]
  }
}
