"""Render a WarpMap with Signalsmith or a streaming, channel-linked phase vocoder."""

import os
import subprocess
import tempfile
from contextlib import nullcontext
from pathlib import Path

import numpy as np
import soundfile as sf
from scipy import fft, signal

from .audio import BLOCK, centered_read, wav_info
from .runtime import check_memory, run_child
from .warp import AlignmentError, WarpMap, sample_frame


def render(source: Path, warp_path: Path, output: Path, *, ssd_root: Path, check_cancelled=lambda: None) -> Path:
    """Render float32 WAV at the source rate, atomically, without overwriting."""
    source, warp_path, output = Path(source), Path(warp_path), Path(output)
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    info = wav_info(source)
    check_memory(12 * warp_path.stat().st_size)
    warp = WarpMap.read(warp_path)
    src, dst = warp.frames(info.samplerate, info.frames)
    binary = Path(ssd_root) / "bin" / "studio-stretch-cli"
    with tempfile.TemporaryDirectory(prefix="stretch-", dir=output.parent) as directory:
        scratch = Path(directory)
        pending = scratch / "output.wav"
        native = None
        if binary.is_file() and os.access(binary, os.X_OK):
            native = _render_cli(binary, source, warp, info, dst, scratch, check_cancelled)
        if native is None:
            _render_python(source, pending, src, dst, check_cancelled)
        else:
            pending = _finish_native(source, native, pending, src, dst, check_cancelled)
        _check_output(pending, info, dst)
        check_cancelled()
        check_memory()
        os.link(pending, output)
    return output


def _check_output(path, source_info, destination_frames):
    try:
        result = wav_info(path)
    except AlignmentError as exc:
        raise AlignmentError("stage_failed", f"Renderer produced no valid WAV: {exc}") from exc
    if (result.samplerate, result.channels, result.subtype, result.frames) != (
            source_info.samplerate, source_info.channels, "FLOAT", destination_frames[-1]):
        raise AlignmentError("stage_failed", "Renderer returned WAV data outside the CLI contract.")


def _render_cli(binary, source, warp, info, dst, scratch, check_cancelled):
    # The external renderer may hold complete input and output buffers.
    check_memory(16 * info.channels * (info.frames + int(dst[-1])))
    checked_map = scratch / "anchors.json"
    pending = scratch / "native.wav"
    warp.write(checked_map)
    code = run_child([str(binary), "--input", str(source), "--warp-map", str(checked_map),
                      "--output", str(pending), "--vocal-mode"], check_cancelled)
    if code == 2:
        # Recognize the pre-WarpMap build without depending on a help flag in the v3 contract.
        with (scratch / "usage.txt").open("w+b") as usage:
            status = run_child([str(binary), "--help"], check_cancelled, stdout=usage, stderr=subprocess.STDOUT)
            usage.seek(0)
            flags = usage.read(16_384)
        if status == 0 and b"INPUT OUTPUT.wav" in flags and b"--time" in flags and b"--warp-map" not in flags:
            return None
    if code:
        error = "invalid_warp_map" if code == 2 else "stage_failed"
        raise AlignmentError(error, f"studio-stretch-cli exited with status {code}.")
    _check_output(pending, info, dst)
    return pending


def _finish_native(source, native, pending, src, dst, check_cancelled):
    spans = _unit_ranges(src, dst)
    rewrite = bool(spans) or dst[0] > 0
    with sf.SoundFile(source) as audio, sf.SoundFile(native) as generated:
        target = (sf.SoundFile(pending, "w", audio.samplerate, audio.channels, format="WAV", subtype="FLOAT")
                  if rewrite else nullcontext())
        with target as output:
            first = 0
            fade = max(1, sample_frame(0.006, audio.samplerate))
            for block in generated.blocks(blocksize=BLOCK, dtype="float32", always_2d=True):
                check_cancelled()
                check_memory()
                if not np.isfinite(block).all():
                    raise AlignmentError("stage_failed", "studio-stretch-cli returned nonfinite WAV samples.")
                if rewrite:
                    at = output.tell()
                    first = _copy_unit_ranges(audio, block, at, spans, first, fade, src)
                    block[:max(0, min(len(block), int(dst[0]) - at))] = 0
                    _write_finite(output, block)
    return pending if rewrite else native


def _render_python(source, pending, src, dst, check_cancelled):
    with sf.SoundFile(source) as audio, sf.SoundFile(
            pending, "w", audio.samplerate, audio.channels, format="WAV", subtype="FLOAT") as out:
        remaining = int(dst[0])
        zero = np.zeros((min(BLOCK, remaining), audio.channels), dtype=np.float32)
        while remaining:
            check_cancelled()
            out.write(zero[:remaining])
            remaining -= len(zero[:remaining])
        if np.array_equal(np.diff(src), np.diff(dst)):
            audio.seek(int(src[0]))
            remaining = int(src[-1] - src[0])
            while remaining:
                check_cancelled()
                block = audio.read(min(remaining, BLOCK), dtype="float32", always_2d=True)
                if not len(block):
                    raise AlignmentError("stage_failed", "Source WAV ended before its last anchor.")
                _write_finite(out, block)
                remaining -= len(block)
            return
        _stretch(audio, out, src, dst, check_cancelled)


def _write_finite(output, block):
    if not np.isfinite(block).all():
        raise AlignmentError("stage_failed", "Renderer encountered nonfinite WAV samples.")
    output.write(block)


def _unit_ranges(src, dst):
    spans = []
    for idx in np.flatnonzero(np.diff(src) == np.diff(dst)):
        start, end, offset = int(dst[idx]), int(dst[idx + 1]), int(src[idx] - dst[idx])
        if spans and spans[-1][1] == start:
            spans[-1] = (spans[-1][0], end, offset)
        else:
            spans.append((start, end, offset))
    return spans


def _copy_unit_ranges(audio, block, at, spans, first, fade, src):
    """Keep 1:1 intervals sample-exact and crossfade only outside them."""
    end = at + len(block)
    while first < len(spans) and spans[first][1] + fade <= at:
        first += 1
    for i in range(first, len(spans)):
        left, right, offset = spans[i]
        if left - fade >= end:
            break
        lo = max(at, left - fade, (spans[i - 1][1] + left) // 2 if i else at)
        hi = min(end, right + fade, (right + spans[i + 1][0]) // 2 if i + 1 < len(spans) else end)
        if lo < hi:
            timeline = np.arange(lo, hi)
            weight = np.sin(np.pi / 2 * np.clip(1 + np.minimum(timeline - left, right - 1 - timeline) / fade,
                                               0, 1)) ** 2
            direct = centered_read(audio, lo + offset, hi + offset, lower=int(src[0]), upper=int(src[-1]))
            section = block[lo - at:hi - at]
            section *= (1 - weight[:, None]).astype(np.float32)
            section += direct * weight[:, None].astype(np.float32)
    return first


def _stretch(audio, output, src, dst, check_cancelled):
    rate = audio.samplerate
    window_size = max(8, sample_frame(0.05, rate))
    hop = max(1, sample_frame(0.015, rate))
    check_memory(128 * window_size)
    half = window_size // 2
    window = signal.windows.hann(window_size, sym=False).astype(np.float32)
    window_power = window**2
    overlap = np.zeros((window_size, audio.channels), dtype=np.float32)
    weights = np.zeros(window_size, dtype=np.float32)
    omega = (2 * np.pi * np.arange(window_size // 2 + 1) / window_size).astype(np.float32)
    bins = np.arange(len(omega))
    previous = previous_pos = previous_magnitude = None
    correction = np.zeros_like(omega)
    spans = _unit_ranges(src, dst)
    span_index = 0
    fade = max(1, sample_frame(0.006, rate))
    end = int(dst[-1])
    final_ratio = (src[-1] - src[-2]) / (dst[-1] - dst[-2])
    for iteration, center in enumerate(range(int(dst[0]), end + half, hop)):
        if iteration % 128 == 0:
            check_cancelled()
            check_memory()
        if center <= end:
            position = np.interp(center, dst, src)
        else:
            position = src[-1] + (center - end) * final_ratio
        position = int(np.floor(position + 0.5))
        frame = centered_read(audio, position - half, position - half + window_size,
                              lower=int(src[0]), upper=int(src[-1]))
        spectrum = fft.rfft(frame * window[:, None], axis=0)
        magnitude = np.abs(spectrum).sum(axis=1)
        if previous is not None:
            step = position - previous_pos
            flux = np.maximum(0, magnitude - previous_magnitude).sum()
            if flux > 0.70 * max(1e-12, magnitude.sum()):
                correction.fill(0)
            else:
                if step:
                    cross = np.sum(spectrum * previous.conj(), axis=1)
                    deviation = np.angle(cross * np.exp(-1j * omega * step))
                else:
                    deviation = np.zeros_like(omega)
                correction += omega * (hop - step) + deviation * (hop / max(1, step) - 1)
                correction = (correction + np.pi) % (2 * np.pi) - np.pi
                # Share the nearest spectral peak's phase correction across bins and channels.
                peaks = signal.find_peaks(magnitude, height=magnitude.max() * 0.02)[0]
                if peaks.size:
                    boundaries = (peaks[:-1] + peaks[1:]) // 2
                    correction = correction[peaks[np.searchsorted(boundaries, bins)]]
        previous, previous_pos, previous_magnitude = spectrum, position, magnitude
        overlap += fft.irfft(spectrum * np.exp(1j * correction[:, None]), n=window_size, axis=0) * window[:, None]
        weights += window_power
        out_start = center - half
        start = max(0, int(dst[0]) - out_start)
        stop = min(hop, end - out_start)
        if start < stop:
            block = overlap[start:stop] / np.maximum(weights[start:stop, None], 1e-7)
            span_index = _copy_unit_ranges(audio, block, out_start + start, spans, span_index, fade, src)
            _write_finite(output, block)
        overlap[:-hop] = overlap[hop:]
        overlap[-hop:] = 0
        weights[:-hop] = weights[hop:]
        weights[-hop:] = 0
