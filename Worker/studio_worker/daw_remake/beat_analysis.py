"""Onset-based variable-tempo tracking for fast selection before separation."""

import math

import numpy as np
import soundfile as sf
from scipy.signal import butter, correlate, sosfilt

from .grid_lock import _nearest


HOP_SEC = 0.01


def features(source):
    """Measure broadband energy, low accents and upper percussion on a 10 ms clock."""
    power = []
    bass_power = []
    high_power = []
    with sf.SoundFile(source) as audio:
        hop = round(audio.samplerate * HOP_SEC)
        band = butter(2, (36, 145), btype="bandpass", fs=audio.samplerate, output="sos").astype("float32")
        state = np.zeros((len(band), 2), dtype="float32")
        treble = butter(2, min(2400, audio.samplerate * .4), btype="highpass",
                        fs=audio.samplerate, output="sos").astype("float32")
        treble_state = np.zeros((len(treble), 2, audio.channels), dtype="float32")
        for data in audio.blocks(blocksize=300 * hop, dtype="float32", always_2d=True):
            mono = data.mean(axis=1)
            low, state = sosfilt(band, mono, zi=state)
            high, treble_state = sosfilt(treble, data, axis=0, zi=treble_state)
            for values, target in ((np.mean(data * data, axis=1), power), (low * low, bass_power),
                                   (np.mean(high * high, axis=1), high_power)):
                padded = np.pad(values, (0, -len(values) % hop))
                target.append(padded.reshape(-1, hop).mean(axis=1))
    return np.concatenate(power), np.concatenate(bass_power), np.concatenate(high_power)


def _percussion_period(onsets):
    """Find a recurring upper-band pulse independently of syncopated bass attacks."""
    # Score the pulse, half bar and bar in separate eight-second windows.
    # Requiring agreement avoids forcing a fixed prior on rubato or tempo changes.
    lags = np.arange(25, 101)
    scores = []
    for start in range(0, len(onsets) - 799, 800):
        window = onsets[start:start + 800]
        centered = window - window.mean()
        ac = correlate(centered, centered, method="fft")[len(centered) - 1:]
        if ac[0] > 1e-6:
            scores.append((ac[lags] + .5 * ac[2 * lags] + .25 * ac[4 * lags]) / ac[0])
    if len(scores) >= 3:
        scores = np.asarray(scores)
        typical = np.median(scores, axis=0)
        strongest = int(typical.argmax())
        supported = scores[:, strongest] >= .75 * scores.max(axis=1)
        if typical[strongest] >= .4 and np.mean(supported) >= 2 / 3:
            return int(lags[strongest])
    return None


def _rise(power):
    level = np.sqrt(power)
    return np.maximum(0, level - np.pad(level, (2, 0))[:-2])


def short_accelerations(beats):
    """Find isolated runs of faster intervals bounded by the usual pulse."""
    intervals = np.diff(beats)
    if len(intervals) < 8:
        return []
    ratios = intervals / max(float(np.median(intervals)), 1e-6)
    fast = (ratios >= .65) & (ratios <= .90)
    edges = np.flatnonzero(np.diff(np.r_[False, fast, False]))
    return [(start, stop) for start, stop in edges.reshape(-1, 2)
            if 4 <= stop - start <= 16 and start > 0 and stop < len(ratios)
            and .90 < ratios[start - 1] < 1.15 and .90 < ratios[stop] < 1.15]


def reconcile_pulses(beats, downbeats, reference):
    """Repair a dotted-pulse excursion only when independent transients span it."""
    if len(reference) < 8 or not len(downbeats) or len(beats) < 8:
        return beats, downbeats
    period = float(np.median(np.diff(beats)))
    ref_period = float(np.median(np.diff(reference)))
    if ref_period <= 0:
        return beats, downbeats
    ratio = period / ref_period
    stride = round(ratio)
    if stride not in (1, 2) or abs(ratio / stride - 1) > .08:
        return beats, downbeats
    corrected = list(beats)
    for start, stop in reversed(short_accelerations(beats)):
        left, right = (_nearest(reference, beats[i]) for i in (start, stop))
        count, remainder = divmod(right - left, stride)
        if remainder or not 2 <= count < stop - start:
            continue
        if max(abs(reference[j] - beats[i]) for j, i in ((left, start), (right, stop))) > .15 * period:
            continue
        local_period = (reference[right] - reference[left]) / count
        if abs(local_period / period - 1) <= .08:
            corrected[start + 1:stop] = reference[left + stride:right:stride]
    if len(corrected) == len(beats):
        return beats, downbeats
    first = _nearest(corrected, downbeats[0])
    return corrected, [downbeats[0], *corrected[first + 4::4]]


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
    energy, bass, high = features(source)
    result = {"energy": energy.tolist(), "beats": [], "downbeats": []}
    if not track:
        return result
    broadband = _rise(energy) + _rise(bass)
    onset = broadband
    if len(onset) < 20 or onset.max(initial=0.0) < 0.0002:
        if beat_offset is not None:
            result["downbeats"] = [beat_offset]
        return result
    from librosa.beat import beat_track
    from librosa.feature import tempo

    # Constrain the local tempo prior without forcing the tracker to a constant
    # period. The path still follows the actual onset times.
    bright = np.log1p(100 * np.sqrt(high))
    high_onsets = np.maximum(0, bright - np.pad(bright, (2, 0))[:-2])
    period = _percussion_period(high_onsets) if bpm is None else None
    if period is not None:
        local_bpm = 60 / (period * HOP_SEC)
        # Scale the two onset envelopes before combining them. A loud 808
        # should not pull the detected quarter note onto a dotted accent.
        upper = max(float(np.quantile(high_onsets, .95)), 1e-6)
        lower = max(float(np.quantile(onset, .95)), 1e-6)
        onset = high_onsets / upper + .35 * onset / lower
    else:
        local_bpm = tempo(onset_envelope=onset, sr=100, hop_length=1, start_bpm=float(bpm or 120),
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
        weights = [max(float(accent[max(0, frame - 2):frame + 8].max(initial=0)), float(broadband[frame]) / 3)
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
