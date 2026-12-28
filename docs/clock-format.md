# Recording clocks

Audioflow 0.4 writes a hidden companion named `.NAME.wav.afclock` for each new PCM recording or saved rolling track. Unsaved history keeps the records in memory. Meeting captures and short agent listening requests do not create clock files. Logs contain timestamps and flags, including boot-relative time, with no audio samples. Keep them private alongside session metadata.

A companion starts with a 32-byte header followed by 32-byte records in capture order. All integers and IEEE 754 fields are little-endian.

| Header offset | Type | Meaning |
| --- | --- | --- |
| 0 | 8 ASCII bytes | `AFCLK001` |
| 8 | UInt64 | Session origin in Mach absolute ticks |
| 16 | UInt64 | First PCM frame in the file, counted from the worker’s first accepted frame |
| 24 | UInt32 | Mach timebase numerator |
| 28 | UInt32 | Mach timebase denominator |

| Record offset | Type | Meaning |
| --- | --- | --- |
| 0 | UInt64 | Start frame in the worker’s retained PCM sequence |
| 8 | UInt64 | Core Audio input host time in Mach ticks |
| 16 | Float64 | Core Audio input sample time |
| 24 | UInt32 | Number of frames in this callback |
| 28 | UInt32 | Original AudioTimeStamp flags. Check the sample-time and host-time validity bits before interpreting those fields. |

Compute the block's session time in seconds as `(host − origin) × numerator / denominator × 1e-9` using a signed difference. The block’s file frame is `frame − first`. A negative value is normal for a saved window beginning partway through a callback. Do not discard the first block when trimming.

The callback copies only preallocated PCM and timing metadata into separate single-producer, single-consumer queues. The worker drains both, runs the fit and archives timestamps outside the realtime thread. A metadata overflow is counted independently of an audio drop. Capture continues if saving timing data fails. Rolling saves conservatively inherit any queue-loss counters from the parent session.

In session JSON, `timing.offset` is the host-clock estimate. `tracks[].offset` includes shared-counter placement when available and is the value to use for a manual import. `driftPPM` is positive for a clock faster than nominal. `sampleGaps` and `sampleOverlaps` count discontinuities, not missing or repeated audio values detected by listening. A gap-free log alone does not certify phase coherence.

[Core Audio taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) · [Timestamp flags](https://developer.apple.com/documentation/coreaudiotypes/audiotimestamp/mflags) · [Timing guide](timing.md)
