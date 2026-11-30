"""Select a sustained, active excerpt while keeping whole-track reads bounded."""

from math import gcd

import numpy as np
from scipy import signal
import soundfile as sf

from .budget import MatcherError
from .schema import SAMPLE_RATE


def _power(block):
    if not np.isfinite(block).all():
        raise MatcherError("invalid_request", "WAV samples must be finite")
    return float(np.einsum("ij,ij->", block, block, dtype=np.float64) / block.size)


def _lively_start(power, frames, length, rate):
    count = max(1, round(length / rate))
    positive = power[power > 1e-10]
    if not len(positive):
        return max(0, (frames - length) // 2)
    # Cap loud outliers so one impact cannot beat a sustained drop or chorus.
    normalized = np.log1p(np.minimum(power, np.percentile(positive, 90)) / np.median(positive))
    score = np.convolve(normalized, np.ones(count), mode="valid")
    best = np.flatnonzero(score >= score.max() - 1e-6)
    return min(int(best[len(best) // 2]) * rate, frames - length)


def rate_ok(rate):
    return type(rate) is int and 24_000 <= rate <= 192_000


def array_excerpt(audio, rate, seconds, check_cancelled):
    audio = np.asarray(audio)
    if audio.ndim == 1:
        audio = audio[:, None]
    if audio.ndim != 2 or audio.shape[1] not in (1, 2) or not np.issubdtype(audio.dtype, np.number) or np.iscomplexobj(audio):
        raise MatcherError("invalid_request", "Expected real mono or stereo audio in (frames, channels) layout")
    limit = round(seconds * rate)
    if len(audio) > limit:
        levels = []
        for start in range(0, len(audio), rate):
            check_cancelled()
            levels.append(_power(audio[start:start + rate]))
        start = _lively_start(np.array(levels), len(audio), limit, rate)
        audio = audio[start:start + limit]
    audio = np.asarray(audio, dtype=np.float32, order="C")
    if not len(audio) or _power(audio) <= 1e-12:
        raise MatcherError("invalid_request", "Audio must have non-silent samples")
    return audio


def read_excerpt(path, seconds, start_seconds, check_cancelled):
    try:
        with sf.SoundFile(path) as wav:
            rate = wav.samplerate
            if wav.format not in ("WAV", "WAVEX", "RF64") or not rate_ok(rate) or wav.channels not in (1, 2):
                raise MatcherError("invalid_request", "Expected mono or stereo WAV at 24–192 kHz")
            if start_seconds is not None:
                if type(start_seconds) not in (int, float) or not 0 <= start_seconds < wav.frames / rate:
                    raise MatcherError("invalid_request", "Excerpt start must be within the WAV")
                start = round(start_seconds * rate)
            elif wav.frames > round(seconds * rate):
                levels = []
                for block in wav.blocks(blocksize=rate, dtype="float32", always_2d=True):
                    check_cancelled()
                    levels.append(_power(block))
                start = _lively_start(np.array(levels), wav.frames, round(seconds * rate), rate)
            else:
                start = 0
            wav.seek(start)
            audio = wav.read(round(seconds * rate), dtype="float32", always_2d=True)
    except (OSError, sf.LibsndfileError) as exc:
        raise MatcherError("invalid_request", f"Cannot read WAV: {path}") from exc
    if rate != SAMPLE_RATE:
        divisor = gcd(rate, SAMPLE_RATE)
        effective_length = round(len(audio) * SAMPLE_RATE / rate)
        audio = signal.resample_poly(audio, SAMPLE_RATE // divisor, rate // divisor, axis=0)[:effective_length]
    return audio, start / rate
