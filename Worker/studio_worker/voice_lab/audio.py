"""Offline, float32 audio on the Voice Lab project grid."""

from dataclasses import dataclass
from math import gcd

import numpy as np
import soundfile as sf
from scipy import ndimage, signal


SAMPLE_RATE = 48_000
OVERLAP_SECONDS = 2


@dataclass(frozen=True)
class Chunk:
    start: int
    valid: int


class ChunkPlan:
    def __init__(self, sample_rate: int, frames: int, seconds: float = 10):
        if not 4 <= seconds <= 15 or frames < 1:
            raise ValueError("Use nonempty audio and a chunk length of 4–15 seconds.")
        self.frames = frames
        self.size = round(sample_rate * seconds)
        self.overlap = sample_rate * OVERLAP_SECONDS
        step = self.size - self.overlap
        last = max(0, (frames - self.size + step - 1) // step) * step
        self.chunks = tuple(Chunk(start, min(frames - start, self.size))
                            for start in range(0, last + 1, step))

    def get(self, samples: np.ndarray, chunk: Chunk) -> np.ndarray:
        block = samples[chunk.start:chunk.start + chunk.valid]
        return np.pad(block, (0, self.size - chunk.valid)).astype(np.float32, copy=False)

    def join(self, rendered, *, independent_voices=False) -> np.ndarray:
        output = np.empty(self.frames, dtype=np.float32)
        ramp = hann_in(self.overlap)
        for chunk, block in zip(self.chunks, rendered, strict=True):
            if block.shape != (self.size,):
                raise ValueError("The stage did not return a full padded mono chunk.")
            overlap = self.overlap if chunk.start else 0
            if overlap:
                old = output[chunk.start:chunk.start + overlap]
                if independent_voices:
                    block = _splice_voice(old, block)
                else:
                    old += ramp * (block[:overlap] - old)
            output[chunk.start + overlap:chunk.start + chunk.valid] = block[overlap:chunk.valid]
        return output


def hann_in(frames: int) -> np.ndarray:
    return np.square(np.sin(np.linspace(0, np.pi / 2, frames, dtype=np.float32)))


def _splice_voice(old, block):
    # Each diffusion chunk starts with an independent excitation phase. Use the
    # middle second as context and crossfade for 40 ms at the closest waveform.
    # All comparisons use the same timeline; consonants stay on their original grid.
    width = max(1, len(old) // 50)
    start = len(old) // 4
    stop = start + (len(old) // (2 * width)) * width
    left = old[start:stop].reshape(-1, width)
    right = block[start:stop].reshape(-1, width)
    energy = np.sum(left * left + right * right, axis=1)
    dot = np.einsum("ij,ij->i", left, right)
    inverted = 2 * dot < -.7 * energy
    mismatch = energy - 2 * np.where(inverted, -dot, dot)
    index = int(np.argmin(mismatch))
    if inverted[index]:
        block = -block
    begin = start + index * width
    end = begin + width
    old[begin:end] += hann_in(width) * (block[begin:end] - old[begin:end])
    old[end:] = block[end:len(old)]
    return block


def resample(audio: np.ndarray, in_rate: int, out_rate: int) -> np.ndarray:
    if in_rate == out_rate:
        return np.asarray(audio, dtype=np.float32)
    factor = gcd(in_rate, out_rate)
    result = signal.resample_poly(audio, out_rate // factor, in_rate // factor, axis=0)
    return result[:round(len(audio) * out_rate / in_rate)].astype(np.float32, copy=False)


def read_mono(path, rate=SAMPLE_RATE) -> np.ndarray:
    samples, native = sf.read(path, dtype="float32", always_2d=True)
    if not samples.size or samples.shape[1] not in (1, 2) or not np.isfinite(samples).all():
        raise ValueError(f"Expected nonempty, finite mono or stereo audio: {path}")
    mono = resample(samples.mean(axis=1), native, rate)
    if not mono.size:
        raise ValueError(f"Audio is shorter than one sample on the target grid: {path}")
    return mono


def write_wav(path, samples, rate=SAMPLE_RATE):
    if not samples.size or not np.isfinite(samples).all():
        raise ValueError(f"Cannot write empty or non-finite audio: {path}")
    sf.write(path, samples, rate, format="WAV", subtype="FLOAT")
    return path


def export_headroom(samples):
    from ..audio import BLOCK_FRAMES
    from ..suno_rescue.audio import true_peak_amplitude

    peak = true_peak_amplitude(samples[i:i + BLOCK_FRAMES] for i in range(0, len(samples), BLOCK_FRAMES))
    ceiling = 10 ** (-1 / 20)
    if peak > ceiling:
        return samples * np.float32(ceiling / peak)
    return samples


def highpass(samples, frequency, order=2):
    sos = signal.butter(order, frequency, fs=SAMPLE_RATE, btype="highpass", output="sos")
    return signal.sosfilt(sos.astype(np.float32), samples).astype(np.float32, copy=False)


def _band(samples, low, high):
    sos = signal.butter(2, (low, high), fs=SAMPLE_RATE, btype="bandpass", output="sos")
    return signal.sosfiltfilt(sos.astype(np.float32), samples, padlen=min(15, len(samples) - 1))


def _envelope(samples, attack_ms, release_ms, hop=48):
    blocks = np.pad(samples, (0, -len(samples) % hop)).reshape(-1, hop)
    levels = np.sqrt(np.mean(np.square(blocks), axis=1))
    attack, release = [np.exp(-1000 * hop / (SAMPLE_RATE * time)) for time in (attack_ms, release_ms)]
    value = 0.0
    for index, level in enumerate(levels):
        coefficient = attack if level > value else release
        value = coefficient * value + (1 - coefficient) * level
        levels[index] = value
    return np.interp(np.arange(len(samples)), np.arange(len(levels)) * hop, levels).astype(np.float32)


def _reduction(band, threshold, ratio, maximum, attack, release):
    db = 20 * np.log10(np.maximum(_envelope(band, attack, release), np.float32(1e-8)))
    return np.clip((db - threshold) * (1 - 1 / ratio), 0, maximum)


def _deess(samples, low, high, threshold, maximum=6, ratio=3):
    band = _band(samples, low, high)
    cut = _reduction(band, threshold, ratio, maximum, 2, 60)
    return samples + band * (np.power(np.float32(10), -cut / 20) - 1)


def pre_filter(samples):
    return _deess(highpass(samples, 80, order=4), 4_000, 7_000, -25, maximum=4, ratio=2)


def source_activity(samples, frame_rate):
    """Relative vocal activity on the original timeline, shared by every part."""
    hop = SAMPLE_RATE // frame_rate
    blocks = np.pad(samples, (0, -len(samples) % hop)).reshape(-1, hop)
    rms = np.sqrt(np.mean(np.square(blocks), axis=1))
    # Discard isolated clicks when estimating the sustained singing level.
    steady = ndimage.median_filter(rms, size=5, mode="constant")
    strongest = steady.max()
    if strongest == 0:
        strongest = rms.max()
    if strongest == 0:
        return np.zeros_like(rms)
    reference = np.percentile(rms[rms >= strongest * .1], 75)
    relative_db = 20 * np.log10(np.maximum(rms / reference, 1e-10))
    # Leave breaths and softer syllables through at unity down to -23 dB.
    # Expand only the transition into the noise floor, closing at -42 dB.
    gain = np.clip((relative_db + 42) / 19, 0, 1) ** 3
    # At 100 Hz this protects 20 ms before and 60 ms after each syllable.
    held = ndimage.maximum_filter1d(gain, size=9, origin=2, mode="nearest")
    return ndimage.convolve1d(held, np.hanning(7) / 3, mode="nearest").astype(np.float32)


def apply_source_activity(samples, activity, frame_rate):
    """Apply the shared envelope before any part-specific time warp."""
    hop = SAMPLE_RATE // frame_rate
    centers = np.arange(len(activity)) * hop + hop // 2
    output = np.empty_like(samples)
    for start in range(0, len(samples), 10 * SAMPLE_RATE):
        stop = min(start + 10 * SAMPLE_RATE, len(samples))
        gain = np.interp(np.arange(start, stop), centers, activity)
        output[start:stop] = samples[start:stop] * gain
    return output


def integrated_lufs(samples):
    # BS.1770-4 tables 1 and 2, evaluated at 48 kHz with a single front channel.
    weighted = signal.sosfilt(np.array([
        [1.53512485958697, -2.69169618940638, 1.19839281085285, 1, -1.69065929318241, .73248077421585],
        [1, -2, 1, 1, -1.99004745483398, .99007225036621],
    ]), samples)
    block = SAMPLE_RATE * 4 // 10
    if len(weighted) < block:
        weighted = np.pad(weighted, (0, block - len(weighted)))
    windows = np.lib.stride_tricks.sliding_window_view(weighted, block)[::block // 4]
    energy = np.einsum("ij,ij->i", windows, windows) / block
    above_absolute = energy > 10 ** ((-70 + .691) / 10)
    if not above_absolute.any():
        return -np.inf
    gated = energy[above_absolute & (energy > energy[above_absolute].mean() * .1)]
    return float(-.691 + 10 * np.log10(gated.mean()))


def normalize(samples, target_lufs=-16.0):
    measured = integrated_lufs(samples)
    if not np.isfinite(measured):
        return samples.copy()
    peak = np.max(np.abs(samples))
    return samples * np.float32(min(10 ** ((target_lufs - measured) / 20), .98 / peak))


def has_reverb_tail(samples):
    """Flag detectable decaying late energy after an isolated vocal offset."""
    hop = SAMPLE_RATE // 100
    blocks = np.pad(samples, (0, -len(samples) % hop)).reshape(-1, hop)
    rms = np.sqrt(np.mean(blocks * blocks, axis=1))
    peak = float(rms.max())
    if peak < .001 or len(rms) < 31:
        return False
    offsets = np.flatnonzero((rms[:-1] > peak * .18) & (rms[1:] <= rms[:-1] * .55)) + 1
    for offset in offsets:
        if offset + 25 > len(rms) or rms[offset:offset + 25].max() > rms[offset - 1] * .65:
            continue
        early = np.median(rms[offset + 5:offset + 10])
        late = np.median(rms[offset + 15:offset + 25])
        if late > max(peak * .004, early * .06) and late < early * .85:
            return True
    return False


def _presence_eq(samples):
    frequency, q = 3_500, 2.0
    alpha = np.sin(2 * np.pi * frequency / SAMPLE_RATE) / (2 * q)
    middle = -2 * np.cos(2 * np.pi * frequency / SAMPLE_RATE)
    detector = signal.lfilter(np.array([alpha, 0, -alpha], np.float32),
                              np.array([1 + alpha, middle, 1 - alpha], np.float32), samples)
    cut = _reduction(detector, -24, 3, 9, 8, 100)
    # Interpolate the output of adjacent Q=2 peaking cuts to keep gain changes smooth.
    previous = samples
    result = samples.copy()
    for depth in (3, 6, 9):
        a = 10 ** (-depth / 40)
        filtered = signal.lfilter(np.array([1 + alpha * a, middle, 1 - alpha * a], np.float32),
                                  np.array([1 + alpha / a, middle, 1 - alpha / a], np.float32), samples)
        result += (filtered - previous) * np.clip((cut - depth + 3) / 3, 0, 1)
        previous = filtered
    return result


def backing_deess(samples, extra_db=7.5):
    samples = _deess(samples, 4_000, 6_000, -24 - extra_db, maximum=6 + extra_db)
    return _deess(samples, 8_000, 11_000, -27 - extra_db, maximum=6 + extra_db)


def studio_post_dsp(samples, *, source_air=None):
    samples = backing_deess(_presence_eq(samples), extra_db=0)
    transient_band = _band(samples, 1_500, 6_000)
    fast = _envelope(transient_band, 1, 12)
    slow = _envelope(transient_band, 15, 75)
    emphasis = .2 * np.clip((fast - slow) / np.maximum(fast, np.float32(.001)), 0, 1)
    samples += emphasis * transient_band
    if source_air is not None:
        if source_air.shape != samples.shape:
            raise ValueError("Source air must be aligned to the rendered mono track.")
        samples += np.float32(.18) * highpass(source_air, 11_000, order=4)
    return samples


def phase_correlation(stereo):
    left, right = np.asarray(stereo, dtype=np.float64).T
    power = np.sqrt(np.dot(left, left) * np.dot(right, right))
    if not power:
        return 1.0 if not np.any(stereo) else 0.0
    return float(np.clip(np.dot(left, right) / power, -1, 1))


def _powers(samples, block):
    blocks = np.pad(samples, (0, -len(samples) % block)).reshape(-1, block)
    return np.einsum("ij,ij->i", blocks, blocks, dtype=np.float64)


def mono_safe(stereo):
    mid = np.mean(stereo, axis=1, dtype=np.float32)
    side = highpass((stereo[:, 0] - stereo[:, 1]) * .5, 220)
    block = SAMPLE_RATE // 4
    mid_power, side_power = _powers(mid, block), _powers(side, block)
    # S²/M² <= .30 gives a correlation of at least .538 even when M and S are orthogonal.
    # Overlapping neighbors reduce abrupt changes at phrase boundaries.
    limit = np.minimum(1, np.sqrt(.30 * mid_power / np.maximum(side_power, 1e-20)))
    limit = np.minimum(limit, np.minimum(np.r_[limit[0], limit[:-1]], np.r_[limit[1:], limit[-1]]))
    width = np.interp(np.arange(len(side)), np.arange(len(limit)) * block + block / 2, limit)
    side *= width.astype(np.float32)
    result = np.column_stack((mid + side, mid - side))
    if phase_correlation(result) <= .5:
        raise ValueError("The backing bus failed the mono compatibility check.")
    peak = float(np.max(np.abs(result)))
    return result * np.float32(.98 / peak) if peak > .98 else result


def stereo_bus(tracks):
    left = right = None
    for samples, pan, gain in tracks:
        audio = backing_deess(samples) * np.float32(gain)
        angle = (pan + 1) * np.pi / 4
        if left is None:
            left = np.zeros_like(audio)
            right = np.zeros_like(audio)
        else:
            mid = (left + right) * .5
            numerator = float(np.dot(mid, audio))
            if numerator < -.7 * float(np.linalg.norm(mid) * np.linalg.norm(audio)):
                audio = -audio
        left += audio * np.float32(np.cos(angle))
        right += audio * np.float32(np.sin(angle))
    if left is None:
        raise ValueError("At least one track is required for a backing bus.")
    return mono_safe(np.column_stack((left, right)))
