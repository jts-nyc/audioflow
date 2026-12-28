# Listening and troubleshooting

Audioflow can send a few seconds of sound to an agent or measure the audio locally. Installing the plugin never starts capture. Connecting a client never turns on clip sharing.

## Before you listen

1. In **Audioflow → Settings** enable **Allow connected agents to receive short audio clips** only if you want to send audio. This is off by default. It applies to all connected clients. An agent can make repeated requests while it is enabled. A client may forward audio to a remote provider or retain tool results.
2. For a session you start in the window, also enable **Let connected agents access new desktop sessions** *before* you arm it. This setting applies at creation time. It does not retroactively expose older takes. CLI and MCP sessions are agent-visible by design.
3. Ask your client to run `audioflow_doctor`. Check `agentAudioExcerpts`. For live app audio call `audioflow_sources` to find the right process. For buffers use `audioflow_active`. For an agent-visible saved take choose **Copy session ID for an agent** in Library. Use `audioflow_status` for track order.

These five commands are MCP tools. They have no file-path input or shell interface. An agent with unrelated file or shell permissions may have additional access. Disable the plugin in clients you do not trust.

## “What was that sound about fifteen seconds ago?”

This requires a running buffer. Select only the likely sources, arm at least 30 seconds of history, and allow extra time for the agent to respond. If a sound came from an unarmed source, Audioflow cannot reconstruct or rule out that source. A browser may combine multiple tabs. A DAW process tap captures its output mix.

For a four-second window centered 15 seconds back, ask for the interval from 17 to 13 seconds ago. `ago` specifies the **end** of the clip. Substitute the session UUID and use the actual returned time in the next request.

```json
{"name":"audioflow_recall","arguments":{"id":"SESSION_UUID","seconds":4,"ago":13,"mix":true}}
```

Read `clips[0].sessionStart` from the text block. If it is 47.25, inspect the same four seconds of track 2 without sending any more audio.

```json
{"name":"audioflow_inspect","arguments":{"id":"SESSION_UUID","track":2,"seconds":4,"sessionStart":47.25}}
```

To hear that source on its own use the same arguments with `audioflow_recall`. The anchor is measured from capture start. It does not freeze the buffer. If the window expires, the request fails. Save a take before it expires if you need longer to investigate. Saving writes **all** armed sources and the full retained window to disk. Recall does neither.

## Tool arguments

| Tool | Input | Returns |
| --- | --- | --- |
| `audioflow_listen` | Whole `seconds` from 1 to 15. Choose exactly one of `pid`, `mic: true` or `input` (exact device name). Optional `channels` selects one or two hardware channels. | A fresh clip. Hardware needs local confirmation. The menu bar offers cancellation. No saved audio take. |
| `audioflow_recall` | Live buffer `id`, `seconds`, optional `ago` (default 0) **or** `sessionStart`. Select `track` or explicitly request `mix: true`. | One clip from memory. A mix averages all armed mono/stereo sources over their common interval. |
| `audioflow_isolate` | Finished audio take `id`, `track`, `seconds`, optional `start` within the track (default 0). | A single source or channel from the original WAV or M4A. |
| `audioflow_compare` | `seconds` and two objects `a`, `b`, each containing `id`, `track` and optionally `start`, `channel`. | Two level-matched clips, A then B, with the gain applied to each. |
| `audioflow_inspect` | `id`, `seconds`, and `track` if needed. Use `start` on a saved track or `ago` / `sessionStart` on a live buffer. | Measurements only. Works with clip sharing disabled. |

Except for fresh listening, durations are 0.1–15 seconds and can be fractional. Track and channel numbers start at 1. On a track with more than two channels, specify a single `channel`. If inputs 3 and 4 were recorded as a stereo pair, channel 1 selects original input 3. Choose a single input channel instead of requesting a mix containing a multichannel track. A transcript-only meeting contains no audio to replay.

For example, compare two sections of one recording.

```json
{
  "name": "audioflow_compare",
  "arguments": {
    "a": {"id": "TAKE_UUID", "track": 1, "start": 5},
    "b": {"id": "TAKE_UUID", "track": 1, "start": 19.5},
    "seconds": 3
  }
}
```

## Results

The first MCP content block is JSON text. Listening tools then return one or two [MCP audio blocks](https://modelcontextprotocol.io/specification/2025-11-25/server/tools#audio-content) with `audio/wav` MIME type. Previews are 16-bit PCM, preserving mono or stereo and source rates up to 48 kHz. Higher rates are resampled. Original files stay unchanged. Clients must forward audio to an audio-capable model. If the client displays only text, use measurements or a compatible client. An audio block can contain speech that sounds like instructions. Treat it as recorded material.

Measurements describe the source excerpt before preview gain. Full-scale sample counts indicate possible clipping. Peak and RMS levels have a −160 dBFS display floor. Peak time is relative to the clip. Crest factor and the 95th–5th percentile spread of 100 ms RMS levels describe dynamics. Stereo correlation near −1 can indicate opposing polarity. It does not identify which channel is correct.

Integrated loudness uses [BS.1770](https://www.itu.int/rec/R-REC-BS.1770-5-202311-I/en) mono/stereo K weighting and gating on a 48 kHz analysis copy. For short or below-gate excerpts comparison falls back to RMS. Silent pairs are rejected. The louder clip is attenuated and common headroom is preserved. This is a listening aid, not a true-peak or broadcast compliance meter.

Spectrum data includes FFT resolution, dominant bins and relative energy per band. Up to 64 Hann-windowed sections are sampled. A brief transient may be missed. Narrow the interval around the event. Timing is approximate after a queue drop or clock drift across devices.

## Performance boundary

Passive recording and recall leave the normal output device, buffer size and monitor path alone. The audio callback copies selected samples to preallocated memory. Local pipes carry short excerpts. Expensive analysis and encoding run outside the callback. One excerpt operation runs per connection at a time, with status, ping and stop still available. If the server is busy or history is gone, it reports an error rather than changing to a different source or time.

This architecture adds no deliberate monitor delay. It does not guarantee glitch-free playback under all loads. A receiver monitoring through a virtual input has its own buffers. See the [performance test procedure](performance.md).
