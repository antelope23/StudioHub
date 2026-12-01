"""Onset-based variable-tempo tracking for fast selection before separation."""

import math

import numpy as np
import soundfile as sf
from scipy.signal import butter, sosfilt

from .grid_lock import _nearest


HOP_SEC = 0.01


def features(source):
    """Measure broadband energy and low drum accents on a 10 ms clock."""
    power = []
    bass_power = []
    with sf.SoundFile(source) as audio:
        hop = round(audio.samplerate * HOP_SEC)
        band = butter(2, (36, 145), btype="bandpass", fs=audio.samplerate, output="sos").astype("float32")
        state = np.zeros((len(band), 2), dtype="float32")
        for data in audio.blocks(blocksize=300 * hop, dtype="float32", always_2d=True):
            mono = data.mean(axis=1)
            low, state = sosfilt(band, mono, zi=state)
            for values, target in ((np.mean(data * data, axis=1), power), (low * low, bass_power)):
                padded = np.pad(values, (0, -len(values) % hop))
                target.append(padded.reshape(-1, hop).mean(axis=1))
    return np.concatenate(power), np.concatenate(bass_power)


def _rise(power):
    level = np.sqrt(power)
    return np.maximum(0, level - np.pad(level, (2, 0))[:-2])


def refine_attack(source, estimate):
    with sf.SoundFile(source) as audio:
        first = max(0, round((estimate - 0.018) * audio.samplerate))
        last = min(len(audio), round((estimate + 0.065) * audio.samplerate))
        audio.seek(first)
        wave = np.max(np.abs(audio.read(last - first, dtype="float32", always_2d=True)), axis=1)
        if not len(wave):
            return estimate
        loud = np.flatnonzero(wave >= max(0.001, 0.05 * float(np.max(wave))))
        if len(loud) and loud[0] >= 0.008 * audio.samplerate:
            return (first + int(loud[0])) / audio.samplerate
    return estimate


def analyze(source, bpm=None, beat_offset=None, track=True):
    energy, bass = features(source)
    result = {"energy": energy.tolist(), "beats": [], "downbeats": []}
    if not track:
        return result
    onset = _rise(energy) + _rise(bass)
    if len(onset) < 20 or onset.max(initial=0.0) < 0.0002:
        if beat_offset is not None:
            result["downbeats"] = [beat_offset]
        return result
    from librosa.beat import beat_track
    from librosa.feature import tempo

    # Constrain the local tempo prior without forcing the tracker to a constant
    # period. The path still follows the actual onset times.
    prior = float(bpm or 120)
    local_bpm = tempo(onset_envelope=onset, sr=100, hop_length=1, start_bpm=prior,
                      std_bpm=0.65, max_tempo=240, ac_size=5.0, aggregate=None)
    _, frames = beat_track(onset_envelope=onset, sr=100, hop_length=1, bpm=local_bpm, trim=False)
    threshold = max(0.0002, float(onset.max()) * 0.04)
    strong = np.flatnonzero(onset >= threshold)
    first_onset = int(strong[0])
    frames = [int(frame) for frame in frames if first_onset - 3 <= frame <= strong[-1] + 8]
    if len(frames) < 2:
        result["downbeats"] = [float(beat_offset) if beat_offset is not None
                               else refine_attack(source, first_onset * HOP_SEC)]
        return result

    # Recover a pickup downbeat missed at the start of the dynamic program.
    period = float(np.median(np.diff(frames)))
    if 0.65 * period <= frames[0] - first_onset <= 1.35 * period:
        frames.insert(0, first_onset)
    mapped = []
    for frame in frames:
        left, right = max(0, frame - 4), min(len(onset), frame + 5)
        closest = left + int(np.argmax(onset[left:right]))
        snap = closest if onset[closest] >= threshold else frame
        if not mapped or snap - mapped[-1] >= 16:
            mapped.append(snap)
    if not mapped:
        return result
    beat_times = [round(frame * HOP_SEC, 6) for frame in mapped]
    if beat_offset is None:
        accent = _rise(bass)
        weights = [max(float(accent[max(0, frame - 2):frame + 8].max(initial=0)), float(onset[frame]) / 3)
                   for frame in mapped]
        # Use meter accents when there are two bars of evidence. A flat accent
        # profile keeps the first attack as the origin.
        phase = 0
        if len(weights) >= 8:
            scores = [float(np.mean(weights[i::4])) for i in range(4)]
            if max(scores) > 1.3 * scores[0]:
                phase = int(np.argmax(scores))
        origin = refine_attack(source, beat_times[phase])
        beat_times[phase] = origin
    else:
        origin = float(beat_offset)
        phase = _nearest(beat_times, origin)
    result["beats"] = beat_times
    result["downbeats"] = [origin, *(beat for beat in beat_times[phase + 4::4] if beat > origin)]
    return result
