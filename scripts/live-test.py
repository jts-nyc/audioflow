"""Explicit hardware smoke test. Plays two quiet tones. Never requests the default input."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import time

root = Path(__file__).resolve().parents[1]
os.chdir(root)
binary = sys.argv[1] if len(sys.argv) > 1 else "dist/Audioflow.app/Contents/MacOS/audioflow"


def run(*args):
    p = sp.run([binary, *map(str, args)], timeout=20, text=True, stdout=sp.PIPE)
    if p.returncode and args[0] != "status":
        raise RuntimeError(p.stdout or p.returncode)
    return json.loads(p.stdout)


def play(hz):
    return sp.Popen([".build/tone", str(hz)])


def check():
    assert not any(d["name"] == "Audioflow Input" for d in run("devices"))
    for tool in ("Probe", "Tone"):
        sp.run(["swiftc", "-target", os.uname().machine + "-apple-macos15",
                f"scripts/{tool}.swift", "-o", ".build/" + tool.lower()], check=True)
    procs = []
    jobs = []
    try:
        for hz in (440, 910):
            procs.append(play(hz))
        time.sleep(1)
        a, b = (p.pid for p in procs)
        route = run("route", "--pid", a, "--seconds", 20)
        jobs.append(route["id"])
        assert route["phase"] == "live", route
        with sp.Popen([".build/probe"], text=True, stdin=sp.PIPE, stdout=sp.PIPE) as probe:
            first = json.loads(probe.stdout.readline())
            print("First selection, amplitudes at 440 and 910 Hz", first)
            switched = run("switch", route["id"], "--pid", b)
            assert switched["targets"][0]["pid"] == b, switched
            second = json.loads(probe.communicate("continue\n", timeout=6)[0])
            print("Same open input after switching", second)
            assert first[0] > 0.0005 and first[1] < 0.00005, first
            assert second[1] > 0.0005 and second[0] < 0.00005, second
        assert run("stop", route["id"])["phase"] == "finished"
        assert not any(d["name"] == "Audioflow Input" for d in run("devices"))
        take = run("start", "--pid", a, "--pid", b, "--buffer", 1, "--seconds", 10)
        jobs.append(take["id"])
        time.sleep(2)
        saved = run("save", take["id"])
        assert saved["phase"] == "finished" and len(saved["tracks"]) == 2, saved
        for track in saved["tracks"]:
            report = track["report"]
            assert report["seconds"] == 1 and report["droppedFrames"] == 0, report
            assert not report["silentChannels"] and max(report["peaks"]) < 0.002, report
        assert run("status", take["id"])["phase"] == "live"
        repeated = run("save", take["id"])
        assert repeated["parentID"] == take["id"] and repeated["id"] != saved["id"]
        assert all(t["report"]["droppedFrames"] == 0 for t in repeated["tracks"])
        assert run("stop", take["id"])["phase"] == "discarded"
        print("Two rolling tracks saved in", saved["folder"])
    finally:
        for job in jobs:
            try:
                if run("status", job)["phase"] in ("starting", "live"):
                    run("stop", job)
            except Exception as exc:
                print("Check session", job, exc, file=sys.stderr)
        for p in procs:
            if p.poll() is None:
                p.terminate()
            p.wait()


if __name__ == "__main__":
    check()
