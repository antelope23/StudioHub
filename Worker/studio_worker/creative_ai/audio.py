"""Rate conversion and strict mono/stereo input handling for creative audio."""

import math

import numpy as np
import soundfile as sf

from .runtime import CreativeError


def audio_info(path):
    try:
        info = sf.info(path)
    except (OSError, sf.LibsndfileError) as exc:
        raise CreativeError("invalid_request", f"Cannot read input audio: {path}") from exc
    if info.channels not in (1, 2) or info.frames < 1 or info.samplerate < 1:
        raise CreativeError("invalid_request", "Expected nonempty mono or stereo audio.")
    return info


def resample(audio, input_rate, output_rate):
    from scipy.signal import resample_poly

    if input_rate == output_rate:
        return audio
    common = math.gcd(input_rate, output_rate)
    frames = round(len(audio) * output_rate / input_rate)
    return resample_poly(audio, output_rate // common, input_rate // common, axis=0)[:frames]


def resample_file(source, destination, rate, check):
    """Stream to disk, preserving the duration and channel count of the input."""
    import soxr

    with sf.SoundFile(source) as original, sf.SoundFile(
        destination, "w", samplerate=rate, channels=original.channels, subtype="FLOAT",
    ) as output:
        converter = soxr.ResampleStream(original.samplerate, rate, original.channels, dtype="float32")
        expected_frames = round(original.frames * rate / original.samplerate)
        while original.tell() < original.frames:
            check()
            block = original.read(65_536, dtype="float32", always_2d=True)
            if not len(block) or not np.isfinite(block).all():
                raise CreativeError("invalid_request", "Input audio is truncated or contains non-finite samples.")
            converted = converter.resample_chunk(block, last=original.tell() == original.frames)
            output.write(converted[:expected_frames - output.tell()])
        missing = expected_frames - output.tell()
        if missing > 1:
            raise CreativeError("stage_failed", "Resampler returned fewer frames than expected.")
        if missing:
            output.write(np.zeros((missing, original.channels), dtype=np.float32))
