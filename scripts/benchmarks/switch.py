"""Check stereo source handoff without reopening the receiver. See README.md."""

from contextlib import ExitStack
from pathlib import Path
from types import SimpleNamespace
import argparse
import json
import os
import subprocess
import time

import numpy as np
from scipy import signal

from run import Bench, ROOT, require
from score import pattern


def score(root, stamps):
    y = np.fromfile(root / "frames.f32", dtype="<f4")
    blocks = np.loadtxt(root / "events.csv", delimiter=",")
    require(
        np.all(blocks[:, 5] == 44100) and np.all(blocks[:, 2] == 512), "Format changed."
    )
    require(
        np.all(np.diff(blocks[:, 0]) == 512) and len(y) == 512 * len(blocks),
        "Incomplete block log.",
    )
    require(np.all(np.diff(blocks[:, 1]) > 0), "Clock reset.")

    def matching(seed, start):
        x = pattern(seed)
        corr = signal.correlate(np.tile(x, 2), y[start : start + 8192], mode="valid")
        phase = int((np.argmax(corr) - start) % len(x))
        expected = x[(np.arange(len(y)) + phase) % len(x)]
        return np.abs(y - expected) < 1e-10, phase, expected

    a, a0, x = matching(145, 22050)
    next_block = np.searchsorted(blocks[:, 1], stamps[0][1] + 0.5)
    b, b0, z = matching(146, int(blocks[next_block, 0]))
    neither = ~a & ~b
    silent = neither & (np.abs(y) < 1e-15)
    mixed = neither & ~silent & (np.abs(y - (x + z)) < 1e-10)
    changes = []
    initial = int(np.flatnonzero(a)[0])
    for j, (start, reply) in enumerate(stamps):
        before, after = (a, b) if j % 2 == 0 else (b, a)
        t = int(blocks[np.searchsorted(blocks[:, 1], start), 0])
        lo = t - 4096
        hi = t + 44100
        require(
            lo >= 0
            and hi <= len(y)
            and np.mean(before[lo : lo + 2048]) > 0.98
            and np.mean(after[hi - 2048 : hi]) > 0.98,
            "Expected sequence not present before or after switch.",
        )
        new = lo + np.flatnonzero(after[lo:hi] & ~before[lo:hi])[0]
        old = lo + np.flatnonzero(before[lo:hi] & ~after[lo:hi])[-1]
        received = int(np.searchsorted(blocks[:, 0], new, "right") - 1)
        unmatched = int(np.count_nonzero(neither[lo:hi]))
        changes.append(
            dict(
                commandMS=round((reply - start) * 1000, 3),
                firstBlockMS=round((blocks[received, 1] - start) * 1000, 3),
                unmatchedFrames=unmatched,
                silentFrames=int(np.count_nonzero(silent[lo:hi])),
                mixedFrames=int(np.count_nonzero(mixed[lo:hi])),
                transitionFrames=max(0, int(new - old - 1)),
            )
        )
    return dict(
        frames=len(y),
        initialFrames=initial,
        phaseChange=b0 - a0,
        outsideTransitions=int(np.count_nonzero(neither[initial:]))
        - sum(c["unmatchedFrames"] for c in changes),
        longestBlockIntervalMS=round(float(np.max(np.diff(blocks[:, 1])) * 1000), 6),
        switches=changes,
    )


def run(app):
    bench = Bench(SimpleNamespace(app=app))
    with ExitStack() as stack:
        senders = []
        for n in range(2):
            sender = subprocess.Popen(
                [bench.source, "48", bench.root / f"source-{n}.csv", str(145 + n)],
                stdout=subprocess.PIPE,
            )
            stack.callback(bench.close_source, sender)
            senders.append(sender)
        time.sleep(0.8)
        require(all(s.poll() is None for s in senders), "Source unavailable.")
        job = bench.af("route", "--pid", senders[0].pid, "--seconds", 42)
        stack.callback(bench.close_job, job["id"])
        require(
            job["phase"] == "live" and job["routeTiming"]["sampleRate"] == 44100,
            "Unexpected route.",
        )
        recv = subprocess.Popen([bench.root / "Receive"], cwd=bench.root)
        stamps = []
        try:
            for j in range(6):
                time.sleep(1.8)
                require(
                    recv.poll() is None and all(s.poll() is None for s in senders),
                    "Unexpected stop.",
                )
                target = senders[1 - j % 2].pid
                start = time.time()
                result = bench.af("switch", job["id"], "--pid", target)
                reply = time.time()
                require(
                    result["phase"] == "live" and result["targets"][0]["pid"] == target,
                    "Change not confirmed.",
                )
                stamps.append((start, reply))
            require(recv.wait(timeout=20) == 0, "Receiver stopped unexpectedly.")
        finally:
            if recv.poll() is None:
                recv.terminate()
                recv.wait(timeout=5)
    bench.verify()
    (bench.root / "requests.json").write_text(json.dumps(stamps))
    result = score(bench.root, stamps)
    text = json.dumps(result, indent=2)
    (bench.root / "summary.json").write_text(text + "\n")
    print(text)


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=ROOT / "dist/Audioflow.app")
    run(parser.parse_args().app)
