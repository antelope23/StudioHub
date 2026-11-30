"""Reference losses that can compare unaligned performances."""

from dataclasses import dataclass

import numpy as np
from scipy import fft, signal

from .dsp import integrated_lufs, mid_side


@dataclass(frozen=True)
class _STFT:
    size: int
    window: np.ndarray
    bins: np.ndarray
    assignment: np.ndarray
    counts: np.ndarray
    centers: np.ndarray

    @classmethod
    def build(cls, size, rate):
        frequency = fft.rfftfreq(size, 1 / rate)
        edges = np.geomspace(20, min(20_000, rate * 0.48), 43)
        bins = (frequency >= edges[0]) & (frequency < edges[-1])
        assignment = np.searchsorted(edges, frequency[bins], side="right") - 1
        counts = np.bincount(assignment, minlength=len(edges) - 1)
        centers = np.sqrt(edges[:-1] * edges[1:])[counts > 0]
        window = signal.windows.hann(size, sym=False).astype(np.float32)
        window /= np.sqrt(np.sum(window**2))
        return cls(size, window, bins, assignment, counts, centers)

    def measure(self, ms):
        if len(ms) < self.size:
            ms = np.pad(ms, ((0, self.size - len(ms)), (0, 0)))
        hop = self.size // 2 if len(ms) <= 16 * self.size else self.size
        frames = np.lib.stride_tricks.sliding_window_view(ms.T, self.size, axis=1)[:, ::hop]
        # SciPy keeps float32 input and Hann windows in complex64 throughout the transform.
        spectrum = fft.rfft(frames * self.window, axis=-1, workers=1)
        magnitude = np.abs(spectrum)
        np.square(magnitude, out=magnitude)
        power = magnitude.mean(axis=1)[:, self.bins]
        grouped = np.stack([np.bincount(self.assignment, weights=channel, minlength=len(self.counts))
                            for channel in power]).astype(np.float32)
        bins = self.counts > 0
        per_bin = grouped[:, bins] / self.counts[bins].astype(np.float32)
        return 10 * np.log10(np.maximum(per_bin, 1e-12))


def _envelope_style(ms, sample_rate):
    block = round(sample_rate / 100)
    frames = len(ms) // block
    blocks = ms[:frames * block].reshape(frames, block, 2)
    energy = np.mean(blocks**2, axis=1)
    channel_db = 10 * np.log10(np.maximum(energy, 1e-12))
    envelope = channel_db[:, 0]
    active = envelope[envelope > max(-90, np.max(envelope) - 60)]
    percentiles = np.percentile(active, (15, 40, 65, 90, 99)) if len(active) else np.full(5, -120.)
    width = float(10 * np.log10((energy[:, 1].mean() + 1e-12) / (energy[:, 0].mean() + 1e-12)))

    # Envelope autocorrelation captures diffusion and repeated echoes without aligning syllables.
    centered = np.maximum(envelope, np.max(envelope) - 48)
    centered -= centered.mean()
    correlations = signal.correlate(centered, centered, method="fft")[len(centered) - 1:]
    lags = np.minimum(np.array([2, 4, 8, 12, 20, 30, 45, 60]), len(correlations) - 1)
    space = correlations[lags] / max(correlations[0], 1e-8)
    return percentiles - percentiles[-2], width, space


@dataclass(frozen=True)
class Style:
    spectra: tuple[np.ndarray, ...]
    dynamics: np.ndarray
    width: float
    space: np.ndarray
    lufs: float
    sub_db: float


def subbass_db(audio, sample_rate):
    """RMS of the aligned mid signal in the 20–120 Hz verification band."""
    mid = audio[:, 0] if audio.shape[1] == 1 else (audio[:, 0] + audio[:, 1]) * 0.5
    sos = signal.butter(2, (20, 120), btype="bandpass", fs=sample_rate, output="sos")
    # Use double precision for the recursive sub-band filter and accumulate without an extra copy.
    band = signal.sosfilt(sos, mid)
    return float(10 * np.log10(max(np.einsum("i,i->", band, band) / len(band), 1e-12)))


class StyleLoss:
    def __init__(self, source, reference, rate, scope, target_lufs):
        self.rate = rate
        self.scope = scope
        self.transfers_side = source.shape[1] == reference.shape[1] == 2
        self.transforms = tuple(_STFT.build(size, rate) for size in (512, 2048, 8192))
        self.source = self.describe(source)
        self.reference = self.describe(reference)
        self.target_lufs = target_lufs
        self.weights = tuple(self._weights(a, b, transform.centers) for a, b, transform in
                             zip(self.source.spectra, self.reference.spectra, self.transforms))

    def _weights(self, source, reference, centers):
        # Keep spectral bins in which both clips have usable signal. Do not chase individual 808 notes.
        shared = np.minimum(source - source.max(axis=1, keepdims=True),
                            reference - reference.max(axis=1, keepdims=True))
        weights = np.clip((shared + 58) / 42, 0, 1)
        weights[:, centers < (100 if self.scope == "mix" else 70)] = 0
        weights[1, centers < 230] = 0
        weights[1] *= 0.35 if self.transfers_side and min(self.source.width, self.reference.width) > -50 else 0
        weights /= max(float(weights.sum()), 1e-8)
        return weights

    def describe(self, audio):
        ms = mid_side(audio)
        dynamics, width, space = _envelope_style(ms, self.rate)
        sub = subbass_db(audio, self.rate) if self.scope == "mix" else -120
        return Style(tuple(transform.measure(ms) for transform in self.transforms), dynamics, width, space,
                     integrated_lufs(audio, self.rate), sub)

    def spectral_error(self, actual, index):
        difference = actual - self.reference.spectra[index]
        weights = self.weights[index]
        offset = (difference * weights).sum(axis=1, keepdims=True)
        return difference - offset / np.maximum(weights.sum(axis=1, keepdims=True), 1e-8)

    def __call__(self, current):
        if not np.isfinite(current.lufs):
            return np.inf
        tone = 0.0
        for index, spectrum in enumerate(current.spectra):
            error = self.spectral_error(spectrum, index)
            # Smooth L1 reduces the influence of differing fundamentals and isolated sibilants.
            tone += float(np.sum(self.weights[index] * 12 * (np.sqrt(1 + (error / 3)**2) - 1)))
        loudness = current.lufs - self.target_lufs
        dynamics = np.mean((current.dynamics - self.reference.dynamics)**2)
        width = np.clip(current.width - self.reference.width, -15, 15) if self.transfers_side else 0
        score = tone / len(self.transforms) + 0.5 * loudness**2 + 0.09 * dynamics + 0.045 * width**2
        if self.scope == "vocal":
            return float(score + 5 * np.mean((current.space - self.reference.space)**2))
        relative_sub_change = current.sub_db - self.source.sub_db - (current.lufs - self.source.lufs)
        return float(score + 0.18 * max(0, abs(relative_sub_change) - 2)**2)
