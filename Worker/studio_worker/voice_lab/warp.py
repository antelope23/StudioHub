"""SPEC_V3 WarpMaps, Signalsmith rendering and a pitch-preserving fallback."""

import json
import math
from pathlib import Path

import numpy as np
from scipy import fft, signal

from .audio import SAMPLE_RATE, read_mono, write_wav
from .choir import perlin
from .models import VoiceLabError
from .pitch import F0_RATE


KINDS = {"vowel", "consonant", "breath"}


def validate_warp_map(warp, frames, sample_rate=SAMPLE_RATE):
    if not isinstance(warp, list) or len(warp) < 2:
        raise ValueError("WarpMap requires at least two anchors.")
    times = (-1.0, -1.0)
    samples = [(-1, -1)]
    for anchor in warp:
        if not isinstance(anchor, dict) or set(anchor) != {"src_sec", "dst_sec", "kind"}:
            raise ValueError("A WarpMap anchor requires src_sec, dst_sec and kind.")
        if not isinstance(anchor["kind"], str) or anchor["kind"] not in KINDS:
            raise ValueError("Unknown WarpMap articulation.")
        point = anchor["src_sec"], anchor["dst_sec"]
        if any(type(sec) not in (int, float) or not math.isfinite(sec) or sec < 0 for sec in point):
            raise ValueError("WarpMap times must be finite, nonnegative seconds.")
        if point[0] > frames / sample_rate:
            raise ValueError("WarpMap source time exceeds the clip length.")
        ticks = tuple(math.floor(sec * sample_rate + .5) for sec in point)
        if any(a <= b for a, b in zip(point, times)) or any(a <= b for a, b in zip(ticks, samples[-1])):
            raise ValueError("WarpMap time must increase in both seconds and samples.")
        samples.append(ticks)
        times = point
    if warp[-1]["kind"] != warp[-2]["kind"]:
        raise ValueError("The final WarpMap anchor must repeat the preceding kind.")
    return samples[1:]


def build_warp_map(frames, kinds, *, vowel_ms, consonant_ms, seed):
    hop = SAMPLE_RATE // F0_RATE
    kinds = np.asarray(kinds)
    if not frames or kinds.shape != ((frames + hop - 1) // hop,):
        raise ValueError("Articulation does not match the audio grid.")
    boundaries = np.flatnonzero(np.r_[True, kinds[1:] != kinds[:-1]])
    interior = np.arange(18, len(kinds), 18)
    indices = np.union1d(boundaries, interior)
    source = np.r_[indices * hop, frames]
    current = kinds[indices]
    previous = kinds[np.maximum(indices - 1, 0)]
    roomy = (current == "vowel") & (previous == "vowel")
    amounts = np.r_[np.where(roomy, vowel_ms, consonant_ms), 0] * SAMPLE_RATE / 1000
    rng = np.random.default_rng(seed)
    # Slow drift plus an independent starting phase for each layer.
    seconds = source / SAMPLE_RATE
    drift = perlin(seconds + rng.uniform(0, 3), rng.uniform(.75, 1.25), rng)
    offsets = np.rint(drift * amounts).astype(int)
    offsets[0] = offsets[-1] = 0
    # Keep each segment close to unity speed, including very short consonants.
    for index in range(1, len(offsets)):
        room = int(.3 * (source[index] - source[index - 1]))
        offsets[index] = np.clip(offsets[index], offsets[index - 1] - room, offsets[index - 1] + room)
        offsets[index] = np.clip(offsets[index], -int(amounts[index]), int(amounts[index]))
    for index in range(len(offsets) - 2, -1, -1):
        room = int(.3 * (source[index + 1] - source[index]))
        offsets[index] = np.clip(offsets[index], offsets[index + 1] - room, offsets[index + 1] + room)

    warp = [{"src_sec": int(src) / SAMPLE_RATE, "dst_sec": int(dst) / SAMPLE_RATE, "kind": str(kind)}
            for src, dst, kind in zip(source, source + offsets, np.append(current, current[-1]), strict=True)]
    validate_warp_map(warp, frames)
    return warp


def _time_stretch(audio, points):
    """Waveform-similarity overlap-add. The map sets time and each grain keeps its pitch."""
    source, target = np.asarray(points).T
    first, last = target[[0, -1]]
    if np.all(source - source[0] == target - first):
        return np.pad(audio[source[0]:source[-1]], (first, 0))

    size = round(.032 * SAMPLE_RATE)
    hop = size // 2
    search = round(.006 * SAMPLE_RATE)
    cut = audio[source[0]:source[-1]]
    read = np.pad(cut, (search, size + search))
    output = np.zeros(last - first + size, dtype=np.float32)
    fade = np.square(np.sin(np.linspace(0, np.pi / 2, hop, dtype=np.float32)))
    for frame in range(0, last - first, hop):
        guess = round(float(np.interp(frame + first, target, source))) - source[0]
        if not frame:
            output[:size] = read[search:search + size]
            continue
        head = output[frame:frame + hop]
        window = read[guess:guess + hop + 2 * search]
        score = signal.correlate(window, head, mode="valid", method="fft")
        energy = np.cumsum(np.r_[0.0, np.square(window)], dtype=np.float64)
        score /= np.sqrt(np.maximum(energy[hop:] - energy[:-hop], 1e-10)).astype(np.float32)
        # Prefer the requested position when multiple periods are equally plausible.
        score -= np.max(np.abs(score)) * .035 * np.abs(np.linspace(-1, 1, len(score), dtype=np.float32))
        position = guess + (int(np.argmax(score)) if np.any(score) else search)
        segment = read[position:position + size]
        head += fade * (segment[:hop] - head)
        output[frame + hop:frame + size] = segment[hop:]
    return np.pad(output[:last - first], (first, 0))


def _formants(audio, semitones):
    if not semitones:
        return audio
    size = 2048
    padded = np.pad(audio, (0, max(0, size - len(audio))))
    frequencies, _, spectrum = signal.stft(padded, fs=SAMPLE_RATE, nperseg=size, noverlap=1536)
    warp = np.arange(len(frequencies), dtype=np.float32) / np.float32(2 ** (semitones / 12))
    warp = warp.clip(0, len(frequencies) - 1)
    low = warp.astype(int)
    fraction = (warp - low).astype(np.float32)[:, None]
    high = np.minimum(low + 1, len(frequencies) - 1)
    for start in range(0, spectrum.shape[1], 256):
        frames = spectrum[:, start:start + 256]
        log_mag = np.log(np.maximum(np.abs(frames), np.float32(1e-6)))
        cepstrum = fft.irfft(log_mag, axis=0)
        cepstrum[35:-34] = 0
        envelope = fft.rfft(cepstrum, axis=0).real
        offset = envelope[low] * (1 - fraction) + envelope[high] * fraction - envelope
        frames *= np.exp(np.clip(offset, -.6, .6))
    _, rendered = signal.istft(spectrum, fs=SAMPLE_RATE, nperseg=size, noverlap=1536)
    return rendered[:len(audio)].astype(np.float32, copy=False)


def stretch_fallback(audio, warp, *, formant_st):
    points = validate_warp_map(warp, len(audio))
    return _formants(_time_stretch(audio, points), formant_st)


def render_warp(audio, warp, formant_st, work_dir: Path, runtime):
    points = validate_warp_map(warp, len(audio))
    executable = runtime.optional_executable("bin/studio-stretch-cli")
    if executable:
        source = write_wav(work_dir / "unwarped.wav", audio)
        destination = work_dir / "warped.wav"
        warp_file = work_dir / "warp.json"
        warp_file.write_text(json.dumps(warp, allow_nan=False), encoding="utf-8")
        status = runtime.command([executable, "--input", source, "--output", destination,
                                  "--warp-map", warp_file, "--vocal-mode", "--formant-factor",
                                  str(2 ** (formant_st / 12))], work_dir, quiet_stdout=True)
        if status == 0:
            try:
                runtime.check_wav(destination, SAMPLE_RATE, points[-1][1], channels=1)
                return read_mono(destination)
            except VoiceLabError as error:
                if error.code != "stage_failed":
                    raise
                runtime.warning("stretch_fallback", str(error))
        else:
            runtime.warning("stretch_fallback", f"studio-stretch-cli exited with code {status}.")
    return stretch_fallback(audio, warp, formant_st=formant_st)
