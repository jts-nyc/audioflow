# Timing & Phase

Start in the Mac sidebar. Everything here runs locally on recorded files. Audioflow never changes your DAW’s delay compensation, moves a region in a project or inserts processing into a performer’s monitor path.

| What you want to know | Where to start |
| --- | --- |
| Did the saved tracks share a clock? | **Library → Capture timing** |
| Can I drop the recordings at one DAW start point? | **Library → Export synchronized WAVs** |
| Where did an electronic path put the audio? | **Timing & Phase → Measure latency** |
| Does a close-mic adjustment sound better in context? | **Timing & Phase → Check phase** |
| Can I make aligned dry and wet stems? | **Timing & Phase → Correct a pair** |

## Get tracks onto one timeline

Use **Recorder** or **Rolling Buffer** with the sources selected in advance. Each app gets a separate file. An interface gets one interleaved WAV with its selected channels in order. Start with all apps playing to the same stereo output. A DAW that receives a public Audioflow device may choose different settings, so confirm the output rate before and after opening it.

In **Library**, expand a completed take. **Capture timing** shows the start offset, rate relative to the Mac clock, gaps, repeated sample positions and host timestamp variation. For a multitrack take, **Export synchronized WAVs** creates a new folder trimmed to the common interval. Drop all the copies at the same DAW position. The original files retain the extra material before and after the overlap. The export includes an alignment report with the source start positions and rate ratios.

- **Shared stereo output.** Audioflow identifies a single stereo output stream used by each app. For separate, eligible app recordings it compares the device sample counters against host timestamps. Verified tracks use integer placement. No interpolation is needed. A common clock can run a little fast or slow relative to the Mac while remaining coherent across tracks.
- **Different clocks.** Audioflow first checks whether a constant-rate least-squares fit stays within one sample of every retained block timestamp. When smooth thermal crystal drift exceeds a linear fit, a two-stage validated `ClockMap` verifies raw clock integrity (flags, sample-counter continuity, monotonic host ticks) and fits a bounded monotone cubic Hermite (PCHIP) spline (within ±500 ppm rate and 5 ppm/s slew), rejecting abrupt kinks or discontinuities rather than bridging faults. Copies use the first track’s nominal rate and a 64-tap Blackman-sinc filter, recording the model and knots in `alignment.json`. Recordings approaching 4 GB automatically use Apple’s RF64-capable WAVE container (`RIFF` below 4 GB, promoting to `RF64` + `ds64` past 4 GB). A successful fit cannot detect a fixed delay inside a plug-in, converter or application.
- **Unknown or changing sources.** Multiple outputs, inactive clients and multichannel outputs can require a stereo mixdown. An app changing its pinned output stops capture with a warning. A rate, buffer or route change warrants a new calibration. Keep the hidden clock files beside the WAVs. See [what a clock log contains](clock-format.md).
- **Faults.** A gap in the device sample counter, a repeated position, dropped frames, missing timestamps or an unreadable clock log can invalidate correction. Host-time variation on a shared counter is reported separately. A failed sync leaves the originals in place. An old take or AAC meeting recording can still be played without a clock log.

## Measure an electronic path

1. In **Measure latency**, select the project rate and **Save test signal**. The file is eight seconds long and contains seven different short bursts. Saving it produces no playback.
2. In a disposable project, place the file on a send track. Turn monitoring down. Ensure the recording track cannot feed its own input. Record only the return. Keep sample rate, routing, buffer, monitoring, plug-ins and compensation settings fixed.
3. Export the recorded return **from the exact same timeline start** as the source. Keep leading silence, avoid normalization and turn off automatic warping. Select the return file and its channel. Leave the generated-probe option on and click **Measure delay**.
4. A positive number means the return arrived late. A negative number means it was placed early. A repeated early result can reflect compensation already applied by the host. The measurement describes the exported material. It cannot tell you when sound reached the headphones.
5. Save a stable result with a descriptive path name. In **Correct a pair**, load that profile and choose two full stems. The measured shift applies to every channel of the return. Polarity inversion is a separate choice. The new files contain only the overlap. Use the first retained time in the alignment report when placing them back into a longer session.
6. **Measure again after reopening the route**, even at the same rate. Hardware, driver, port, plug-in, project and buffer changes can all alter placement. When a new pair contains usable common signal, Audioflow checks for conflicting evidence before reusing a correction. If it cannot verify the pair, the export report says so. Confirm with a second pass before relying on it.

You can also turn the test-signal option off and select a broadband reference and return that already share a start. The detector uses normalized cross-correlation with Blackman-sinc fractional peak refinement over multiple windows. It rejects silent or ambiguous matches, inconsistent polarity, clipping and measured variation over one sample, and separately reports `subNineMicrosecond` when spread stays within `min(0.4, 9 µs × sampleRate)` samples. A single sustained tone is a poor timing reference. A fractional peak estimate does not imply that the path is accurate to that fraction of a sample.

### Host settings to record

| Host | Keep with your result |
| --- | --- |
| Ableton Live | Version, audio devices, project rate, buffer, track monitoring, Keep Latency and Driver Error Compensation. See [recording sync](https://help.ableton.com/hc/en-us/articles/19450890686876-Recordings-are-out-of-sync) and [driver compensation](https://help.ableton.com/hc/en-us/articles/115000234830-Driver-Error-Compensation-FAQ). |
| Logic Pro | Version, devices, project rate, I/O buffer, recording delay, software monitoring, plug-in compensation and Low Latency Mode. See [Apple’s monitoring guide](https://support.apple.com/en-us/105040). |
| REAPER | Version, devices, requested and actual rate and buffer, record monitoring, reported latencies, compensation, recorded item position and take offset. See [ReaScript’s audio and item API](https://www.reaper.fm/sdk/reascript/reascripthelp.html). |

## Check a pair of microphones

Choose a performance with several distinct hits or record a soundcheck. Three or more isolated hits per drum work better than a full kit playing together. Add two matching stems or one multichannel file. Pick a reference, then the mic you want to compare. For named stems, **Detected pairs** suggests recognizable kick, snare, bass or cabinet pairs. Review the assignments. Enter a start point in seconds and choose a short section.

**Check phase** compares a series of windows. It shows the original waveforms scaled separately, the correlation at baseline, the strongest signed match and its offset. Positive lag means the comparison is late. **Advance** moves that copy earlier. **Delay** moves it later. The score next to each choice is the resulting correlation in the analysis band. A larger number can still sound worse. A drum ringing at one frequency can produce several plausible peaks, even with opposite polarity.

- **Drum mics** looks for separate hits. Compare top and bottom, or kick in and out. Treat close alternatives as listening choices. See [DPA’s drum kit placement guidance](https://www.dpamicrophones.com/mic-university/how-to-mic/how-to-mic-a-drum-kit/).
- **Guitar cabinet** and **DI and amplifier** compare multiple windows across a passage. The DI mode searches a wider range. Try a clean, percussive part. Distortion and filtering can change the waveform enough to defeat correlation.
- **Ensemble** and **Mic bleed** are measurement-only. Use a solo passage to investigate spill. Relative level includes mic gain, distance and any other sources in the room. It does not identify speakers or separate sources.
- **Preserve comparison mic timing** protects intentional spatial relationships. Audioflow also recognizes common room and overhead names. Always verify assignments for generically named channels. In **Stereo context and calibration**, add an unchanged left/right pair to the previews or account for a measured electronic baseline before looking for the residual acoustic offset.

Choose an adjustment and save the mono and stereo comparisons. **A** is the original. **B** applies the selected fractional-sample or whole-sample shift, polarity, and any optional stable first-order all-pass phase rotation to the comparison only (never modifying the stereo bed). Equal-length previews use up to 15 seconds of common material. Without a stereo bed, the reference is on the left and the comparison on the right. With a bed, the pair is centered under the unchanged stereo image. The app matches each A/B pair by gated loudness where possible and falls back to RMS. A null is preserved at common gain. The preview report records the gains.

This is an audition of timing and polarity. It cannot remove bleed, estimate distance from the strongest peak or correct frequency-dependent phase rotation. Never apply a snare adjustment to the overhead pair automatically.

## Other workflows

- **Parallel hardware processing.** Capture a dry reference and a returned copy together. Measure the electronic path, then test an aligned copy in mono before blending.
- **Reamping and model training.** Check dry and returned files for clipping, movement and inconsistent delay. Keep the original training files intact. A trainer may already align them or require its own markers and exact length. See [Neural Amp Modeler’s alignment procedure](https://neural-amp-modeler.readthedocs.io/en/latest/tutorials/gui.html).
- **Podcast troubleshooting.** Compare the same speaker on two mics in bleed mode. Check several passages before changing a gate, moving a mic or assigning blame to a channel.

[Command examples](commands.md) · [Measured results and limitations](performance.md) · [Back to Audioflow](../README.md)
