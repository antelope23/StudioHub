"""Stream WAVs through fixed-size fp32 inference windows."""

import math
import time

import numpy as np
import soundfile as sf
from scipy.fft import irfft, next_fast_len, rfft
from scipy.signal import firwin, resample_poly

from ..audio import BLOCK_FRAMES


STUDIO_RATE = 48_000
NATIVE_UNIVERSR_FRAMES = 561 * 512  # 5.984 s, exactly 561 native iSTFT hops.


def transcode(source, destination, rate, channels, *, subtype="FLOAT", check=lambda: None):
    """Decode mono/stereo input or resample it continuously on the SSD."""
    try:
        input_wav = sf.SoundFile(source)
    except sf.LibsndfileError:
        input_wav = None
    try:
        with sf.SoundFile(destination, "w", samplerate=rate, channels=channels, subtype=subtype) as output:
            if input_wav is not None and input_wav.samplerate == rate and input_wav.channels in (1, 2):
                for block in input_wav.blocks(blocksize=BLOCK_FRAMES, dtype="float32", always_2d=True):
                    check()
                    _write(output, _remix(block, channels))
            elif input_wav is not None and 0 < input_wav.frames < 256 and input_wav.channels in (1, 2):
                # FFmpeg's streaming resampler can drop inputs shorter than its filter delay.
                check()
                block = input_wav.read(dtype="float32", always_2d=True)
                divisor = math.gcd(rate, input_wav.samplerate)
                block = resample_poly(block, rate // divisor, input_wav.samplerate // divisor, axis=0)
                _write(output, _remix(block, channels))
            else:
                _decode(source, output, check)
            if not output.tell():
                raise ValueError(f"Source audio is empty: {source}")
    finally:
        if input_wav is not None:
            input_wav.close()
    return destination


def _write(output, block):
    if not np.isfinite(block).all():
        raise ValueError(f"Non-finite audio samples while writing {output.name}")
    if output.subtype == "PCM_24":
        # Integer WAVs must saturate on over-range transients rather than wrap.
        block = np.clip(block, -1, 1 - 2 ** -23)
    output.write(block)


def _remix(block, channels):
    if block.shape[1] == channels:
        return block
    return block.mean(axis=1, keepdims=True) if channels == 1 else np.repeat(block, 2, axis=1)


def _decode(source, output, check):
    import av

    resampler = None
    with av.open(str(source)) as container:
        if not container.streams.audio:
            raise ValueError(f"Source has no audio stream: {source}")
        for frame in container.decode(audio=0):
            check()
            if resampler is None:
                layout = "mono" if len(frame.layout.channels) == 1 else "stereo"
                resampler = av.AudioResampler(format="fltp", layout=layout, rate=output.samplerate)
            for converted in resampler.resample(frame):
                _write(output, _remix(converted.to_ndarray().T, output.channels))
        if resampler is not None:
            for converted in resampler.resample(None):
                _write(output, _remix(converted.to_ndarray().T, output.channels))


def align_export(path, frames):
    """Resolve the one/two rounding samples introduced by 44.1/48 kHz SRC."""
    with sf.SoundFile(path, "r+") as wav:
        delta = frames - wav.frames
        if abs(delta) > 2:
            raise ValueError(f"{path} differs from the original export grid by {delta} frames.")
        if delta < 0:
            wav.truncate(frames)
        elif delta > 0:
            wav.seek(0, 2)
            wav.write(np.zeros((delta, wav.channels), dtype=np.float32))


def instrumental_residual(mix, vocals, destination, check):
    """Subtract the aligned 48 kHz vocal estimate from the full-band input."""
    with sf.SoundFile(mix) as master, sf.SoundFile(vocals) as bus, sf.SoundFile(
        destination, "w", samplerate=STUDIO_RATE, channels=2, subtype="FLOAT",
    ) as out:
        if master.frames != bus.frames or master.samplerate != STUDIO_RATE or bus.samplerate != STUDIO_RATE:
            raise ValueError("Instrumental inputs must share the 48 kHz export grid.")
        for block in master.blocks(blocksize=BLOCK_FRAMES, dtype="float32", always_2d=True):
            check()
            _write(out, block - bus.read(len(block), dtype="float32", always_2d=True))
    return destination


def true_peak_amplitude(blocks, check=lambda: None):
    """Stream mono or frame-major audio through 4× Annex 2 and long sinc interpolators."""
    from ..mix_matcher.dsp import _TP_FIR  # Same Annex 2 phases as the StudioHub meter.

    sinc = 4 * firwin(257, 0.25, window=("kaiser", 10))
    phases = (*_TP_FIR, *(sinc[i::4] for i in range(4)))
    tail = max(map(len, phases)) - 1
    history = None
    peak = 0.0

    def scan(block):
        nonlocal history, peak
        joined = np.concatenate((history, block))
        for channel in joined.T:
            for phase in phases:
                filtered = np.convolve(channel, phase, mode="valid")
                peak = max(peak, float(np.max(np.abs(filtered[-len(block):]))))
        history = joined[-tail:].copy()

    for block in blocks:
        check()
        if not len(block):
            continue
        block = np.asarray(block)
        if block.ndim == 1:
            block = block[:, None]
        if history is None:
            history = np.zeros((tail, block.shape[1]), dtype=block.dtype)
        if not np.isfinite(block).all():
            raise ValueError("Non-finite audio samples in true-peak measurement.")
        peak = max(peak, float(np.max(np.abs(block))))
        scan(block)
    if history is not None:
        scan(np.zeros_like(history))
    return peak


def export_peak(path, check):
    with sf.SoundFile(path) as wav:
        return true_peak_amplitude(wav.blocks(blocksize=BLOCK_FRAMES, dtype="float32", always_2d=True), check)


def write_export(source, destination, gain, subtype, check):
    with sf.SoundFile(source) as wav, sf.SoundFile(
        destination, "w", samplerate=wav.samplerate, channels=wav.channels, subtype=subtype,
    ) as out:
        for block in wav.blocks(blocksize=BLOCK_FRAMES, dtype="float32", always_2d=True):
            check()
            _write(out, block * gain)


def overlap_add(source, destination, seconds, overlap_seconds, predict, on_chunk):
    """Crossfade neighboring predictions with complementary half-Hann weights."""
    if not 4 <= seconds <= 15 or overlap_seconds not in (2, 4) or 2 * overlap_seconds > seconds:
        raise ValueError("Invalid Suno Rescue chunk size or overlap.")
    with sf.SoundFile(source) as wav, sf.SoundFile(
        destination, "w", samplerate=wav.samplerate, channels=wav.channels, subtype="FLOAT",
    ) as output:
        window_frames = round(seconds * wav.samplerate)
        overlap = overlap_seconds * wav.samplerate
        hop = window_frames - overlap
        total = 1 + math.ceil(max(0, wav.frames - window_frames) / hop)
        fade = (0.5 - 0.5 * np.cos(np.linspace(0, np.pi, overlap, dtype=np.float32)))[:, None]
        pending = None
        started = time.monotonic()
        for index in range(total):
            wav.seek(index * hop)
            chunk = wav.read(window_frames, dtype="float32", always_2d=True)
            frames = len(chunk)
            if not frames:
                raise ValueError(f"Missing audio in {source}")
            if frames < window_frames:
                chunk = np.pad(chunk, ((0, window_frames - frames), (0, 0)))
            prediction = predict(chunk)
            if prediction.shape != chunk.shape or prediction.dtype != np.float32 or not np.isfinite(prediction).all():
                raise ValueError(f"Model returned invalid fp32 audio of shape {prediction.shape}")
            ready = frames if index + 1 == total else hop
            if pending is not None:
                output.write(pending * (1 - fade) + prediction[:overlap] * fade)
            output.write(prediction[overlap if pending is not None else 0:ready])
            pending = prediction[hop:].copy() if index + 1 < total else None
            elapsed = time.monotonic() - started
            on_chunk(index + 1, total, elapsed / (index + 1) * (total - index - 1))


def limit_bandwidth(samples, input_sr):
    """Give UniverSR true low-rate samples, with the rejected band removed before decimation."""
    return resample_poly(samples, 1, STUDIO_RATE // input_sr, window=("kaiser", 9.0))


def reject_sustained_notes(source, check):
    """Conservatively catch long, stable pitches in material labelled speech or dry rap."""
    analysis_rate = 8_000
    step = analysis_rate // 50
    size = 3 * step
    minimum_lag, maximum_lag = 10, 125
    fft_size = next_fast_len(2 * size - 1)
    previous = np.empty(0, dtype=np.float32)
    notes = []
    with sf.SoundFile(source) as wav:
        for block in wav.blocks(blocksize=2 * wav.samplerate, dtype="float32"):
            check()
            band = np.concatenate((previous, resample_poly(block, 1, wav.samplerate // analysis_rate)))
            for start in range(0, len(band) - size + 1, step):
                frame = band[start:start + size]
                frame = frame - frame.mean()
                spectrum = rfft(frame, n=fft_size)
                similarity = irfft(spectrum.real ** 2 + spectrum.imag ** 2, n=fft_size)[:maximum_lag + 1]
                candidates = similarity[minimum_lag:maximum_lag]
                peaks = np.flatnonzero((candidates > similarity[minimum_lag - 1:maximum_lag - 1])
                                       & (candidates >= similarity[minimum_lag + 1:maximum_lag + 1])
                                       & (candidates > 0.65 * similarity[0]))
                if similarity[0] < size * 1e-6 or not len(peaks):
                    notes.clear()
                    continue
                strongest = candidates[peaks].max()
                lag = int(peaks[np.flatnonzero(candidates[peaks] >= 0.92 * strongest)[0]]) + minimum_lag
                pitch = math.log2(analysis_rate / lag)
                if notes and abs(pitch - notes[0]) > 0.12:
                    notes.clear()
                notes.append(pitch)
                if len(notes) >= 36:
                    raise ValueError("Sustained pitched audio detected. Dry Rap / Speech Rescue requires spoken material.")
            processed = max(0, (len(band) - size) // step + 1) * step
            previous = band[processed:]
