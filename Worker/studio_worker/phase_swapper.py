"""Resynthesize aligned WAVs with the fullness magnitude and bleedless phase."""

import gc

import numpy as np
import soundfile as sf

from .audio import BLOCK_FRAMES, SAMPLE_RATE, float_wav


FFT_SIZE = 2048
HOP_LENGTH = 512
MIN_REFERENCE_MAGNITUDE = 1e-8


def _resynthesize_channel(mx, transform, fullness, reference):
    amplitude_spec = transform.stft(mx.array(fullness[None, :]))
    phase_spec = transform.stft(mx.array(reference[None, :]))
    phase_magnitude = mx.abs(phase_spec)
    # Use the fullness phase below the FFT round-off floor of each frame.
    frame_peak = mx.max(phase_magnitude, axis=1, keepdims=True)
    floor = mx.maximum(frame_peak * 1e-6, MIN_REFERENCE_MAGNITUDE)
    unit_phase = phase_spec / mx.maximum(phase_magnitude, floor)
    spectrum = mx.where(phase_magnitude > floor,
                        mx.abs(amplitude_spec) * unit_phase, amplitude_spec)
    audio = transform.istft(spectrum, length=len(fullness))
    mx.eval(audio)
    return np.asarray(audio[0])


def swap_phase(fullness_path, reference_path, destination):
    """Write a 44.1 kHz float stereo WAV with memory bounded by one audio block."""
    with sf.SoundFile(fullness_path) as fullness, sf.SoundFile(reference_path) as reference:
        frames = fullness.frames
        for file in (fullness, reference):
            if (file.samplerate, file.channels, file.frames) != (SAMPLE_RATE, 2, frames) or not frames:
                raise ValueError(f"Phase Fix audio does not match the nonempty stereo mix grid: {file.name}")

        import mlx.core as mx
        from mlx_spectro import SpectralTransform

        cache_limit = mx.set_cache_limit(0)
        try:
            transform = SpectralTransform(n_fft=FFT_SIZE, hop_length=HOP_LENGTH, center_pad_mode="constant")
            block_size = BLOCK_FRAMES // HOP_LENGTH * HOP_LENGTH
            with float_wav(destination) as output:
                for start in range(0, frames, block_size):
                    end = min(frames, start + block_size)
                    # Keep the global hop grid and the entire window support at each seam.
                    first = max(0, start - FFT_SIZE)
                    count = min(frames, end + FFT_SIZE) - first
                    fullness.seek(first)
                    reference.seek(first)
                    magnitude_samples = fullness.read(count, dtype="float32")
                    phase_samples = reference.read(count, dtype="float32")
                    block = np.empty_like(magnitude_samples)
                    # Separate FFTs keep a loud channel out of its quiet neighbor's phase estimate.
                    for channel in range(2):
                        block[:, channel] = _resynthesize_channel(mx, transform, magnitude_samples[:, channel],
                                                                  phase_samples[:, channel])
                    samples = block[start - first:end - first]
                    if not np.isfinite(samples).all():
                        raise ValueError("Phase Fix produced non-finite samples.")
                    output.write(samples)
                    del samples, block
                    mx.clear_cache()
        finally:
            gc.collect()
            mx.clear_cache()
            mx.set_cache_limit(cache_limit)
    return destination
