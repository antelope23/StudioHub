"""Bounded reads and resampling for mono analysis and V3 WAV delivery."""

from pathlib import Path

import numpy as np
import soundfile as sf

from .runtime import check_memory
from .warp import AlignmentError, sample_frame


ANALYSIS_RATE = 16_000
DELIVERY_RATE = 48_000
BLOCK = 65_536


def wav_info(path: Path):
    try:
        info = sf.info(path)
    except (RuntimeError, OSError) as exc:
        raise AlignmentError("invalid_request", f"Cannot read WAV {path}: {exc}") from exc
    if (info.format not in {"WAV", "WAVEX", "RF64"} or info.frames <= 0 or info.channels not in (1, 2)
            or (not info.subtype.startswith("PCM_") and info.subtype != "FLOAT")):
        raise AlignmentError("invalid_request", f"Expected a nonempty mono/stereo PCM or float32 WAV: {path}")
    return info


def resample_wav(source: Path, destination: Path, rate: int, check_cancelled, *, mono: bool = False) -> None:
    import soxr

    with sf.SoundFile(source) as audio:
        channels = 1 if mono else audio.channels
        frames = max(1, sample_frame(audio.frames / audio.samplerate, rate))
        stream = None
        if audio.samplerate != rate:
            stream = soxr.ResampleStream(audio.samplerate, rate, channels, dtype="float32", quality="HQ")
        blocksize = min(BLOCK, max(1, BLOCK * audio.samplerate // rate))
        with sf.SoundFile(destination, "w", rate, channels, format="WAV", subtype="FLOAT") as output:
            for block in audio.blocks(blocksize=blocksize, dtype="float32", always_2d=True):
                check_cancelled()
                check_memory()
                if not np.isfinite(block).all():
                    raise AlignmentError("invalid_request", f"WAV contains a nonfinite sample: {source}")
                if mono and block.shape[1] == 2:
                    block = block.mean(axis=1, keepdims=True)
                if stream is not None:
                    block = stream.resample_chunk(block, last=audio.tell() == audio.frames)
                output.write(block[:frames - output.tell()])
            deficit = frames - output.tell()
            if deficit:
                output.write(np.zeros((deficit, channels), dtype=np.float32))


def centered_read(audio: sf.SoundFile, start: int, end: int, *, lower=0, upper=None) -> np.ndarray:
    if upper is None:
        upper = audio.frames
    result = np.zeros((end - start, audio.channels), dtype=np.float32)
    first, last = max(start, lower), min(end, upper)
    if first < last:
        audio.seek(first)
        audio.read(last - first, out=result[first - start:last - start])
    return result
