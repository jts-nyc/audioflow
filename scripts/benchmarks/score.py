"""Independent correlation and sample checks. No listening or network access."""

from pathlib import Path
from urllib.parse import unquote, urlparse
import json

import numpy as np
from scipy import signal
from scipy.io import wavfile


def check(condition, text):
    if not condition:
        raise ValueError(text)


def pattern(seed):
    """Exactly the Float32 diagnostic sequence produced by ClockSource.c."""
    samples = np.zeros(262144, dtype=np.float32)
    for i in range(len(samples)):
        seed = (seed * 1664525 + 1013904223) & 0xFFFFFFFF
        samples[i] = (seed / 4294967296.0 - 0.5) * 0.00002
    samples[1:] = (samples[1:] + samples[:-1]) * 0.5
    samples[0] *= 0.5
    return samples


def measure_lane(data, seed):
    # Locate the repeated wideband sequence near the beginning. Predict the
    # entire stream from that one estimate, including every later transition.
    first = int(np.flatnonzero(np.abs(data) > 1e-10)[0])
    x = pattern(seed)
    start = 44100
    check(
        first < start and len(data) >= start + 8192,
        "Missing, late or too short signal.",
    )
    c = signal.correlate(np.tile(x, 2), data[start : start + 8192], mode="valid")
    phase = int((np.argmax(c) - start) % len(x))
    mismatches = 0
    for pos in range(first, len(data), 65536):
        y = data[pos : pos + 65536]
        expected = x[(np.arange(len(y)) + pos + phase) % len(x)]
        mismatches += int(
            np.count_nonzero(~np.isfinite(y) | (np.abs(y - expected) > 1e-10))
        )
    return first, phase, mismatches


def audio(folder):
    path = urlparse(folder["folder"])
    check(
        path.scheme == "file" and not path.netloc, "Expected a local output directory."
    )
    base = Path(unquote(path.path))
    return [base / name for name in folder["files"]]


def clocks(aligned, seeds):
    files = audio(aligned)
    check(
        len(files) == len(seeds) and all(s == 1 for s in aligned["sourceSteps"]),
        "Expected same-clock copies.",
    )
    starts = []
    errors = []
    for path, seed in zip(files, seeds):
        sr, data = wavfile.read(path, mmap=True)
        check(
            sr == 44100 and data.shape == (aligned["frames"], 2),
            "Wrong synchronized format.",
        )
        first, phase, bad = measure_lane(data[:, 0], seed)
        starts.append(phase)
        errors.append(bad + int(np.count_nonzero(data[:, 0] != data[:, 1])) + first)
    return dict(frames=aligned["frames"], skewFrames=int(np.ptp(starts)), errors=errors)


def distribution(x):
    return {
        label: round(float(value), 6)
        for label, value in zip(
            ["min", "p05", "median", "p95", "p99", "max"],
            np.percentile(x, [0, 5, 50, 95, 99, 100]),
        )
    }


def receiver(root, seeds, test, expected_rate=44100, expected_block=512):
    lanes = dict(direct=1, stereo=2, split=8, stress=4)[test]
    y = np.fromfile(root / "frames.f32", dtype="<f4").reshape(-1, lanes)
    blocks = np.loadtxt(root / "events.csv", delimiter=",", ndmin=2)
    wall = blocks[:, 1]
    rate = int(blocks[0, 5])
    block_size = int(blocks[0, 2])
    if expected_rate is not None:
        check(
            np.all(blocks[:, 5] == expected_rate),
            f"Expected {expected_rate} Hz, saw {np.unique(blocks[:, 5])}.",
        )
    else:
        check(np.all(blocks[:, 5] == rate), "Mixed sample rates.")
    if expected_block is not None:
        check(
            np.all(blocks[:, 2] == expected_block),
            f"Expected {expected_block}-frame blocks, saw {np.unique(blocks[:, 2])}.",
        )
    else:
        check(np.all(blocks[:, 2] == block_size), "Mixed block lengths.")
    check(
        np.all(np.diff(blocks[:, 0]) == blocks[:-1, 2])
        and len(y) == blocks[-1, 0] + blocks[-1, 2],
        "Incomplete receiver log.",
    )
    check(np.all(np.diff(wall) > 0), "Receiver clock reset.")
    has_mach = blocks.shape[1] >= 9 and np.all(blocks[:, 6] > 0)
    modes = np.zeros(len(wall), dtype=np.int32)
    result = dict(
        frames=len(y),
        blocks=len(blocks),
        sampleRateHz=rate,
        blockFrames=block_size,
        sources=[],
    )
    if test == "stress":
        marks = json.loads((root / "marks.json").read_text())
        keys = ["arm", "live", "stop", "stopped"]
        stages = [[v for k, v in marks if k == key] for key in keys]
        check(all(len(row) == 3 for row in stages), "Incomplete stress sequence.")
        for arm, live, stop, stopped in zip(*stages):
            check(
                wall[0] < arm < live < stop < stopped < wall[-1],
                "Incomplete timing coverage.",
            )
            modes[(wall >= arm) & (wall < stopped)] = 1
            modes[(wall >= live) & (wall < stop)] = 2
        result["exports"] = [
            clocks(json.loads((root / f"export-{i}.json").read_text()), seeds)
            for i in range(3)
        ]
    origins = []
    diagnostics = [wall - wall[0], modes]
    for i, seed in enumerate(seeds):
        source = np.loadtxt(
            root / f"source-{i}.csv", skiprows=1, delimiter=",", ndmin=2
        )
        check(
            np.all(np.diff(source[:, 0]) == source[:-1, 1]),
            "The source sample counter jumped.",
        )
        check(np.all(np.diff(source[:, 2]) > 0), "Source clock reset.")
        lane = i * (lanes // len(seeds))
        first, mod, bad = measure_lane(y[:, lane], seed)
        side = 0
        if test in ("stereo", "split"):
            side = int(np.count_nonzero(np.abs(y[:, lane] - y[:, lane + 1]) > 1e-10))
        # Resolve the sequence cycle from the surrounding callback timestamps.
        predicted = np.interp(wall[0], source[:, 2], source[:, 0])
        origin = mod + round((predicted - mod) / 262144) * 262144
        check(
            abs(predicted - origin) < rate,
            "Could not relate the source and receiver clocks.",
        )
        origins.append(origin)
        at = origin + blocks[:, 0]
        idx = np.searchsorted(source[:, 0], at, "right") - 1
        check(
            idx.min() >= 0
            and idx.max() < len(source)
            and np.all(at - source[idx, 0] < source[idx, 1]),
            "No matching source block.",
        )
        ok = blocks[:, 0] >= first
        within_block_s = (at - source[idx, 0]) / rate
        if has_mach and source.shape[1] >= 5:
            # Prefer monotonic Mach ticks at both endpoints to avoid wall-clock NTP adjustments.
            # Render-entry delay measures producer callback entry -> receiver callback entry
            # (without subtracting within-block sample offset).
            # Scheduled delivery measures the exact scheduled output time of sample `at`.
            tb_scale = float(blocks[0, 7]) / float(blocks[0, 8]) * 1e-9
            rx_ticks = blocks[:, 6].astype(np.int64)
            src_ticks = source[idx, 4].astype(np.int64)
            sched_offset_s = source[idx, 3] - source[idx, 2]
            raw_elapsed_s = (rx_ticks - src_ticks) * tb_scale
            elapsed = raw_elapsed_s * 1000
            delay = (raw_elapsed_s - sched_offset_s - within_block_s) * 1000
        else:
            elapsed = (wall - source[idx, 2]) * 1000
            delay = (wall - source[idx, 3] - within_block_s) * 1000
        diagnostics.append(delay)
        row = dict(
            initialFrames=first,
            signalErrors=bad,
            stereoDisagreements=side,
            renderEntryToReceiverMS=distribution(elapsed[ok]),
            scheduledToReceiverMS=distribution(delay[ok]),
        )
        if test == "stress":
            for k, condition in enumerate(["off", "transition", "armed"]):
                row[condition] = distribution(delay[ok & (modes == k)])
            row["medianChangeMS"] = row["armed"]["median"] - row["off"]["median"]
        result["sources"].append(row)
    result["skewFrames"] = int(np.ptp(origins))
    np.savetxt(
        root / "times.csv",
        np.column_stack(diagnostics),
        delimiter=",",
        fmt="%.9f",
        header="elapsed_s,mode,"
        + ",".join("source%d_ms" % (i + 1) for i in range(len(seeds))),
        comments="",
    )
    return result


def markers(reference, target):
    sr, x = wavfile.read(reference)
    rate, y = wavfile.read(target)
    check(sr == rate == 44100 and len(y) > 15.8 * sr, "Wrong marker recording format.")
    lags = []
    scores = []
    for number in range(14):
        start = (number % 7 + 1) * sr + (8 * sr + sr // 3 if number >= 7 else 0)
        a = x[start - 4096 : start + 8192, 0].astype(float)
        lo = start - 4096 - sr // 4
        b = y[lo : lo + len(a) + sr // 2, 0].astype(float)
        coeff = signal.correlate(b, a, mode="valid")
        peak = int(np.argmax(abs(coeff)))
        lags.append(peak - sr // 4)
        energy = np.linalg.norm(a) * np.linalg.norm(b[peak : peak + len(a)])
        check(energy > 0, "Silent reference or return.")
        scores.append(float(coeff[peak] / energy))
    check(min(scores) > 0.95, "Ambiguous marker in returned audio.")
    return dict(lagFrames=lags, minCorrelation=min(scores))


def placement(root, af):
    """Calibrate only from take 1. Verify two independent sets of late markers."""
    lines = (root / "log").read_text().splitlines()
    positions = [
        list(map(float, s.split()[1:])) for s in lines if s.startswith("placement ")
    ]
    files = [s[6:] for s in lines if s.startswith("audio ")]
    check(len(files) == len(positions) == 2, "Expected two complete recorded items.")
    result = []
    for i, (name, (position, trim, length)) in enumerate(zip(files, positions)):
        check(
            position == 0 and trim == 0 and length > 16,
            "Inspect timeline offsets before using this recording.",
        )
        check(
            Path(name).name == name and name.lower().endswith(".wav"),
            "Unexpected recording name.",
        )
        original = root / "markers.wav"
        recorded = root / name
        raw = markers(original, recorded)
        if i == 0:
            info = af(
                "calibrate",
                "@probe",
                recorded,
                "--save-to",
                root,
                "--name",
                "Within this route",
            )
            check(
                info.get("stable") and info.get("profile"),
                "Calibration rejected the signal.",
            )
        out = af("compensate", info["profile"], original, recorded, "--export", root)
        aligned = markers(*audio(out))
        result.append(
            dict(
                take=i + 1,
                frames=round(length * 44100),
                raw=raw,
                firstTakeCalibrationFrames=info["lagSamples"],
                heldOutFrames=aligned["lagFrames"][7:],
                minAlignedCorrelation=aligned["minCorrelation"],
            )
        )
    return result
