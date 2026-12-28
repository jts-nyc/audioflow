"""Optional worker CPU and memory measurement. No microphone or real app capture."""

import argparse
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time

os.chdir(Path(__file__).resolve().parents[1])
binary = "dist/Audioflow.app/Contents/MacOS/audioflow"


def run(*args):
    return json.loads(sp.check_output([binary, *map(str, args)], timeout=15))


def read(pid):
    times, rss = sp.check_output(
        ["ps", "-p", str(pid), "-o", "time=,rss="], text=True
    ).split()
    mm, ss = times.split(":")
    return time.monotonic(), 60 * float(mm) + float(ss), int(rss) / 1024


def measure(players):
    job = run(
        "start",
        *[v for t in players for v in ("--pid", t.pid)],
        "--seconds",
        55,
        "--buffer",
        30,
    )
    assert job["phase"] == "live", job
    try:
        start = time.monotonic()
        values = []
        for i in (2, 15, 31, 35, 39, 43):
            time.sleep(max(0, start + i - time.monotonic()))
            values.append(read(job["worker"]))

        def percent(a, b):
            delta = values[b][1] - values[a][1]
            return round(100 * delta / (values[b][0] - values[a][0]), 2)

        print(
            json.dumps(
                dict(
                    id=job["id"],
                    stereoApps=len(players),
                    sampleBytes=job["bufferBytes"],
                    rssMiB=[round(v[2], 2) for v in values],
                    fillCPU=percent(0, 2),
                    steadyCPU=percent(2, -1),
                    meanCPU=percent(0, -1),
                )
            ),
            flush=True,
        )
    finally:
        run("stop", job["id"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path, default=Path("dist/Audioflow.app"))
    parser.add_argument(
        "--sources", type=int, nargs="+", choices=[1, 2, 4], default=[1, 2, 4]
    )
    args = parser.parse_args()
    binary = args.app.resolve() / "Contents/MacOS/audioflow"
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "Signal.swift"
        source.write_text(
            Path("scripts/Tone.swift")
            .read_text()
            .replace("0.001 *", "0.0000001 *")
            .replace("IntervalSinceNow: 30", "IntervalSinceNow: 185")
        )
        executable = str(Path(tmp) / "signal")
        sp.run(
            [
                "swiftc",
                "-target",
                os.uname().machine + "-apple-macos15",
                str(source),
                "-o",
                executable,
            ],
            check=True,
        )
        players = []
        try:
            for hz in (320, 470, 560, 830):
                players.append(sp.Popen([executable, str(hz)]))
            time.sleep(2)
            for n in args.sources:
                measure(players[:n])
        finally:
            for p in players:
                if p.poll() is None:
                    p.terminate()
                p.wait()
