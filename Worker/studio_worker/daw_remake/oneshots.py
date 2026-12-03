"""Rank isolated hits by bleed and export sampler-ready references."""

import math
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import soundfile as sf

from .grid_lock import GUIDE_RATE
from .midi_extract import note_hint, pitch_label


TARGETS = {
    "kick": ("Kick", 0.12, 0.42),
    "snare": ("Snare", 0.085, 0.35),
    "hihat": ("Hi-Hat", 0.035, 0.19),
}


@dataclass(frozen=True)
class OneShot:
    role: str
    label: str
    path: Path
    onset_sec: float
    note_hint: str


def _read(audio, start, stop):
    audio.seek(start)
    return audio.read(max(0, stop - start), dtype="float32", always_2d=True)


def _power(audio, start, stop):
    samples = _read(audio, start, stop)
    return float(np.mean(samples * samples)) if samples.size else 0.0


def _strong_channel(samples):
    return samples[:, np.argmax(np.sum(samples * samples, axis=0))]


def _crossings(mono):
    return np.flatnonzero((mono[1:] * mono[:-1] < 0) | (mono[1:] == 0)) + 1


def _cut(audio, onset, next_onset, shortest, longest):
    rate = audio.samplerate
    peak = round(onset * rate)
    start = max(0, peak - round(0.018 * rate))
    stop = min(audio.frames, round((onset + longest) * rate), round((next_onset - 0.009) * rate))
    if stop <= peak + round(0.012 * rate):
        return None
    data = _read(audio, start, stop)
    envelope = np.max(np.abs(data), axis=1)
    maximum = float(envelope.max())
    if maximum <= 0:
        return None
    if stop < peak + shortest * rate and np.mean(envelope[-max(1, round(0.005 * rate)):]) > 0.1 * maximum:
        # The next hit would cut through this one's body. Try a more isolated hit.
        return None
    mono = _strong_channel(data)
    crossings = _crossings(mono)
    # An RMS onset can land on the loud body, several ms after a short
    # transient in either channel. Leave space for the fade before that attack.
    active = np.flatnonzero(envelope >= maximum * 0.013)
    earliest = min(peak - start, int(active[0]))
    pre_roll = crossings[crossings <= earliest - round(0.002 * rate)]
    left = int(pre_roll[-1]) if len(pre_roll) else 0
    tail = min(len(data) - 1, max(peak - start + round(shortest * rate),
                                 int(active[-1]) + round(0.007 * rate)))
    ends = crossings[(crossings >= tail - round(0.012 * rate)) & (crossings <= tail + round(0.012 * rate))]
    right = int(ends[np.argmin(np.abs(ends - tail))]) if len(ends) else tail
    hit = data[left:right + 1].copy()
    if len(hit) < 8:
        return None
    fade_in = min(len(hit) // 4, max(2, round(0.0015 * rate)))
    fade_out = min(len(hit) // 3, max(2, round(0.009 * rate)))
    if earliest - left < fade_in:
        # A hit at the file boundary may have no pre-roll. Insert the ramp
        # before its first sample so the attack retains its original amplitude.
        ramp = np.linspace(0, 1, fade_in, endpoint=False, dtype=np.float32)[:, None]
        hit = np.concatenate((ramp * hit[:1], hit))
    else:
        hit[:fade_in] *= np.linspace(0, 1, fade_in, dtype=np.float32)[:, None]
    hit[-fade_out:] *= np.cos(np.linspace(0, np.pi / 2, fade_out, dtype=np.float32))[:, None] ** 2
    hit[-1] = 0
    return hit


def _fundamental(samples, rate):
    mono = _strong_channel(samples)
    if len(mono) < rate * 0.045:
        return None
    # Discard the first few milliseconds of click and taper the decaying body.
    body = mono[round(0.012 * rate):]
    size = 1 << (len(body) * 8 - 1).bit_length()
    power = np.abs(np.fft.rfft((body - body.mean()) * np.hanning(len(body)), n=size)) ** 2
    lo = math.ceil(23 * size / rate)
    hi = round(180 * size / rate)
    if hi <= lo:
        return None
    index = int(np.argmax(power[lo:hi])) + lo
    if power[index] <= 0:
        return None
    # Prefer a credible lower fundamental under a strong harmonic.
    from scipy.signal import find_peaks

    peaks, _ = find_peaks(power[lo:index + 1])
    for candidate in peaks + lo:
        multiple = index / candidate
        if abs(multiple - round(multiple)) < 0.07 and power[candidate] > power[index] * 0.22:
            index = int(candidate)
            break
    a, b, c = np.log(np.maximum(power[index - 1:index + 2], 1e-24))
    delta = 0.5 * (a - c) / (a - 2 * b + c) if a - 2 * b + c else 0
    return (index + np.clip(delta, -0.5, 0.5)) * rate / size


def extract_oneshots(stems, hits, directory, check=lambda: None):
    import soxr

    directory.mkdir(parents=True, exist_ok=True)
    shots = []
    with ExitStack() as stack:
        audio = {stem: stack.enter_context(sf.SoundFile(path)) for stem, path in stems.items()
                 if stem != "drums"}
        for stem, (name, shortest, longest) in TARGETS.items():
            source = audio[stem]
            rate = source.samplerate
            events = hits[stem]
            peak = max((rms for _, _, rms in events), default=1)
            candidates = []
            for index, (onset, _, rms) in enumerate(events):
                check()
                if rms < 0.12 * peak:
                    continue
                start = max(0, round((onset - 0.005) * rate))
                stop = min(source.frames, round((onset + 0.055) * rate))
                attack = _read(source, start, stop)
                if not attack.size:
                    continue
                target_power = float(np.mean(attack * attack))
                mono_power = float(np.mean(attack.mean(axis=1) ** 2))
                pre_power = _power(source, max(0, start - round(0.035 * rate)), start)
                leak = sum(_power(neighbor, start, stop) for role, neighbor in audio.items() if role != stem)
                score = target_power / (leak + 0.0025 * peak**2)
                score *= mono_power / max(target_power + 4 * pre_power, 1e-12)
                candidates.append((score, index))
            count = 0
            for _, index in sorted(candidates, key=lambda pair: (-pair[0], pair[1])):
                onset = events[index][0]
                following = events[index + 1][0] if index + 1 < len(events) else float("inf")
                last_allowed = min(source.frames / rate + 0.009, following)
                samples = _cut(source, onset, last_allowed, shortest, longest)
                if samples is None or not np.any(samples):
                    continue
                # If stereo fold-down loses over 12 dB, preserve the stronger
                # original channel as dual mono. Leave ordinary stereo intact.
                if np.mean(samples.mean(axis=1) ** 2) < 10 ** (-12 / 10) * np.mean(samples * samples):
                    samples = np.repeat(_strong_channel(samples)[:, None], samples.shape[1], axis=1)
                if rate != GUIDE_RATE:
                    samples = soxr.resample(samples, rate, GUIDE_RATE, quality="HQ")
                samples[[0, -1]] = 0
                samples *= (10 ** (-1 / 20)) / np.max(np.abs(samples))
                count += 1
                hint = ""
                suffix = ""
                if stem == "kick" and (hz := _fundamental(samples, GUIDE_RATE)):
                    pitch = round(69 + 12 * np.log2(hz / 440))
                    hint = note_hint(pitch, hz)
                    suffix = f"_{round(hz)}Hz_{pitch_label(pitch)}"
                filename = f"{name.replace('-', '')}_{count}{suffix}.wav"
                path = directory / filename
                sf.write(path, samples, GUIDE_RATE, subtype="FLOAT")
                shots.append(OneShot(f"{stem}_shot", f"{name} {count}", path, onset, hint))
                if count == 3:
                    break
    return shots
