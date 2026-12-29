"""Opt-in Mac integration check. Tests only generated tones, with an isolated consent domain."""

import base64
import io
import json
import os
import shutil
import subprocess as sp
import tempfile
import time
import uuid
import wave
from pathlib import Path

os.chdir(Path(__file__).resolve().parents[1])


def request(method, params):
    server.stdin.write(
        json.dumps(dict(jsonrpc="2.0", id=1, method=method, params=params)) + "\n"
    )
    server.stdin.flush()
    return json.loads(server.stdout.readline())["result"]


def call(name, expect_error=False, **args):
    result = request("tools/call", {"name": "audioflow_" + name, "arguments": args})
    blocks = result["content"]
    assert result["isError"] == expect_error, (name, blocks[0])
    if expect_error:
        assert len(blocks) == 1 and blocks[0]["type"] == "text"
        return blocks[0]["text"]
    data = json.loads(blocks[0]["text"])
    for block in blocks[1:]:
        assert block["type"] == "audio" and block["mimeType"] == "audio/wav"
        with wave.open(io.BytesIO(base64.b64decode(block["data"], validate=True))) as f:
            assert f.getsampwidth() == 2
            assert f.getnchannels() in (1, 2)
            assert 0 < f.getnframes() <= 15 * f.getframerate()
            assert (
                len(f.readframes(f.getnframes()))
                == 2 * f.getnchannels() * f.getnframes()
            )
    if name in ("listen", "isolate", "recall", "compare", "inspect", "phase_preview"):
        expected = {"compare": 2, "inspect": 0, "phase_preview": 2}.get(name, 1)
        assert len(blocks) == expected + 1
        assert all(c["trackDroppedFrames"] == 0 for c in data["clips"])
    return data


def tone(data, hz):
    excerpt = data["clips"][0]
    spec = excerpt["measurements"]["spectrum"]
    assert abs(spec["dominantHz"][0] - hz) <= spec["binHz"], excerpt
    return excerpt["sessionStart"]


def verify_signal(saved):
    import array
    import struct

    for track, frequency in zip(saved["tracks"], (440, 910, 320, 770)):
        raw = (Path(saved["folder"]) / track["file"]).read_bytes()
        rate = track["report"]["sampleRate"]
        i = 12
        while i + 8 <= len(raw):
            kind, n = struct.unpack_from("<4sI", raw, i)
            i += 8
            if kind == b"data":
                break
            i += n + n % 2
        assert kind == b"data"
        samples = array.array("f", raw[i : i + n])[::2]
        # The first 500 ms is the permitted arm transition. After that, a
        # missing cycle or phase step in the source should be easy to spot.
        peak = max(map(abs, samples))
        first = next(
            (i for i, v in enumerate(samples) if abs(v) > 0.3 * peak), len(samples)
        )
        tail = samples[int(rate / 2) :]
        crossings = [i for i in range(1, len(tail)) if tail[i - 1] < 0 <= tail[i]]
        errors = [
            abs((b - a) - rate / frequency) for a, b in zip(crossings, crossings[1:])
        ]
        print(
            "Hz",
            frequency,
            "lead ms",
            round(1000 * first / rate, 2),
            "max period error (samples)",
            round(max(errors), 3),
            "cycles",
            len(crossings),
        )
        assert first < rate / 2 and len(crossings) > 0.98 * len(tail) * frequency / rate
        assert max(errors) < 2
        assert len(tail) - crossings[-1] < rate / frequency + 2


def smoke():
    request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}})
    assert len(request("tools/list", {})["tools"]) == 21
    a, b = [p.pid for p in players[:2]]
    assert not call("doctor")["agentAudioExcerpts"]
    assert not call("doctor")["agentAppCapture"]
    assert "sharing is off" in call("listen", True, pid=a, seconds=1)
    assert "Agent-initiated capture is off" in call("start", True, seconds=5, pids=[a])
    sp.run(
        ["defaults", "write", domain, "agentAppCapture", "-bool", "YES"], check=True
    )
    sp.run(
        ["defaults", "write", domain, "agentConfirmAppCapture", "-bool", "NO"], check=True
    )
    sp.run(
        ["defaults", "write", domain, "agentAudioExcerpts", "-bool", "YES"], check=True
    )
    time.sleep(0.5)
    assert call("doctor")["agentAudioExcerpts"]
    assert call("doctor")["agentAppCapture"]
    job = call("start", seconds=50, buffer=30, pids=[p.pid for p in players])
    assert job["phase"] == "live", job
    key = job["id"]
    print("Live isolated sources", key)
    try:
        time.sleep(2.5)
        call("recall", True, id=key, seconds=2, ago=28, track=1)
        call("recall", True, id=key, seconds=1)
        call("recall", True, id=key, seconds=1, track=1, mix=True)
        start = tone(call("recall", id=key, track=1, seconds=1, ago=1), 440)
        other = tone(
            call("recall", id=key, track=2, seconds=1, sessionStart=start), 910
        )
        assert abs(start - other) < 0.0001
        print("Matched interval", start, other)
        mixed = call("recall", id=key, seconds=1, mix=True)
        assert mixed["clips"][0]["channels"] == 2
        assert not list(Path(job["folder"]).glob("*.wav"))
        tone(call("inspect", id=key, track=2, seconds=1), 910)
        tone(call("listen", pid=a, seconds=2), 440)
        print("Mix, inspect, and one-shot listen passed.")
        for i in range(6):
            tone(
                call("recall", id=key, seconds=1.5, track=i % 2 + 1),
                440 if i % 2 == 0 else 910,
            )
        time.sleep(13)
        recent = call("recall", id=key, seconds=4, ago=13, mix=True)
        start = recent["clips"][0]["sessionStart"]
        for i, hz in enumerate([440, 910, 320, 770], 1):
            tone(call("recall", id=key, seconds=4, sessionStart=start, track=i), hz)
        saved = call("save", id=key)
        assert saved["phase"] == "finished", saved
        print("Saved test fixture", saved["folder"])
        assert all(t["report"]["droppedFrames"] == 0 for t in saved["tracks"])
        verify_signal(saved)
        args = dict(
            id=saved["id"],
            referenceTrack=1,
            referenceChannel=1,
            targetTrack=1,
            targetChannel=2,
            seconds=2,
        )
        assert not call("calibrate", **args)["calibration"]["stable"]
        check = call("phase", mode="bleed", **args)
        assert check["soundcheck"]["protected"] and not check["soundcheck"]["choices"]
        call("phase", True, mode="other", **args)
        call("phase", True, path="/tmp/file.wav", **args)
        if saved.get("sharedAppClock"):
            aligned = call("sync", id=saved["id"])
            assert len(aligned["files"]) == len(players)
            assert all(step == 1 for step in aligned["sourceSteps"])
        ref = {"id": saved["id"], "track": 2, "start": 0.5}
        mono = call("isolate", **ref, channel=2, seconds=1)
        assert mono["clips"][0]["channels"] == 1
        tone(mono, 910)
        match = call(
            "compare", a={**ref, "channel": 1}, b={**ref, "channel": 2}, seconds=1
        )
        first, second = match["clips"]
        assert (
            abs(first["previewGainDB"] + 6.02) < 0.05
            and abs(second["previewGainDB"]) < 0.05
        )
        print("Matched gains", first["previewGainDB"], second["previewGainDB"])
        with sp.Popen([Path(tmp) / "signal", "bursts"]) as pulse:
            try:
                time.sleep(0.8)
                capture = call("start", seconds=6, pids=[pulse.pid])
                time.sleep(3)
                stereo = call("stop", id=capture["id"])
                print("Soundcheck fixture", stereo["folder"])
                test_pair = {**args, "id": stereo["id"]}
                analysis = call("phase", **test_pair)
                choice = analysis["soundcheck"]["choices"][0]
                rate = stereo["tracks"][0]["report"]["sampleRate"]
                assert (
                    choice["invert"]
                    and abs(choice["advanceSamples"] - 24 * rate / 48000) <= 1
                )
                preview = call("phase_preview", choice=1, **test_pair)
                assert [c["label"] for c in preview["clips"]] == ["A", "B"]
            finally:
                pulse.terminate()
        again = call("save", id=key)
        print("Post-comparison fixture", again["folder"])
        assert all(t["report"]["droppedFrames"] == 0 for t in again["tracks"])
        verify_signal(again)
        sp.run(
            ["defaults", "write", domain, "agentAudioExcerpts", "-bool", "NO"],
            check=True,
        )
        time.sleep(0.5)
        call("recall", True, id=key, track=1, seconds=1)
        tone(call("inspect", **ref, seconds=1), 910)
        assert "sharing is off" in call("phase_preview", True, choice=1, **args)
        assert not call("calibrate", **args)["calibration"]["stable"]
        assert call("status", id=key)["phase"] == "live"
        print("Revocation and measurement-only inspection passed.")
    finally:
        call("stop", id=key)


if __name__ == "__main__":
    domain = "io.github.jts-nyc.Audioflow.Tests." + str(uuid.uuid4())
    with tempfile.TemporaryDirectory() as tmp:
        bundle = Path(tmp) / "AudioTest.app"
        shutil.copytree("dist/Audioflow.app", bundle)
        sp.run(
            [
                "plutil",
                "-replace",
                "CFBundleIdentifier",
                "-string",
                domain,
                bundle / "Contents/Info.plist",
            ],
            check=True,
        )
        sp.run(
            [
                "codesign",
                "--force",
                "--sign",
                "-",
                "--options",
                "runtime",
                "--entitlements",
                "Resources/Audioflow.entitlements",
                bundle,
            ],
            check=True,
        )
        source = Path(tmp) / "Signal.swift"
        source.write_text(
            Path("scripts/Tone.swift")
            .read_text()
            .replace("0.001 *", "0.0005 *")
            .replace("IntervalSinceNow: 30", "IntervalSinceNow: 80")
        )
        sp.run(
            [
                "swiftc",
                "-target",
                os.uname().machine + "-apple-macos15",
                str(source),
                "-o",
                str(Path(tmp) / "signal"),
            ],
            check=True,
        )
        players = []
        server = sp.Popen(
            [bundle / "Contents/MacOS/audioflow", "mcp"],
            stdin=sp.PIPE,
            stdout=sp.PIPE,
            text=True,
        )
        try:
            for freq in (440, 910, 320, 770):
                players.append(sp.Popen([Path(tmp) / "signal", str(freq)]))
            time.sleep(1)
            smoke()
        finally:
            for p in players:
                if p.poll() is None:
                    p.terminate()
                p.wait()
            server.stdin.close()
            server.wait(timeout=10)
            sp.run(["defaults", "delete", domain], stderr=sp.DEVNULL)
