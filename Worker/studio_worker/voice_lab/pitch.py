"""Confidence-gated F0 on a shared 100 Hz timeline."""

from dataclasses import dataclass

import numpy as np
from scipy.ndimage import median_filter

from .audio import hann_in


F0_RATE = 100
CONFIDENCE_THRESHOLD = .5


def mask_f0(f0, confidence) -> np.ndarray:
    frequency = np.asarray(f0, dtype=np.float32)
    score = np.asarray(confidence)
    if frequency.ndim != 1 or frequency.shape != score.shape:
        raise ValueError("F0 and confidence must have matching one-dimensional shapes.")
    voiced = np.isfinite(frequency) & (frequency > 0) & np.isfinite(score) & (score >= CONFIDENCE_THRESHOLD)
    return np.where(voiced, frequency, np.float32(0))


def whisper_gain(audio: np.ndarray) -> float:
    peak = float(np.max(np.abs(audio)))
    rms = float(np.sqrt(np.mean(np.square(audio))))
    if rms == 0 or rms >= 10 ** (-35 / 20):
        return 1.0
    return max(1.0, min(10 ** (-27 / 20) / rms, .95 / peak))


def sample_f0(f0, times, output_times) -> np.ndarray:
    """Interpolate log pitch within voiced regions and keep unvoiced regions discrete."""
    f0 = np.asarray(f0, dtype=np.float32)
    times = np.asarray(times, dtype=np.float64)
    output_times = np.asarray(output_times, dtype=np.float64)
    if f0.size != times.size or f0.ndim != 1 or times.ndim != 1:
        raise ValueError("Malformed F0 timeline.")
    if not len(f0):
        return np.zeros(output_times.shape, dtype=np.float32)
    if not np.isfinite(times).all() or np.any(np.diff(times) <= 0):
        raise ValueError("F0 frame times must increase.")
    right = np.searchsorted(times, output_times).clip(0, len(times) - 1)
    left = (right - 1).clip(0, len(times) - 1)
    position = np.divide(output_times - times[left], times[right] - times[left],
                         out=np.zeros_like(output_times), where=right != left).clip(0, 1).astype(np.float32)
    a, b = f0[left], f0[right]
    result = np.where(position < .5, a, b)
    blend = (a > 0) & (b > 0) & (position > 0) & (position < 1)
    result[blend] = a[blend] * np.exp2(position[blend] * np.log2(b[blend] / a[blend]))
    return result


def merge_f0(plan, padded_tracks) -> np.ndarray:
    """Crossfade agreeing notes while retaining hard voiced/unvoiced decisions."""
    result = np.empty(plan.frames, dtype=np.float32)
    ramp = hann_in(plan.overlap)
    for chunk, track in zip(plan.chunks, padded_tracks, strict=True):
        if track.shape != (plan.size,):
            raise ValueError("An F0 chunk does not span the padded timeline.")
        overlap = plan.overlap if chunk.start else 0
        if overlap:
            previous = result[chunk.start:chunk.start + overlap]
            upcoming = track[:overlap]
            agree = (previous > 0) & (upcoming > 0)
            ratio = np.divide(upcoming, previous, out=np.ones_like(previous), where=agree)
            agree &= np.abs(np.log2(np.maximum(ratio, np.finfo(np.float32).tiny))) <= .75 / 12
            previous[:] = np.where(agree, previous * np.power(ratio, ramp),
                                   np.where(ramp > .5, upcoming, previous))
        result[chunk.start + overlap:chunk.start + chunk.valid] = track[overlap:chunk.valid]
    return result


@dataclass(frozen=True)
class VocalRange:
    low_hz: float
    high_hz: float

    def __post_init__(self):
        if not np.isfinite((self.low_hz, self.high_hz)).all() or not 0 < self.low_hz <= self.high_hz:
            raise ValueError("Expected an ordered positive working F0 range in Hz.")

    @classmethod
    def from_f0(cls, f0):
        voiced = f0[f0 > 0]
        return cls(*map(float, np.percentile(voiced, (10, 90)))) if voiced.size else None


@dataclass(frozen=True)
class Sweetspot:
    source: VocalRange | None
    semitones: np.ndarray


def voiced_regions(f0):
    changes = np.flatnonzero(np.diff(np.r_[False, f0 > 0, False]))
    return zip(changes[::2], changes[1::2], strict=True)


class SweetspotAnalyzer:
    def analyze(self, f0: np.ndarray, target: VocalRange | None) -> Sweetspot:
        source = VocalRange.from_f0(f0)
        shifts = np.zeros_like(f0, dtype=np.float32)
        if source is None or target is None:
            return Sweetspot(source, shifts)

        low, high = 12 * np.log2((target.low_hz, target.high_hz))
        source_low, source_high = 12 * np.log2((source.low_hz, source.high_hz))
        # Give the percentile envelope a small tolerance so near-identical registers stay put.
        low -= .75
        high += .75
        if low <= source_low and source_high <= high:
            return Sweetspot(source, shifts)

        candidates = np.array([0, 12, -12], np.float32)
        for start, end in voiced_regions(f0):
            region = median_filter(12 * np.log2(f0[start:end]), size=9, mode="nearest")
            options = region[:, None] + candidates
            outside = np.maximum(low - options, 0) + np.maximum(options - high, 0)
            # Preserve notes that already sit in range. For that register a shift only wins
            # when it improves the distance to the target by more than one semitone.
            shifts[start:end] = candidates[np.argmin(outside + np.array([0, 1, 1]), axis=1)]
        return Sweetspot(source, shifts)
