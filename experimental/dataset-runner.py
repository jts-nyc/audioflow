#!/usr/bin/env python3
"""Offline streaming paired Float32 dataset runner for NAM, IR deconvolution, and AEC.

Design invariants:
  - Streams memory-mapped Float32 inputs in fixed chunks (no whole-file copies
    or N x 64 interpolation matrices in RAM).
  - Preserves exact original sample indices and channel identity.
  - Disables implicit normalization (never scales gain).
  - Enforces strict alignment confidence checks: rejects silence, boundary
    peaks, low correlation, ambiguous sidelobes, and unstable or disagreeing
    Audioflow calibration profiles before writing output.
  - Produces deterministic train/val/test splits with complete provenance
    metadata (lag, polarity, trim, clock/model notes).
"""

import argparse
import hashlib
import json
import math
import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from scipy import signal
from scipy.io import wavfile

MIN_RMS = 1e-6
MIN_CORR = 0.70
MIN_SIDELOBE_RATIO = 1.5
MAX_AUDIOFLOW_DISAGREEMENT_SAMPLES = 0.5


def open_float32_mmap(path: Path):
    sr, data = wavfile.read(path, mmap=True)
    if data.ndim == 1:
        channels = 1
        frames = len(data)
    else:
        frames, channels = data.shape
    return sr, data, frames, channels


def read_slice_f32(data, start: int, count: int) -> np.ndarray:
    sub = data[start : start + count]
    if sub.dtype == np.float32:
        arr = np.asarray(sub, dtype=np.float32)
    elif np.issubdtype(sub.dtype, np.integer):
        scale = float(np.iinfo(sub.dtype).max)
        arr = (sub.astype(np.float64) / scale).astype(np.float32)
    else:
        arr = sub.astype(np.float32)
    if arr.ndim == 1:
        arr = arr[:, None]
    return arr


def write_float32_wav_header(fh, sample_rate: int, channels: int, num_frames: int):
    data_bytes = num_frames * channels * 4
    if data_bytes >= 0xFFFF_F000:
        raise ValueError("Output chunk exceeds 4 GB RIFF limit; split dataset or use RF64.")
    riff_size = 36 + data_bytes
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        riff_size,
        b"WAVE",
        b"fmt ",
        16,
        3,  # IEEE Float
        channels,
        sample_rate,
        sample_rate * channels * 4,
        channels * 4,
        32,
        b"data",
        data_bytes,
    )
    fh.seek(0)
    fh.write(header)


def blackman_sinc_kernel(frac: float, half_width: int = 32) -> np.ndarray:
    k = np.arange(-half_width + 1, half_width + 1, dtype=np.float64)
    x = k - frac
    sinc = np.sinc(x)
    u = (x + half_width) / (2.0 * half_width)
    win = np.where(
        (u >= 0.0) & (u <= 1.0),
        0.42 - 0.5 * np.cos(2.0 * np.pi * u) + 0.08 * np.cos(4.0 * np.pi * u),
        0.0,
    )
    taps = sinc * win
    taps /= np.sum(taps)
    return taps.astype(np.float64)


def refine_peak_sinc(corr: np.ndarray, peak_idx: int, half_width: int = 8):
    if peak_idx <= 2 or peak_idx >= len(corr) - 3:
        raise ValueError("Correlation peak landed on search boundary; increase --max-lag-ms.")
    rad = min(half_width, peak_idx, len(corr) - 1 - peak_idx)
    if rad < 2:
        raise ValueError("Insufficient margin around correlation peak for fractional refinement.")
    k = np.arange(-rad, rad + 1, dtype=np.float64)
    local = corr[peak_idx - rad : peak_idx + rad + 1].astype(np.float64)

    def eval_at(delta: float) -> float:
        x = k - delta
        sinc = np.sinc(x)
        u = (x + rad) / (2.0 * rad)
        win = np.where(
            (u >= 0.0) & (u <= 1.0),
            0.42 - 0.5 * np.cos(2.0 * np.pi * u) + 0.08 * np.cos(4.0 * np.pi * u),
            0.0,
        )
        taps = sinc * win
        s = np.sum(taps)
        if abs(s) > 1e-12:
            taps /= s
        return float(np.dot(local, taps))

    sign = 1.0 if corr[peak_idx] >= 0 else -1.0
    best_d = 0.0
    best_v = abs(float(corr[peak_idx]))
    lo, hi = -0.5, 0.5
    for step in (1.0 / 32.0, 1.0 / 256.0, 1.0 / 2048.0, 1.0 / 16384.0):
        grid = np.arange(lo, hi + step * 0.25, step)
        for d in grid:
            v = sign * eval_at(float(d))
            if v > best_v:
                best_v = v
                best_d = float(d)
        lo = max(-0.5, best_d - 2.0 * step)
        hi = min(0.5, best_d + 2.0 * step)
    return best_d, best_v, sign < 0


def estimate_bounded_lag(
    ref_data, tgt_data, total_frames: int, sr: int, max_lag_frames: int, analysis_seconds: float
):
    """Estimates fractional lag using bounded windows without loading whole files."""
    win_frames = min(total_frames, max(4096, int(round(analysis_seconds * sr))))
    if win_frames <= 2 * max_lag_frames + 256:
        raise ValueError("Audio too short for requested --max-lag-ms search window.")

    # Choose up to 3 bounded windows across the file (start/mid/late) and pick
    # active non-silent windows with strong unambiguous peaks.
    starts = [0]
    if total_frames >= win_frames * 3:
        starts = [0, (total_frames - win_frames) // 2, total_frames - win_frames]
    elif total_frames >= win_frames * 2:
        starts = [0, total_frames - win_frames]

    window_lags = []
    window_corrs = []
    window_invs = []
    min_sidelobe_ratio = float("inf")

    for st in starts:
        a = read_slice_f32(ref_data, st, win_frames)[:, 0].astype(np.float64)
        b = read_slice_f32(tgt_data, st, win_frames)[:, 0].astype(np.float64)
        rms_a = float(np.sqrt(np.mean(a * a)))
        rms_b = float(np.sqrt(np.mean(b * b)))
        if rms_a < MIN_RMS or rms_b < MIN_RMS:
            continue

        a_inner = a[max_lag_frames : win_frames - max_lag_frames]
        e_a = float(np.linalg.norm(a_inner))
        if e_a < 1e-9:
            continue

        # Normalized cross-correlation over exact lag range [-max_lag_frames, +max_lag_frames]
        corr_raw = signal.correlate(b, a_inner, mode="valid", method="fft")
        # Running window L2 energy of b via prefix sum (O(N))
        b_sq = np.concatenate(([0.0], np.cumsum(b * b)))
        L = len(a_inner)
        e_b = np.sqrt(np.maximum(1e-18, b_sq[L:] - b_sq[:-L]))
        corr = corr_raw / (e_a * e_b)

        abs_corr = np.abs(corr)
        peak_idx = int(np.argmax(abs_corr))
        if peak_idx <= 2 or peak_idx >= len(corr) - 3:
            raise ValueError(
                f"Peak landed on search boundary (lag={peak_idx - max_lag_frames}); increase --max-lag-ms."
            )

        # First enforce a tolerance-aware contiguous plateau check spanning BOTH
        # sides of peak_idx: FFT rounding can make mathematically equal flat
        # plateaus differ by ~1e-15..1e-6, so reject >= 3 contiguous near-equal
        # samples (while preserving genuine 2-sample 0.5-lag peaks).
        peak_val = float(abs_corr[peak_idx])
        peak_sign = 1.0 if corr[peak_idx] >= 0.0 else -1.0
        plateau_tol = max(1e-6, 1e-4 * peak_val)
        plat_lo = peak_idx
        while (
            plat_lo > 0
            and corr[plat_lo - 1] * peak_sign > 0.0
            and (peak_val - abs_corr[plat_lo - 1]) <= plateau_tol
        ):
            plat_lo -= 1
        plat_hi = peak_idx
        while (
            plat_hi < len(abs_corr) - 1
            and corr[plat_hi + 1] * peak_sign > 0.0
            and (peak_val - abs_corr[plat_hi + 1]) <= plateau_tol
        ):
            plat_hi += 1
        if (plat_hi - plat_lo + 1) >= 3:
            raise ValueError(
                f"Ambiguous flat alignment plateau (width={plat_hi - plat_lo + 1} near-equal samples); refusing export."
            )

        # Trace the single same-sign unimodal main lobe outward from peak_idx
        # until its first valley or sign reversal (capped at max(8, sr // 1000)).
        # Checking the maximum of ALL points outside [lobe_lo, lobe_hi] —
        # including search-boundary endpoints (0 and len-1) and closely spaced
        # echoes at >= 2 samples — guarantees equal/competing peaks (whether
        # separated by 2, 3, 24, or max_lag samples) are always rejected!
        max_lobe = max(8, sr // 1000)
        lobe_lo = peak_idx
        while (
            lobe_lo > max(0, peak_idx - max_lobe)
            and corr[lobe_lo - 1] * peak_sign > 0.0
            and abs_corr[lobe_lo - 1] <= abs_corr[lobe_lo]
        ):
            if (
                lobe_lo < peak_idx
                and (abs_corr[lobe_lo] - abs_corr[lobe_lo - 1]) <= plateau_tol
                and abs_corr[lobe_lo] > 0.5 * peak_val
            ):
                break
            lobe_lo -= 1
        lobe_hi = peak_idx
        while (
            lobe_hi < min(len(abs_corr) - 1, peak_idx + max_lobe)
            and corr[lobe_hi + 1] * peak_sign > 0.0
            and abs_corr[lobe_hi + 1] <= abs_corr[lobe_hi]
        ):
            if (
                lobe_hi > peak_idx
                and (abs_corr[lobe_hi] - abs_corr[lobe_hi + 1]) <= plateau_tol
                and abs_corr[lobe_hi] > 0.5 * peak_val
            ):
                break
            lobe_hi += 1

        outside_mask = np.ones(len(abs_corr), dtype=bool)
        outside_mask[lobe_lo : lobe_hi + 1] = False
        sidelobe = float(np.max(abs_corr[outside_mask])) if np.any(outside_mask) else 0.0
        ratio = peak_val / max(1e-9, sidelobe)

        if peak_val < MIN_CORR:
            raise ValueError(
                f"Low alignment correlation ({peak_val:.3f} < {MIN_CORR}); refusing unverified export."
            )
        if ratio < MIN_SIDELOBE_RATIO:
            raise ValueError(
                f"Ambiguous alignment peak (peak/sidelobe={ratio:.2f} < {MIN_SIDELOBE_RATIO}); refusing export."
            )

        delta, refined_corr, inverted = refine_peak_sinc(corr, peak_idx)
        lag = float(peak_idx - max_lag_frames) + delta
        window_lags.append(lag)
        window_corrs.append(refined_corr)
        window_invs.append(inverted)
        min_sidelobe_ratio = min(min_sidelobe_ratio, ratio)

    if not window_lags:
        raise ValueError("Reference or target is silent across all analysis windows.")
    if len(set(window_invs)) > 1:
        raise ValueError("Inconsistent polarity across analysis windows.")
    spread = float(max(window_lags) - min(window_lags))
    if spread > 0.5:
        raise ValueError(
            f"Unstable lag across windows (spread={spread:.3f} samples > 0.5); clock drift or drop suspected."
        )

    return {
        "lagSamples": float(np.median(window_lags)),
        "spreadSamples": spread,
        "correlation": float(np.median(window_corrs)),
        "minSidelobeRatio": min_sidelobe_ratio,
        "inverted": window_invs[0],
        "windowsAnalyzed": len(window_lags),
    }


def stream_aligned_split_wavs(
    ref_data,
    tgt_data,
    sr: int,
    ref_ch: int,
    tgt_ch: int,
    start_frame: int,
    num_frames: int,
    lag_samples: float,
    invert_target: bool,
    ref_out: Path,
    tgt_out: Path,
    chunk_frames: int = 65536,
    half_width: int = 32,
):
    """Streams reference and fractionally-shifted target chunks to Float32 WAVs in O(1) RAM."""
    base_int = math.floor(lag_samples)
    frac = lag_samples - base_int
    taps = blackman_sinc_kernel(frac, half_width=half_width)
    sign = -1.0 if invert_target else 1.0
    total_tgt = len(tgt_data)

    with ref_out.open("wb") as f_ref, tgt_out.open("wb") as f_tgt:
        write_float32_wav_header(f_ref, sr, ref_ch, num_frames)
        write_float32_wav_header(f_tgt, sr, tgt_ch, num_frames)

        written = 0
        while written < num_frames:
            n = min(chunk_frames, num_frames - written)
            r_chunk = read_slice_f32(ref_data, start_frame + written, n)
            f_ref.write(np.ascontiguousarray(r_chunk, dtype="<f4").tobytes())

            # Target needs [src0 - half_width + 1 .. src0 + n + half_width - 1]
            src0 = start_frame + written + base_int
            need_lo = src0 - half_width + 1
            need_hi = src0 + n + half_width
            pad_left = max(0, -need_lo)
            pad_right = max(0, need_hi - total_tgt)
            read_lo = max(0, need_lo)
            read_hi = min(total_tgt, need_hi)
            core = read_slice_f32(tgt_data, read_lo, max(0, read_hi - read_lo))
            if pad_left > 0 or pad_right > 0:
                padded = np.pad(core, ((pad_left, pad_right), (0, 0)), mode="constant")
            else:
                padded = core

            # Convolve each channel with reversed 64-tap kernel using valid mode -> exact n frames!
            out_chunk = np.empty((n, tgt_ch), dtype=np.float32)
            kernel_rev = taps[::-1]
            for c in range(tgt_ch):
                conv = np.convolve(padded[:, c].astype(np.float64), kernel_rev, mode="valid")
                out_chunk[:, c] = (sign * conv[:n]).astype(np.float32)
            f_tgt.write(np.ascontiguousarray(out_chunk, dtype="<f4").tobytes())
            written += n


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run_audioflow_calibrate(audioflow_bin: Path, ref_path: Path, tgt_path: Path, max_lag_ms: float):
    p = subprocess.run(
        [
            str(audioflow_bin),
            "calibrate",
            str(ref_path),
            str(tgt_path),
            "--range-ms",
            str(max_lag_ms),
        ],
        text=True,
        capture_output=True,
        check=True,
    )
    return json.loads(p.stdout)


def build_dataset(
    mode: str,
    ref_path: Path,
    tgt_path: Path,
    out_dir: Path,
    max_lag_ms: float = 50.0,
    analysis_seconds: float = 10.0,
    audioflow_bin: Path | None = None,
    train_frac: float = 0.8,
    val_frac: float = 0.1,
    known_delay_samples: float | None = None,
    overwrite: bool = False,
):
    ref_resolved = ref_path.resolve()
    tgt_resolved = tgt_path.resolve()
    out_resolved = out_dir.resolve()
    ref_stat = os.stat(ref_resolved)
    tgt_stat = os.stat(tgt_resolved)
    input_identities = {
        (ref_stat.st_dev, ref_stat.st_ino),
        (tgt_stat.st_dev, tgt_stat.st_ino),
    }

    # Fail closed if cross-validation was explicitly requested with a missing binary.
    if audioflow_bin is not None and not audioflow_bin.is_file():
        raise FileNotFoundError(
            f"Requested Audioflow binary does not exist: {audioflow_bin}"
        )

    # Reject output paths that refer to the same underlying file as an input
    # (including case-insensitive filesystem aliases, hard links, and symlinks)
    # or already exist (unless --overwrite) BEFORE opening or truncating any files!
    planned_names = [
        "train_input.wav", "train_target.wav",
        "val_input.wav", "val_target.wav",
        "test_input.wav", "test_target.wav",
        "dataset.json",
    ]
    for pname in planned_names:
        candidate = out_resolved / pname
        cand_resolved = candidate.resolve()
        if cand_resolved == ref_resolved or cand_resolved == tgt_resolved:
            raise ValueError(
                f"Output path {candidate} aliases an input file; choose a distinct --out directory."
            )
        if candidate.exists():
            cand_stat = os.stat(candidate)
            if (cand_stat.st_dev, cand_stat.st_ino) in input_identities:
                raise ValueError(
                    f"Output path {candidate} resolves to the same file identity (case alias/hardlink/symlink) as an input recording; choose a distinct --out directory."
                )
        if (candidate.exists() or candidate.is_symlink()) and not overwrite:
            raise FileExistsError(
                f"Output file already exists: {candidate} (pass --overwrite to replace)."
            )

    sr_ref, ref_data, frames_ref, ch_ref = open_float32_mmap(ref_resolved)
    sr_tgt, tgt_data, frames_tgt, ch_tgt = open_float32_mmap(tgt_resolved)
    if sr_ref != sr_tgt:
        raise ValueError(f"Sample rate mismatch: {sr_ref} vs {sr_tgt}")

    sr = int(sr_ref)
    common_len = min(frames_ref, frames_tgt)
    max_lag = int(round(max_lag_ms * 1e-3 * sr))

    est = estimate_bounded_lag(ref_data, tgt_data, common_len, sr, max_lag, analysis_seconds)
    lag = est["lagSamples"]
    inverted = est["inverted"]

    af_info = None
    if audioflow_bin is not None:
        af_info = run_audioflow_calibrate(audioflow_bin, ref_resolved, tgt_resolved, max_lag_ms)
        if not af_info.get("stable"):
            raise ValueError(
                f"Audioflow calibration reported unstable path: {af_info.get('warnings')}"
            )
        af_lag = float(af_info["lagSamples"])
        if abs(af_lag - lag) > MAX_AUDIOFLOW_DISAGREEMENT_SAMPLES:
            raise ValueError(
                f"Audioflow lag ({af_lag:.4f}) disagrees with SciPy lag ({lag:.4f}) by > {MAX_AUDIOFLOW_DISAGREEMENT_SAMPLES} samples."
            )
        if bool(af_info.get("inverted", False)) != bool(inverted):
            raise ValueError("Audioflow polarity disagrees with SciPy estimate.")

    # Compute overlap bounds strictly from the APPLIED render delay (0 for AEC,
    # measured lag for NAM/IR) so zero trailing/leading padding samples are fabricated!
    guard = 64
    applied_lag = 0.0 if mode == "aec" else lag
    shift_int = int(math.floor(applied_lag))
    start_ref = max(guard, -shift_int + guard)
    end_ref = min(frames_ref - guard, frames_tgt - shift_int - 1 - guard)
    usable = end_ref - start_ref
    if usable < 256:
        raise ValueError("Insufficient overlapping audio after alignment trim.")

    out_dir.mkdir(parents=True, exist_ok=True)
    n_train = int(round(usable * train_frac))
    n_val = int(round(usable * val_frac))
    n_test = usable - n_train - n_val
    splits = [
        ("train", 0, n_train),
        ("val", n_train, n_val),
        ("test", n_train + n_val, n_test),
    ]

    split_records = {}
    for name, rel_start, length in splits:
        if length <= 0:
            continue
        r_out = out_dir / f"{name}_input.wav"
        t_out = out_dir / f"{name}_target.wav"
        if mode == "aec":
            # AEC preserves original causal echo delay (lag = 0.0 on target)
            # and records the estimated echo delay separately.
            stream_aligned_split_wavs(
                ref_data, tgt_data, sr, ch_ref, ch_tgt,
                start_ref + rel_start, length, 0.0, False, r_out, t_out,
            )
        else:
            stream_aligned_split_wavs(
                ref_data, tgt_data, sr, ch_ref, ch_tgt,
                start_ref + rel_start, length, lag, inverted, r_out, t_out,
            )
        split_records[name] = {
            "originalStartFrame": int(start_ref + rel_start),
            "frames": int(length),
            "inputFile": r_out.name,
            "targetFile": t_out.name,
            "inputSha256": sha256_file(r_out),
            "targetSha256": sha256_file(t_out),
        }

    manifest = {
        "schemaVersion": 2,
        "mode": mode,
        "sampleRateHz": sr,
        "inputChannels": ch_ref,
        "targetChannels": ch_tgt,
        "normalizationApplied": False,
        "streamingChunkFrames": 65536,
        "alignment": {
            "measuredLagSamples": round(lag, 6),
            "measuredLagMicroseconds": round(lag / sr * 1e6, 4),
            "windowSpreadSamples": round(est["spreadSamples"], 6),
            "normalizedCorrelation": round(est["correlation"], 6),
            "minSidelobeRatio": round(est["minSidelobeRatio"], 4),
            "windowsAnalyzed": est["windowsAnalyzed"],
            "inverted": inverted,
            "targetAlignedInOutput": mode != "aec",
            "estimatedEchoDelaySamples": round(lag, 6) if mode == "aec" else None,
            "knownGroundTruthDelaySamples": known_delay_samples,
            "audioflowCalibration": af_info,
        },
        "trim": {
            "originalStartFrame": int(start_ref),
            "usableFrames": int(usable),
        },
        "splits": split_records,
    }
    (out_dir / "dataset.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return manifest


def self_test():
    """Verifies sub-microsecond alignment accuracy, streaming output, and invalid-input rejection."""
    sr = 48000
    n = sr * 3
    rng = np.random.default_rng(2026)
    # Realistic audio-band broadband signal (< 18 kHz @ 48 kHz) shifted by exact Fourier phase.
    raw = rng.standard_normal(n) * 0.15
    freqs = np.fft.rfftfreq(n, 1.0 / sr)
    spec = np.fft.rfft(raw) * (freqs < 18000.0)
    dry = np.fft.irfft(spec, n=n).astype(np.float32)

    true_lag = 14.37  # 299.375 us fractional delay
    wet = (
        -0.8 * np.fft.irfft(spec * np.exp(-2j * np.pi * freqs * true_lag / sr), n=n)
    ).astype(np.float32)

    af_bin = Path(__file__).resolve().parents[1] / "dist/Audioflow.app/Contents/MacOS/audioflow"
    with tempfile.TemporaryDirectory(prefix="af-dataset-test-") as tmp:
        root = Path(tmp)
        ref_wav = root / "dry.wav"
        tgt_wav = root / "wet.wav"
        wavfile.write(ref_wav, sr, dry)
        wavfile.write(tgt_wav, sr, wet)

        # 1. Valid NAM export + Audioflow cross-check
        nam = build_dataset(
            "nam", ref_wav, tgt_wav, root / "nam",
            audioflow_bin=af_bin if af_bin.exists() else None,
            known_delay_samples=true_lag,
        )
        got_lag = nam["alignment"]["measuredLagSamples"]
        err_us = abs(got_lag - true_lag) / sr * 1e6
        assert err_us < 1.0, f"Alignment residual {err_us:.3f} us exceeded 1 us"
        assert nam["alignment"]["inverted"] is True
        assert nam["normalizationApplied"] is False

        # Verify aligned train output matches dry amplitude * 0.8 (no normalization!)
        _, a_in = wavfile.read(root / "nam/train_input.wav")
        _, a_tg = wavfile.read(root / "nam/train_target.wav")
        residual = float(np.max(np.abs(a_tg[128:-128] - 0.8 * a_in[128:-128])))
        assert residual < 5e-4, f"Aligned waveform residual too large: {residual}"

        # 2. Valid AEC export preserves unshifted echo and labels estimatedEchoDelaySamples
        aec = build_dataset("aec", ref_wav, tgt_wav, root / "aec", known_delay_samples=true_lag)
        assert aec["alignment"]["targetAlignedInOutput"] is False
        assert abs(aec["alignment"]["estimatedEchoDelaySamples"] - true_lag) < 0.02

        # 3. Negative & integrity checks:
        #    - silent target rejected
        #    - boundary peak rejected
        #    - ambiguous dual-peak (target = dry + roll(dry, 24)) rejected
        #    - input aliasing (out_dir contains train_input.wav == ref) rejected without truncation
        #    - nonexistent --audioflow binary fails closed
        #    - AEC with negative lag (-256) and shorter target produces 0 fabricated trailing zeros
        silent_wav = root / "silent.wav"
        wavfile.write(silent_wav, sr, np.zeros(n, dtype=np.float32))
        rejected_silence = False
        try:
            build_dataset("nam", ref_wav, silent_wav, root / "bad_silent")
        except ValueError:
            rejected_silence = True
        assert rejected_silence, "Failed to reject silent target"

        rejected_boundary = False
        try:
            build_dataset("nam", ref_wav, tgt_wav, root / "bad_bound", max_lag_ms=0.2)
        except ValueError:
            rejected_boundary = True
        assert rejected_boundary, "Failed to reject boundary peak"

        # Ambiguous dual-peak signals at separations 2, 3, 24, and exact
        # search boundary (2400 @ 50 ms / 48 kHz), plus opposite-polarity echo:
        imp = np.zeros(n, dtype=np.float32)
        imp[sr // 2 :: sr // 10] = 0.8
        imp_ref = root / "imp_ref.wav"
        wavfile.write(imp_ref, sr, imp)
        rejected_duals = {}
        for sep in (2, 3, 24, 2400):
            dual_src = imp if sep in (2, 3, 2400) else dry
            dual_ref = imp_ref if sep in (2, 3, 2400) else ref_wav
            dual_wav = root / f"dual_{sep}.wav"
            wavfile.write(dual_wav, sr, (dual_src + np.roll(dual_src, sep)).astype(np.float32))
            rejected = False
            try:
                build_dataset("nam", dual_ref, dual_wav, root / f"bad_dual_{sep}")
            except ValueError:
                rejected = True
            assert rejected, f"Failed to reject ambiguous dual-peak signal at sep={sep}"
            rejected_duals[str(sep)] = rejected

        # Opposite-polarity 1-sample echo (dry - roll(dry, 1)) must also reject:
        opp_wav = root / "opp_echo.wav"
        wavfile.write(opp_wav, sr, (dry - np.roll(dry, 1)).astype(np.float32))
        rejected_opp = False
        try:
            build_dataset("nam", ref_wav, opp_wav, root / "bad_opp")
        except ValueError:
            rejected_opp = True
        assert rejected_opp, "Failed to reject opposite-polarity 1-sample echo"

        # Flat boxcar correlation plateaus (width 3 and 4, affected by FFT rounding) must reject:
        box_x = np.zeros(n, dtype=np.float32)
        box_y3 = np.zeros(n, dtype=np.float32)
        box_y4 = np.zeros(n, dtype=np.float32)
        box_x[48000:48003] = 1.0
        box_y3[48000:48005] = 1.0
        box_y4[48000:48006] = 1.0
        box_x_wav = root / "box_x.wav"
        box_y3_wav = root / "box_y3.wav"
        box_y4_wav = root / "box_y4.wav"
        wavfile.write(box_x_wav, sr, box_x)
        wavfile.write(box_y3_wav, sr, box_y3)
        wavfile.write(box_y4_wav, sr, box_y4)
        rejected_plateau3 = False
        try:
            build_dataset("nam", box_x_wav, box_y3_wav, root / "bad_plat3")
        except ValueError:
            rejected_plateau3 = True
        assert rejected_plateau3, "Failed to reject 3-sample flat correlation plateau"
        rejected_plateau4 = False
        try:
            build_dataset("nam", box_x_wav, box_y4_wav, root / "bad_plat4")
        except ValueError:
            rejected_plateau4 = True
        assert rejected_plateau4, "Failed to reject 4-sample flat correlation plateau"

        # Genuine exact 0.5-sample fractional delay must still be ACCEPTED (< 1 us):
        half_lag = 14.5
        half_wet = (
            0.8 * np.fft.irfft(spec * np.exp(-2j * np.pi * freqs * half_lag / sr), n=n)
        ).astype(np.float32)
        half_wav = root / "half_wet.wav"
        wavfile.write(half_wav, sr, half_wet)
        half_res = build_dataset("nam", ref_wav, half_wav, root / "half_ok")
        assert abs(half_res["alignment"]["measuredLagSamples"] - half_lag) / sr * 1e6 < 1.0

        # File-identity overwrite protection: exact alias, case alias, hardlink, symlink
        alias_dir = root / "alias"
        alias_dir.mkdir()
        alias_ref = alias_dir / "TRAIN_INPUT.wav"
        wavfile.write(alias_ref, sr, dry)
        orig_size = alias_ref.stat().st_size
        rejected_case_alias = False
        try:
            build_dataset("nam", alias_ref, tgt_wav, alias_dir, overwrite=True)
        except ValueError:
            rejected_case_alias = True
        assert rejected_case_alias and alias_ref.stat().st_size == orig_size, (
            "Failed to reject case-insensitive input alias under --overwrite"
        )

        hl_dir = root / "hardlink"
        hl_dir.mkdir()
        os.link(ref_wav, hl_dir / "train_input.wav")
        ref_orig_size = ref_wav.stat().st_size
        rejected_hardlink = False
        try:
            build_dataset("nam", ref_wav, tgt_wav, hl_dir, overwrite=True)
        except ValueError:
            rejected_hardlink = True
        assert rejected_hardlink and ref_wav.stat().st_size == ref_orig_size, (
            "Failed to reject hardlink input alias under --overwrite"
        )

        sym_dir = root / "symlink"
        sym_dir.mkdir()
        os.symlink(ref_wav, sym_dir / "train_input.wav")
        rejected_symlink = False
        try:
            build_dataset("nam", ref_wav, tgt_wav, sym_dir, overwrite=True)
        except ValueError:
            rejected_symlink = True
        assert rejected_symlink and ref_wav.stat().st_size == ref_orig_size, (
            "Failed to reject symlink input alias under --overwrite"
        )

        rejected_missing_af = False
        try:
            build_dataset("nam", ref_wav, tgt_wav, root / "bad_af", audioflow_bin=root / "no-such-bin")
        except FileNotFoundError:
            rejected_missing_af = True
        assert rejected_missing_af, "Failed to fail closed on missing --audioflow binary"

        # AEC negative lag (-256) with shorter target (n - 500 frames) -> zero fabricated trailing zeros!
        short_len = n - 500
        neg_tgt = np.roll(dry, -256)[:short_len].astype(np.float32)
        neg_wav = root / "neg_short.wav"
        wavfile.write(neg_wav, sr, neg_tgt)
        aec_neg = build_dataset("aec", ref_wav, neg_wav, root / "aec_neg")
        assert aec_neg["trim"]["originalStartFrame"] + aec_neg["trim"]["usableFrames"] <= short_len - 64

        print(
            json.dumps(
                {
                    "selfTest": "passed",
                    "namMeasuredLagSamples": round(got_lag, 5),
                    "namResidualMicroseconds": round(err_us, 4),
                    "halfSampleLagSamples": round(half_res["alignment"]["measuredLagSamples"], 5),
                    "alignedWaveformMaxResidual": round(residual, 6),
                    "audioflowLagSamples": (
                        round(nam["alignment"]["audioflowCalibration"]["lagSamples"], 5)
                        if nam["alignment"]["audioflowCalibration"]
                        else None
                    ),
                    "estimatedEchoDelaySamples": round(
                        aec["alignment"]["estimatedEchoDelaySamples"], 5
                    ),
                    "rejectedSilence": rejected_silence,
                    "rejectedBoundaryPeak": rejected_boundary,
                    "rejectedDualPeaks": rejected_duals,
                    "rejectedOppositeEcho": rejected_opp,
                    "rejectedFlatPlateau3": rejected_plateau3,
                    "rejectedFlatPlateau4": rejected_plateau4,
                    "rejectedCaseAlias": rejected_case_alias,
                    "rejectedHardlink": rejected_hardlink,
                    "rejectedSymlink": rejected_symlink,
                    "rejectedMissingAudioflow": rejected_missing_af,
                    "aecNegShortUsableFrames": aec_neg["trim"]["usableFrames"],
                },
                indent=2,
            )
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--mode", choices=["nam", "ir", "aec"], default="nam")
    parser.add_argument("--reference", type=Path)
    parser.add_argument("--target", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--max-lag-ms", type=float, default=50.0)
    parser.add_argument("--analysis-seconds", type=float, default=10.0)
    parser.add_argument("--audioflow", type=Path, default=None)
    parser.add_argument("--known-delay", type=float, default=None)
    parser.add_argument("--overwrite", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    if not (args.reference and args.target and args.out):
        parser.error("Provide --reference, --target, and --out (or --self-test).")
    manifest = build_dataset(
        args.mode,
        args.reference,
        args.target,
        args.out,
        max_lag_ms=args.max_lag_ms,
        analysis_seconds=args.analysis_seconds,
        audioflow_bin=args.audioflow,
        known_delay_samples=args.known_delay,
        overwrite=args.overwrite,
    )
    print(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()
