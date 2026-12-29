import Foundation

/// Audio is returned as a separate MCP content block, never pasted into text.
enum Listening {
  static var enabled: Bool { UserDefaults.standard.bool(forKey: "agentAudioExcerpts") }

  private static let id: JSON = Option.id.schema
  private static let seconds: JSON = [
    "type": "number", "minimum": 0.1, "maximum": 15,
    "description": "Length of each excerpt, in seconds.",
  ]
  private static let track: JSON = [
    "type": "integer", "minimum": 1, "maximum": 5,
    "description":
      "One-based track. Apps are in requested order, then hardware. Required when ambiguous.",
  ]
  private static let channel: JSON = [
    "type": "integer", "minimum": 1, "maximum": 8,
    "description":
      "One-based channel inside the track, after input selection. Omit for mono/stereo.",
  ]
  private static let start: JSON = [
    "type": "number", "minimum": 0, "maximum": 7201,
    "description": "Offset in a saved track in seconds, default 0.",
  ]
  private static let ago: JSON = [
    "type": "number", "minimum": 0, "maximum": 600,
    "description":
      "Seconds before the latest buffered frame at which the requested clip ENDS. Default 0.",
  ]
  private static let sessionStart: JSON = [
    "type": "number", "minimum": 0, "maximum": 7201,
    "description":
      "Reuse a previous recall's sessionStart to audition the same interval. Excludes ago.",
  ]
  private static let mix: JSON = [
    "type": "boolean",
    "description":
      "Explicitly average every armed mono/stereo source into stereo. Excludes track and channel.",
  ]
  private static let reference: JSON = object(
    ["id": id, "track": track, "channel": channel, "start": start], ["id", "track"])
  private static func object(_ fields: JSON, _ required: [String]) -> JSON {
    ["type": "object", "properties": fields, "required": required, "additionalProperties": false]
  }
  private static func tool(
    _ name: String, _ description: String, _ fields: JSON, _ required: [String]
  ) -> JSON {
    [
      "name": "audioflow_" + name, "description": description,
      "inputSchema": object(fields, required),
      "annotations": [
        "readOnlyHint": ["inspect", "calibrate", "phase"].contains(name), "openWorldHint": false,
        "destructiveHint": false,
      ],
    ]
  }
  static let pairArguments: JSON = [
    "id": id, "referenceTrack": track, "referenceChannel": channel, "targetTrack": track,
    "targetChannel": channel,
    "seconds": seconds,
    "start": [
      "type": "number", "minimum": 0, "maximum": 7200,
      "description": "Seconds from the start of common recorded audio.",
    ] as JSON,
    "rangeMS": ["type": "number", "minimum": 0.2, "maximum": 500] as JSON,
  ]
  static let pairRequired = [
    "id", "referenceTrack", "referenceChannel", "targetTrack", "targetChannel", "seconds",
  ]
  static let phaseArguments: JSON = pairArguments.merging([
    "mode": ["type": "string", "enum": SoundcheckMode.allCases.map(\.rawValue)] as JSON,
    "preserveTarget": [
      "type": "boolean",
      "description": "Set true for room mics, overheads and any intentional stereo relationship.",
    ] as JSON,
    "rangeMS": ["type": "number", "minimum": 0.2, "maximum": 50] as JSON,
  ]) { _, new in new }
  static let tools: [JSON] = [
    tool(
      "calibrate",
      "Measure a known dry signal against its recorded return in one finished WAV take. Positive lag means the target is late. Metadata only.",
      pairArguments, pairRequired),
    tool(
      "phase",
      "Check repeated hits or related signals in one finished take. Returns polarity, timing choices, confidence and ambiguities without audio. Mark ambient or stereo targets preserveTarget.",
      phaseArguments, pairRequired),
    tool(
      "phase_preview",
      "On explicit request, share a short A/B of the original and an audition choice from audioflow_phase. Repeat the same parameters. Mono sum by default, stereo splits reference left and target right.",
      phaseArguments.merging([
        "choice": ["type": "integer", "minimum": 1, "maximum": 3] as JSON,
        "stereo": ["type": "boolean"] as JSON,
      ]) { old, _ in old }, pairRequired + ["choice"]),
    tool(
      "listen",
      "Share a new 1–15 second audio clip with the agent. Choose one app PID, mic:true, or one named input. Only on explicit request. No saved take.",
      [
        "pid": ["type": "integer", "minimum": 1, "maximum": Int(Int32.max)] as JSON,
        "mic": Option.mic.schema,
        "input": Option.input.schema,
        "channels": [
          "type": "array", "minItems": 1, "maxItems": 2, "uniqueItems": true,
          "items": ["type": "integer", "minimum": 1],
        ] as JSON,
        "seconds": ["type": "integer", "minimum": 1, "maximum": 15] as JSON,
      ], ["seconds"]),
    tool(
      "recall",
      "Share only the requested interval from an armed buffer. Leaves it running. Choose a track or explicitly request mix. No audio is saved.",
      [
        "id": id, "seconds": seconds, "ago": ago, "sessionStart": sessionStart, "track": track,
        "channel": channel, "mix": mix,
      ], ["id", "seconds"]),
    tool(
      "isolate",
      "Share one recorded source or channel from a finished take. Use the track index shown by status, not a file path.",
      ["id": id, "track": track, "start": start, "channel": channel, "seconds": seconds],
      ["id", "track", "seconds"]),
    tool(
      "compare",
      "Return two loudness-matched audio clips in A then B order, with gain and measurement data. Uses finished takes, never edits originals.",
      ["a": reference, "b": reference, "seconds": seconds], ["a", "b", "seconds"]),
    tool(
      "inspect",
      "Local DSP measurements only. Use start for a finished track, ago or sessionStart for a live buffer. No audio leaves the Mac.",
      [
        "id": id, "track": track, "channel": channel, "seconds": seconds, "start": start,
        "ago": ago, "sessionStart": sessionStart,
      ], ["id", "seconds"]),
  ]

  static func validate(_ values: JSON, schema: JSON) throws {
    let props = schema["properties"] as! JSON
    for key in schema["required"] as! [String] where values[key] == nil {
      throw Failure("Missing \(key).")
    }
    for (key, value) in values {
      guard let rule = props[key] as? JSON else { throw Failure("Unexpected parameter: \(key)") }
      var good = false
      switch rule["type"] as? String {
      case "object":
        if let nested = value as? JSON {
          try validate(nested, schema: rule)
          good = true
        }
      case "boolean": good = Option.mic.valid(value)
      case "string":
        if let values = rule["enum"] as? [String], let text = value as? String {
          good = values.contains(text)
        } else {
          good = key == "id" ? Option.id.valid(value) : Option.input.valid(value)
        }
      case "array": good = Option.channels.valid(value) && (value as? [Any] ?? []).count <= 2
      case "number", "integer":
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
          let lower = (rule["minimum"] as! NSNumber).doubleValue
          let upper = (rule["maximum"] as! NSNumber).doubleValue
          good =
            n.doubleValue.isFinite && (lower...upper).contains(n.doubleValue)
            && (rule["type"] as? String != "integer" || n as? Int != nil)
        }
      default: break
      }
      guard good else { throw Failure("Invalid \(key). Check this tool’s input schema.") }
    }
  }

  static func authorize(_ allowed: Bool) throws {
    guard allowed else {
      throw Failure(
        "Audio sharing is off. To share clips, enable “Allow connected agents to receive short audio clips” in Audioflow → Settings. You can still use audioflow_inspect for measurements."
      )
    }
  }

  static func call(_ tool: JSON, args: JSON) throws -> JSON {
    try validate(args, schema: tool["inputSchema"] as! JSON)
    let name = tool["name"] as! String
    if ["audioflow_calibrate", "audioflow_phase", "audioflow_phase_preview"].contains(name) {
      return try TimingTools.call(name, args)
    }
    let length = (args["seconds"] as! NSNumber).doubleValue
    let measurementsOnly = name == "audioflow_inspect"
    if !measurementsOnly { try authorize(enabled) }
    if name == "audioflow_listen" {
      let clip = try listen(args, seconds: Int(length))
      return try response([clip], metadata: ["source": args, "retained": false])
    }
    if name == "audioflow_compare" {
      let refs = [args["a"] as! JSON, args["b"] as! JSON]
      let clips = try refs.map { try saved($0, seconds: length) }
      return try response(clips, metadata: ["a": refs[0], "b": refs[1]])
    }
    let job = try visible(args)
    let clip: Clip
    if name == "audioflow_recall" || (measurementsOnly && job.active) {
      guard args["start"] == nil else {
        throw Failure("Use ago or sessionStart with a live buffer.")
      }
      let window = RecallWindow(
        seconds: length, ago: args["ago"] as? Double, sessionStart: args["sessionStart"] as? Double,
        track: args["track"] as? Int, channel: args["channel"] as? Int,
        mix: args["mix"] as? Bool ?? false)
      clip = try ExcerptPipe.request(job: job, window: window)
    } else {
      guard args["ago"] == nil && args["sessionStart"] == nil else {
        throw Failure("Use start with a saved track.")
      }
      clip = try saved(args, seconds: length)
    }
    return try response([clip], metadata: ["source": args], measurementsOnly: measurementsOnly)
  }

  static func visible(_ args: JSON) throws -> Job {
    let job = try Job.load(args["id"] as! String)
    guard job.visibleToAgents else { throw Failure("Private desktop session.") }
    return job
  }

  private static func saved(_ ref: JSON, seconds: Double) throws -> Clip {
    let job = try visible(ref)
    guard job.phase == .finished, !job.routing, !job.tracks.isEmpty else {
      throw Failure("Select a finished audio take. Transcript-only sessions contain no audio.")
    }
    guard ref["track"] != nil || job.tracks.count == 1 else {
      throw Failure("Select a track from status.")
    }
    let index = (ref["track"] as? Int ?? 1) - 1
    guard job.tracks.indices.contains(index) else { throw Failure("Track not found.") }
    return try Clip.read(
      track: job.tracks[index], folder: job.checkedMediaFolder(),
      start: ref["start"] as? Double ?? 0,
      seconds: seconds, channel: ref["channel"] as? Int)
  }

  private static func listen(_ args: JSON, seconds: Int) throws -> Clip {
    try AgentPolicy.authorizeCapture()
    let pid = (args["pid"] as? NSNumber)?.int32Value
    let mic = args["mic"] as? Bool ?? false
    let device = args["input"] as? String
    guard [pid != nil, mic, device != nil].filter({ $0 }).count == 1 else {
      throw Failure("Specify exactly one pid, mic:true or input name.")
    }
    guard pid == nil || args["channels"] == nil else {
      throw Failure("channels applies only to a hardware input. App listening returns stereo.")
    }
    let pipe = Pipe()
    let job = try Job.launch(
      pids: pid.map { [$0] } ?? [], mic: mic, seconds: seconds, buffer: seconds, routing: false,
      device: device, channels: args["channels"] as? [Int] ?? [], audition: pipe,
      agentInitiated: true)
    let handle = pipe.fileHandleForReading
    defer { try? handle.close() }
    let data = try handle.readToEnd() ?? Data()
    if data.isEmpty {
      let state = try Job.load(job.id.uuidString)
      throw Failure(
        state.error ?? state.warning
          ?? "Listening stopped before the requested duration. No clip shared.")
    }
    return try ExcerptPipe.decode(data)
  }

  static func response(
    _ clips: [Clip], metadata: JSON, measurementsOnly: Bool = false, allowNull: Bool = false
  ) throws
    -> JSON
  {
    var text = metadata
    let reports = try clips.map(Analysis.init)
    let previews =
      measurementsOnly ? [] : try clips.map { try $0.converted(to: min(48000, $0.rate)) }
    var gains = Array(repeating: 1.0, count: clips.count)
    if clips.count == 2 {
      let match = try Analysis.match(reports[0], reports[1], allowNull: allowNull)
      gains = match.gains
      text["matchMethod"] = match.method
    }
    // A peak after resampling must attenuate both previews identically.
    let highest = zip(previews, gains).map { Double($0.peak) * $1 }.max() ?? 0
    let safety = 1 / max(1, highest)
    var measurements = [JSON]()
    var audio = [JSON]()
    for (i, clip) in clips.enumerated() {
      var info: JSON = [
        "sessionStart": clip.start, "seconds": clip.duration, "channels": clip.channels,
        "rateHz": clip.rate, "trackDroppedFrames": clip.drops,
        "measurements": reports[i].result,
      ]
      if clip.drops > 0 {
        info["warning"] = "Capture queue dropped frames. Timing may be approximate."
      }
      if clips.count == 2 { info["label"] = i == 0 ? "A" : "B" }
      if !measurementsOnly {
        let preview = previews[i]
        let gain = gains[i] * safety
        info["previewGainDB"] = Analysis.db(gain)
        info["previewRateHz"] = preview.rate
        audio.append([
          "type": "audio", "mimeType": "audio/wav",
          "data": preview.pcm16(gain: gain).base64EncodedString(),
        ])
      }
      measurements.append(info)
    }
    text["clips"] = measurements
    if !measurementsOnly { try authorize(enabled) }
    let block: JSON = ["type": "text", "text": try string(text)]
    return ["content": [block] + audio, "isError": false]
  }
}
