"""Five-millisecond acoustic features and speech activity on a common 16 kHz grid."""

from dataclasses import dataclass

import numpy as np
import soundfile as sf
from scipy import fft, ndimage, signal

from .audio import ANALYSIS_RATE, centered_read
from .runtime import check_memory


HOP = 80
STEP = HOP / ANALYSIS_RATE
SILENCE, BREATH, CONSONANT, VOICED = range(4)


@dataclass(frozen=True, slots=True)
class Features:
    vector: np.ndarray
    energy: np.ndarray
    state: np.ndarray
    duration: float


def unit_rows(values):
    return values / np.maximum(1e-6, np.linalg.norm(values, axis=1, keepdims=True))


def _filter_banks(frequencies):
    edges = 700 * np.expm1(np.linspace(np.log1p(60 / 700), np.log1p(7_500 / 700), 34))
    left, middle, right = (edges[i:i + 32, None] for i in range(3))
    mel = np.maximum(0, np.minimum((frequencies - left) / (middle - left), (right - frequencies) / (right - middle)))
    pitch = 69 + 12 * np.log2(np.maximum(1, frequencies) / 440)
    chroma = np.maximum(0, 1 - np.abs((pitch - np.arange(12)[:, None] + 6) % 12 - 6))
    chroma[:, (frequencies < 75) | (frequencies > 2_500)] = 0
    return mel.astype(np.float32), chroma.astype(np.float32)


def extract(path, check_cancelled) -> Features:
    fft_size = 512
    window = signal.windows.hann(fft_size, sym=False).astype(np.float32)
    frequencies = fft.rfftfreq(fft_size, 1 / ANALYSIS_RATE)
    mel, chroma = _filter_banks(frequencies)
    with sf.SoundFile(path) as audio:
        count = (audio.frames + HOP - 1) // HOP
        check_memory(400 * count + 24_000_000)
        duration = audio.frames / ANALYSIS_RATE
        mfcc = np.empty((count, 12), dtype=np.float32)
        pitch_intervals = np.empty((count, 6), dtype=np.float32)
        rms, flatness, high_band, crossings = np.empty((4, count), dtype=np.float32)
        for start in range(0, count, 1_024):
            check_cancelled()
            check_memory()
            stop = min(start + 1_024, count)
            offset = start * HOP + HOP // 2 - fft_size // 2
            block = centered_read(audio, offset, offset + (stop - start - 1) * HOP + fft_size)[:, 0]
            frames = np.lib.stride_tricks.sliding_window_view(block, fft_size)[::HOP]
            short = frames[:, (fft_size - HOP) // 2:(fft_size + HOP) // 2]
            rms[start:stop] = np.sqrt(np.mean(short**2, axis=1))
            crossings[start:stop] = np.mean((short[:, 1:] >= 0) != (short[:, :-1] >= 0), axis=1)
            power = np.abs(fft.rfft(frames * window, axis=1)) ** 2
            log_mel = np.log(np.maximum(1e-8, power @ mel.T))
            mfcc[start:stop] = fft.dct(log_mel, type=2, axis=1, norm="ortho")[:, 1:13]
            pitch_class = power @ chroma.T
            pitch_intervals[start:stop] = np.abs(fft.rfft(pitch_class, axis=1))[:, 1:]
            flatness[start:stop] = np.exp(np.mean(np.log(np.maximum(1e-10, power)), axis=1)) / np.maximum(
                1e-10, power.mean(axis=1))
            high_band[start:stop] = power[:, frequencies >= 2_500].sum(axis=1) / np.maximum(1e-10, power.sum(axis=1))

    state = _activity(rms, flatness, high_band, crossings)
    active = state == VOICED
    if active.any():
        mfcc -= np.median(mfcc[active], axis=0)
        mfcc /= np.maximum(np.std(mfcc[active], axis=0), 1.0)
    mfcc = np.clip(mfcc, -5, 5)
    delta = ndimage.correlate1d(mfcc, np.array([-0.5, 0, 0.5], dtype=np.float32), axis=0, mode="nearest")
    vector = unit_rows(np.column_stack((unit_rows(mfcc), 0.45 * unit_rows(delta),
                                       0.20 * unit_rows(pitch_intervals))))
    vector[state == SILENCE] = 0
    energy = np.sqrt(np.minimum(1, rms / max(1e-8, np.quantile(rms, 0.95)))).astype(np.float32)
    energy[state == SILENCE] = 0
    return Features(vector, energy, state, duration)


def _activity(rms, flatness, high_band, crossings):
    peak = max(1e-8, float(np.quantile(rms, 0.95)), 0.20 * float(rms.max()))
    floor = max(1e-7, 0.016 * peak, min(0.05 * peak, 2.5 * float(np.quantile(rms, 0.15))))
    audible = rms > floor
    # A brief closure or an F0 zero crossing inside a phoneme is not a pause.
    audible |= ndimage.binary_closing(audible, structure=np.ones(3), border_value=0)
    noisy = (flatness > 0.12) | ((high_band > 0.52) & (crossings > 0.22))
    noisy = ndimage.median_filter(noisy.astype(np.uint8), size=3, mode="nearest").astype(bool)
    state = np.full(len(rms), VOICED, dtype=np.uint8)
    state[noisy & (rms >= 0.22 * peak)] = CONSONANT
    state[noisy & (rms < 0.22 * peak)] = BREATH
    state[~audible] = SILENCE
    return state


def with_embeddings(features: Features, embeddings: np.ndarray) -> Features:
    """Add mean-normalized, speaker-disentangled content on the acoustic grid."""
    width = embeddings.shape[1] - 1
    count = len(features.state)
    check_memory(16 * count * width)
    times = STEP * (np.arange(count) + 0.5)
    matrix = np.empty((count, width), dtype=np.float32)
    for column in range(width):
        matrix[:, column] = np.interp(times, embeddings[:, 0], embeddings[:, column + 1])
    mask = features.state == VOICED
    if mask.any():
        matrix -= np.mean(matrix[mask], axis=0)
    matrix = unit_rows(matrix)
    matrix[features.state == SILENCE] = 0
    vector = np.column_stack((np.float32(0.85) * matrix, np.float32(0.53) * features.vector))
    return Features(vector, features.energy, features.state, features.duration)
