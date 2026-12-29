"""Explicit, muted, software-only Audioflow checks. See README.md here first."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

from scipy.io import wavfile
import numpy as np

from score import receiver, clocks, placement

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
REAPER = Path("/Applications/REAPER.app/Contents/MacOS/REAPER")


def require(test, message):
    if not test:
        raise RuntimeError(message)


class Bench:
    def __init__(self, args):
        self.args = args
        self.app = args.app.resolve() / "Contents/MacOS/audioflow"
        self.root = Path(tempfile.mkdtemp(prefix="audioflow-bench-"))
        print("Local traces:", self.root, flush=True)
        self.source = self.root / "ClockSource"
        for name in ["ClockSource", "Receive"]:
            subprocess.run(
                [
                    "clang",
                    "-O3",
                    "-Wall",
                    "-framework",
                    "CoreAudio",
                    "-framework",
                    "CoreFoundation",
                    HERE / (name + ".c"),
                    "-o",
                    self.root / name,
                ],
                check=True,
            )
        self.verify()
        all_devices = self.af("devices")
        if getattr(self.args, "system_speaker", False):
            devices = [
                d
                for d in all_devices
                if d.get("inputChannels") == 0
                and d.get("outputChannels") == 2
                and "Speakers" in d.get("name", "")
            ]
        else:
            devices = [d for d in all_devices if d.get("isDefaultOutput")]
        require(
            len(devices) == 1
            and devices[0]["inputChannels"] == 0
            and devices[0]["outputChannels"] == 2,
            "Choose the muted built-in stereo speakers. No device setting was changed.",
        )
        self.speaker = devices[0]["name"]
        require(
            not any(x in self.speaker for x in "\r\n[]") and self.speaker.isprintable(),
            "Unexpected device name.",
        )
        require(
            not self.af("active"), "Finish other Audioflow sessions before testing."
        )
        require(
            not any(d.get("name") == "Audioflow Input" for d in self.af("devices")),
            "An input already exists.",
        )

    def verify(self):
        cmd = [self.source]
        if getattr(self.args, "system_speaker", False):
            cmd.append("--system-speaker")
        cmd.append("--check")
        settings = subprocess.check_output(cmd, text=True).strip()
        require(
            settings == "44100 512",
            f"Expected the muted 44100 Hz, 512-frame baseline. Found {settings}.",
        )

    def af(self, *args):
        p = subprocess.run(
            [self.app, *map(str, args)], text=True, capture_output=True, timeout=40
        )
        require(p.returncode == 0, p.stderr or p.stdout[:400])
        return json.loads(p.stdout)

    def inspect(self, take):
        calls = [
            ("initialize", {}),
            (
                "tools/call",
                {
                    "name": "audioflow_inspect",
                    "arguments": {"id": take, "seconds": 2, "track": 1},
                },
            ),
        ]
        data = "".join(
            json.dumps(dict(jsonrpc="2.0", id=i + 1, method=m, params=p)) + "\n"
            for i, (m, p) in enumerate(calls)
        )
        lines = subprocess.check_output(
            [self.app, "mcp"], input=data, text=True, timeout=15
        ).splitlines()
        require(not json.loads(lines[-1])["result"]["isError"], "Inspect failed.")

    def close_source(self, proc):
        if proc.poll() is None:
            proc.terminate()
        out = proc.communicate(timeout=6)[0].decode().strip()
        require(
            proc.returncode == 0 and out.endswith(" 0"),
            "The muted source stopped or lost continuity: " + out,
        )

    def close_job(self, id):
        info = self.af("status", id)
        if info["phase"] == "live":
            info = self.af("stop", id)
        require(
            info["phase"] in ("discarded", "finished"), "Worker stopped unexpectedly."
        )

    def execute(self):
        test = self.args.test
        count = 4 if test in ("clock", "split", "stress") else 1
        self.seeds = [
            145 + (i if test != "clock" and not self.args.identical else 0)
            for i in range(count)
        ]
        with ExitStack() as stack:
            self.senders = []
            duration = max(110, self.args.seconds + 20)
            for i, seed in enumerate(self.seeds):
                src_cmd = [self.source]
                if getattr(self.args, "system_speaker", False):
                    src_cmd.append("--system-speaker")
                src_cmd += [
                    str(duration),
                    self.root / f"source-{i}.csv",
                    str(seed),
                ]
                proc = subprocess.Popen(
                    src_cmd,
                    stdout=subprocess.PIPE,
                )
                self.senders.append(proc)
                stack.callback(self.close_source, proc)
            time.sleep(0.9)
            require(
                all(p.poll() is None for p in self.senders),
                "Source failed before arming.",
            )
            self.pids = [s for proc in self.senders for s in ("--pid", proc.pid)]
            if test == "clock":
                job = self.af("start", *self.pids, "--seconds", self.args.seconds)
                stack.callback(self.close_job, job["id"])
                end = time.monotonic() + self.args.seconds + 35
                while time.monotonic() < end and job["phase"] in ("live", "finalizing"):
                    time.sleep(0.6)
                    job = self.af("status", job["id"])
                require(job["phase"] == "finished", "The capture did not finish.")
                print("Test take:", job["folder"])
                self.aligned = self.af("sync", job["id"])
            else:
                route_args = ["route", *self.pids, "--seconds", 95]
                if count > 1:
                    route_args.append("--split")
                io_frames = getattr(self.args, "io_frames", None)
                if io_frames is not None:
                    route_args += ["--io-frames", io_frames]
                self.route = self.af(*route_args)
                stack.callback(self.close_job, self.route["id"])
                fmt = self.route.get("routeTiming", {})
                expected_buf = io_frames if io_frames is not None else 512
                require(
                    self.route["phase"] == "live"
                    and fmt.get("sampleRate") == 44100
                    and fmt.get("bufferFrames") == expected_buf
                    and fmt.get("sourceRate") == 44100
                    and fmt.get("split") == (count > 1),
                    f"Unexpected route format or clock: {fmt}",
                )
                if test == "direct":
                    rx_cmd = [self.root / "Receive"]
                    if io_frames is not None:
                        rx_cmd += [str(io_frames), str(min(16, max(4, self.args.seconds)))]
                    subprocess.run(rx_cmd, cwd=self.root, check=True, timeout=30)
                else:
                    self.host(test)
        self.verify()
        if test == "clock":
            summary = clocks(self.aligned, self.seeds)
        elif test == "placement":
            summary = placement(self.root, self.af)
        else:
            expected_buf = getattr(self.args, "io_frames", None) or 512
            summary = receiver(
                self.root,
                self.seeds,
                test,
                expected_rate=44100,
                expected_block=expected_buf,
            )
        (self.root / "summary.json").write_text(json.dumps(summary, indent=2))
        print(json.dumps(summary, indent=2))

    def host(self, test):
        require(REAPER.is_file(), "Install REAPER separately to run DAW tests.")
        require(
            subprocess.run(
                ["pgrep", "-x", "REAPER"], stdout=subprocess.DEVNULL
            ).returncode
            == 1,
            "Close existing REAPER instances first.",
        )
        self.verify()
        folder = self.root.resolve()
        for name in ["Scripts", "Effects", "noplugins"]:
            (folder / name).mkdir()
        io_frames = getattr(self.args, "io_frames", None) or 512
        options = dict(
            vst_scan=2,
            coreaudiobs=io_frames,
            coreaudiobsuse=1 if getattr(self.args, "io_frames", None) is not None else 0,
            coreaudiosrate=44100,
            coreaudiosrateuse=0,
            coreaudioindevnew="Audioflow Input",
            coreaudiooutdevnew=self.speaker,
            verchk=0,
            splash=0,
            stopendofloop=0,
            vstpath_arm64=folder / "noplugins",
            **{"clap_path_macos-aarch64": folder / "noplugins"},
        )
        ini = folder / "reaper.ini"
        ini.write_text("[REAPER]\n" + "".join(f"{k}={v}\n" for k, v in options.items()))
        values = {
            "speaker": self.speaker,
            "where": str(folder) + "/",
            "test": test,
            "bsize": io_frames,
        }
        setup = "".join(
            f"local {key} = {json.dumps(value, ensure_ascii=False)}\n"
            for key, value in values.items()
        )
        program = "placement.lua" if test == "placement" else "receive.lua"
        (folder / "Scripts/__startup.lua").write_text(
            setup
            + (HERE / "status.lua").read_text()
            + "\n"
            + (HERE / program).read_text()
        )
        if test == "placement":
            # Both the hardware and the track sends are guarded. Also reduce the
            # probe to a peak below -98 dBFS. The second group is held out.
            probe = self.af("probe", folder, "--rate", 44100)["file"]
            rate, x = wavfile.read(probe)
            require(rate == 44100 and x.ndim == 1, "Unexpected probe.")
            y = np.concatenate([x, -np.roll(x, rate // 3)]) * 0.0002
            require(np.max(abs(y)) < 0.000013, "Unsafe probe level.")
            wavfile.write(folder / "markers.wav", rate, np.column_stack([y, y]))
        else:
            (folder / "Effects/witness.jsfx").write_bytes(
                (HERE / "witness.jsfx").read_bytes()
            )
        # This extra sandbox is specific to the disposable process. It blocks
        # physical microphones, Internet, MIDI and writes to other home paths.
        cmd = [
            "/usr/bin/sandbox-exec",
            "-D",
            "HOME=" + str(Path.home()),
            "-D",
            "BENCH=" + str(folder),
            "-f",
            HERE / "host.sb",
            REAPER,
            "-newinst",
            "-nosplash",
            "-cfgfile",
            ini,
        ]
        with (folder / "host.log").open("w") as output:
            host = subprocess.Popen(cmd, stdout=output, stderr=subprocess.STDOUT)
            try:
                deadline = time.monotonic() + 82
                entered = False
                while not (folder / "done").exists():
                    require(
                        host.poll() is None and time.monotonic() < deadline,
                        "DAW exited or timed out. Check local logs.",
                    )
                    require(
                        all(p.poll() is None for p in self.senders),
                        "Muted clock source stopped.",
                    )
                    if (
                        test == "placement"
                        and (folder / "prepared").exists()
                        and not entered
                    ):
                        entered = True
                        switched = self.af(
                            "switch", self.route["id"], "--pid", host.pid
                        )
                        require(
                            switched["phase"] == "live"
                            and [t["pid"] for t in switched["targets"]] == [host.pid],
                            "Could not switch to the test DAW.",
                        )
                        time.sleep(0.5)
                        self.verify()
                        (folder / "go").touch()
                    if test == "stress" and (folder / "ready").exists() and not entered:
                        entered = True
                        self.stress(folder)
                    time.sleep(0.08)
                state = (folder / "log").read_text()
                print(state)
                require("error " not in state, "See the DAW log.")
                require(
                    all(
                        line.startswith("underrun 0 0 ")
                        for line in state.splitlines()
                        if line.startswith("underrun ")
                    ),
                    "DAW reported an underrun.",
                )
            finally:
                if host.poll() is None:
                    host.terminate()
                    host.wait(timeout=10)

    def stress(self, folder):
        marks = []

        def mark(segment):
            marks.append([segment, time.time()])

        for n in range(3):
            time.sleep(4)
            mark("arm")
            active = self.af("start", *self.pids, "--seconds", 30, "--buffer", 4)
            mark("live")
            try:
                require(
                    active["phase"] == "live" and active.get("sharedAppClock"),
                    "Missing shared clock.",
                )
                time.sleep(2.7)
                self.inspect(active["id"])
                mark("inspected")
                time.sleep(1.6)
                saved = self.af("save", active["id"])
                mark("saved")
                print("Test take:", saved["folder"])
                aligned = self.af("sync", saved["id"])
                mark("synced")
                (folder / f"export-{n}.json").write_text(json.dumps(aligned))
                time.sleep(1.05)
            finally:
                mark("stop")
                self.close_job(active["id"])
                mark("stopped")
                (folder / "marks.json").write_text(json.dumps(marks))


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "test", choices=["clock", "direct", "stereo", "split", "stress", "placement"]
    )
    parser.add_argument(
        "--seconds",
        type=int,
        default=12,
        choices=range(4, 601),
        metavar="4..600",
        help="Length of the clock test only",
    )
    parser.add_argument(
        "--identical",
        action="store_true",
        help="Use the same test pattern in each split pair",
    )
    parser.add_argument(
        "--io-frames",
        type=int,
        default=None,
        help="Optional virtual aggregate I/O buffer size in frames (14..4096). Leaves hardware untouched when omitted.",
    )
    parser.add_argument(
        "--system-speaker",
        action="store_true",
        help="Target the muted built-in alerts/speakers device even when headphones are the default output.",
    )
    parser.add_argument("--app", type=Path, default=ROOT / "dist/Audioflow.app")
    Bench(parser.parse_args()).execute()
