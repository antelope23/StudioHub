"""Preserve original upper-band vocal attacks corroborated by the restored signal."""

import numpy as np
import soundfile as sf
from scipy.ndimage import percentile_filter, uniform_filter, uniform_filter1d
from scipy.signal import istft, stft

from .audio import STUDIO_RATE, transcode


_FFT = 1536  # 32 ms, 32 frequency bins per kHz.
_HOP = _FFT // 4
_BLOCK = 256 * _HOP
_CONTEXT = 64 * _HOP  # Includes the 95-frame noise-floor window and the analysis/synthesis windows.


def _band_envelope(spectrum):
    power = np.mean(abs(spectrum) ** 2, axis=(0, 1), dtype=np.float64)
    return 10 * np.log10(np.maximum(uniform_filter1d(power, 5), 1e-20))


def _restore_attacks(original, restored):
    if not original.any() or not restored.any():
        return restored
    frames = len(restored)
    padding = ((0, max(0, _FFT - frames)), (0, 0))
    window = {"fs": STUDIO_RATE, "nperseg": _FFT, "noverlap": _FFT - _HOP}
    freq, _, dry = stft(np.pad(original, padding).T, **window)
    _, _, prediction = stft(np.pad(restored, padding).T, **window)
    weights = np.zeros(dry.shape[1:], dtype=np.float32)
    for lower in range(11_000, STUDIO_RATE // 2, 1000):
        band = (freq >= lower) & (freq < lower + 1000)
        dry_db = _band_envelope(dry[:, band])
        prediction_db = _band_envelope(prediction[:, band])
        # A sibilant rises above the local floor in both signals. Stationary
        # hiss and unsupported energy outside the source bandwidth stay out.
        dry_rise = dry_db - percentile_filter(dry_db, 25, size=95)
        prediction_rise = prediction_db - percentile_filter(prediction_db, 25, size=95)
        contrast = np.minimum(dry_rise, prediction_rise)
        attack = np.clip((contrast - 4) / 7, 0, 1)
        agreement = np.clip((12 - abs(dry_db - prediction_db)) / 7, 0, 1)
        weights[band] = attack * agreement
    weights = uniform_filter(weights, size=(15, 5))
    weights *= np.clip((freq - 11_000) / 1000, 0, 1)[:, None]
    correction = (dry - prediction) * weights
    _, delta = istft(correction, **window)
    return restored + delta.T[:frames]


def preserve_vocal_detail(dry, restored, destination, check):
    """Blend corroborated dry attacks into an automatic 48 kHz Spectral Rescue render."""
    if sf.info(dry).samplerate != STUDIO_RATE:
        dry = transcode(dry, destination.with_name("dry-lead-48k.wav"), STUDIO_RATE, 2, check=check)
    with sf.SoundFile(dry) as reference, sf.SoundFile(restored) as enhanced, sf.SoundFile(
        destination, "w", samplerate=STUDIO_RATE, channels=2, subtype="FLOAT",
    ) as out:
        if (reference.channels != 2 or enhanced.channels != 2 or enhanced.samplerate != STUDIO_RATE
                or abs(reference.frames - enhanced.frames) > 2):
            raise ValueError("Spectral detail inputs must share the stereo 48 kHz grid.")
        for start in range(0, enhanced.frames, _BLOCK):
            check()
            left = max(0, start - _CONTEXT)
            right = min(enhanced.frames, start + _BLOCK + _CONTEXT)
            reference.seek(left)
            enhanced.seek(left)
            signal = enhanced.read(right - left, dtype="float32", always_2d=True)
            original = reference.read(len(signal), dtype="float32", always_2d=True, fill_value=0)
            repaired = _restore_attacks(original, signal)
            out.write(repaired[start - left:start - left + min(_BLOCK, enhanced.frames - start)])
    return destination
