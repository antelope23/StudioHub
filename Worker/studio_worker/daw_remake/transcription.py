"""SwiftF0 and Spotify Basic Pitch model stages, using ONNX Runtime only."""

import math
from bisect import bisect_left
from dataclasses import asdict

import numpy as np
import soundfile as sf
from scipy.signal import butter, find_peaks, sosfilt

from ..drum_to_midi import _rms_envelope
from .midi_extract import TimedNote, pitch_hz


BASIC_RATE = 22_050
BASIC_HOP = 256
BASIC_SAMPLES = 43_844
BASIC_EDGE_FRAMES = 15
BASIC_EDGE = BASIC_EDGE_FRAMES * BASIC_HOP
BASIC_STRIDE = BASIC_SAMPLES - 2 * BASIC_EDGE


def _mono_blocks(source, rate, check, *, upper=False):
    import soxr

    with sf.SoundFile(source) as audio:
        converter = soxr.ResampleStream(audio.samplerate, rate, 1, dtype="float32", quality="HQ")
        if upper:
            band = butter(4, [155, min(4200, 0.45 * audio.samplerate)], fs=audio.samplerate,
                          btype="bandpass", output="sos").astype("float32")
            state = np.zeros((len(band), 2, audio.channels), dtype="float32")
        for block in audio.blocks(blocksize=65_536, dtype="float32", always_2d=True):
            check()
            if upper:
                block, state = sosfilt(band, block, axis=0, zi=state)
            mono = block.mean(axis=1)
            if upper and audio.channels > 1 and len(block) > 1:
                # Check the mid signal above the remaining sub-bass leakage.
                # Preserve both channels unless the upper line cancels in mono.
                detail = np.diff(block, axis=0)
                energy = np.mean(detail * detail, axis=0)
                if np.mean(detail.mean(axis=1) ** 2) < 0.25 * energy.max():
                    channel = int(np.flatnonzero(energy >= 0.9 * energy.max())[0])
                    mono = block[:, channel]
            yield converter.resample_chunk(mono, last=audio.tell() == audio.frames)


def _velocity(level):
    return int(np.clip(round(127 * float(level)), 1, 127))


def recover_bass(bass, tonal, mix, offset, check):
    """Recover sub-bass transcribed in the accompaniment when the mix confirms its pitch."""
    primary = sorted(bass, key=lambda n: n.start)
    starts = [n.start for n in primary]
    recovered = []
    with sf.SoundFile(mix) as audio:
        rate = audio.samplerate
        fft_size = 1 << (rate - 1).bit_length()
        hz = np.fft.rfftfreq(fft_size, 1 / rate)
        sub = (hz >= 23) & (hz <= 140)
        for note in tonal:
            length = note.end - note.start
            frequency = pitch_hz(note.pitch)
            if not (24 <= frequency <= 100 and length >= 0.16):
                continue
            prev = bisect_left(starts, note.end) - 1
            if prev >= 0 and primary[prev].end > note.start:
                continue
            # Test early and late in the note to distinguish a sustained
            # fundamental from a transient kick or a single passing harmonic.
            width = round(min(length, 0.30) * rate)
            supported = True
            for center in (0.25, 0.75):
                check()
                start = round((offset + note.start + center * length) * rate) - width // 2
                first = round((offset + note.start) * rate)
                last = round((offset + note.end) * rate)
                audio.seek(max(first, min(start, last - width)))
                block = audio.read(width, dtype="float32", always_2d=True)
                if len(block) != width or np.max(np.abs(block)) < .001:
                    supported = False
                    break
                # Combine channel powers to retain bass that cancels in a mono sum.
                spectrum = np.fft.rfft(block * np.hanning(width)[:, None], n=fft_size, axis=0)
                power = np.sum(np.abs(spectrum[sub]) ** 2, axis=1)
                peak = int(power.argmax())
                semitones = 12 * math.log2(hz[sub][peak] / frequency)
                # The Hann-windowed sinusoid's estimated mean-square level
                # must exceed the noise floor and sit within 40 dB of the mix.
                sub_level = 8 * power[peak] / (width ** 2 * block.shape[1])
                floor = max(1e-8, 1e-4 * np.mean(block ** 2))
                if abs(semitones) > .65 or power[peak] < 4 * power.mean() or sub_level < floor:
                    supported = False
                    break
            if supported:
                recovered.append(note)
    return sorted([*primary, *recovered], key=lambda n: n.start)


def swiftf0_notes(source, check):
    from swift_f0 import SwiftF0

    with sf.SoundFile(source) as audio:
        rms = _rms_envelope(audio, max(1, round(0.02 * audio.samplerate)))
        duration = audio.frames / audio.samplerate
    active = rms[rms >= 0.0004]
    if not len(active):
        return []
    gain = float(np.clip(0.12 / np.quantile(active, 0.90), 1, 32))
    gain_db = 20 * math.log10(gain)
    lowpass = butter(2, 240, fs=8_000, output="sos").astype("float32")
    state = np.zeros((len(lowpass), 2), dtype="float32")

    # Interpret 8 kHz mono at 16 kHz to extend SwiftF0's 46.875 Hz floor
    # down to 23.4375 Hz, then restore both the time and frequency scales.
    detector = SwiftF0(threads=1, spin=False)
    stream = detector.stream(fmin=46.875, fmax=360)
    results = []
    for block in _mono_blocks(source, 8_000, check):
        if len(block):
            filtered, state = sosfilt(lowpass, block, zi=state)
            results.append(stream.push(filtered * gain, 16_000))
    results.append(stream.flush())
    notes = []
    start = end = loudest = 0.0
    previous_db = -math.inf
    current = None
    for result in results:
        for t, f, confidence, db in zip(result.timestamps, result.pitch_hz, result.confidence, result.loudness_db):
            time = 2 * float(t)
            voiced = f > 0 and confidence >= 0.5 and db - gain_db > -68
            pitch = round(69 + 12 * math.log2(f / 880)) if voiced else None
            # A new attack can rearticulate the same MIDI pitch before the
            # preceding 808 tail falls below SwiftF0's voicing threshold.
            retrigger = pitch is not None and pitch == current and time - start >= 0.10 and db - previous_db >= 7
            if pitch != current or retrigger:
                if current is not None and end - start + 1e-8 >= 0.07:
                    notes.append(TimedNote(start, end, current, _velocity(loudest)))
                current, start, loudest = pitch, time, 0.0
            end = min(duration, time + 0.032)
            if pitch is not None:
                loudest = max(loudest, 0.65 * confidence + 0.35 * np.clip((db + 56) / 56, 0, 1))
            previous_db = db
    if current is not None and end - start + 1e-8 >= 0.07:
        notes.append(TimedNote(start, end, current, _velocity(loudest)))
    return [asdict(note) for note in notes]


def _windows(source, check, *, upper=False):
    buffer = np.zeros(BASIC_EDGE, dtype="float32")
    origin = 0
    length = 0
    for block in _mono_blocks(source, BASIC_RATE, check, upper=upper):
        length += len(block)
        buffer = np.concatenate((buffer, block))
        while len(buffer) >= BASIC_SAMPLES:
            yield buffer[:BASIC_SAMPLES], origin
            buffer = buffer[BASIC_STRIDE:]
            origin += BASIC_STRIDE
    while origin < length:
        yield np.pad(buffer[:BASIC_SAMPLES], (0, max(0, BASIC_SAMPLES - len(buffer)))), origin
        buffer = buffer[BASIC_STRIDE:]
        origin += BASIC_STRIDE


def _decode(frames, onsets, times, duration):
    from scipy.ndimage import binary_closing

    notes = []
    for pitch, (activation, attack) in enumerate(zip(frames.T, onsets.T), 21):
        alive = activation >= 0.30
        # A two-frame hole is mostly a detector dropout. Retain the endpoints.
        alive |= binary_closing(alive, structure=np.ones(3, dtype=bool))
        edges = np.flatnonzero(np.diff(np.r_[False, alive, False]))
        peaks, _ = find_peaks(np.r_[0, attack, 0], height=0.52, distance=7)
        peaks -= 1
        for start, stop in edges.reshape(-1, 2):
            splits = [start, *(int(p) for p in peaks if start + 7 <= p <= stop - 7), stop]
            for first, last in zip(splits, splits[1:]):
                left, right = float(times[first]), float(times[last]) if last < len(times) else duration
                strength = float(activation[first:last].max())
                if right - left + 1e-8 >= 0.08 and (strength >= 0.50 or attack[first:last].max() >= 0.52):
                    notes.append(TimedNote(left, right, pitch, _velocity(np.mean(activation[first:last]))))
    return sorted(notes, key=lambda n: (n.start, n.pitch))


def basic_pitch_notes(source, weights, check):
    import onnxruntime as ort

    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    options.inter_op_num_threads = 1
    options.enable_cpu_mem_arena = False
    options.add_session_config_entry("session.intra_op.allow_spinning", "0")
    session = ort.InferenceSession(str(weights), sess_options=options, providers=["CPUExecutionProvider"])
    outputs = ["StatefulPartitionedCall:1", "StatefulPartitionedCall:2"]
    input_name = "serving_default_input_2:0"
    duration = sf.info(source).duration
    frames, onsets, positions = [], [], []
    levels = [np.abs(block[::64]) for block in _mono_blocks(source, BASIC_RATE, check, upper=True)]
    level = float(np.quantile(np.concatenate(levels), 0.96)) if any(len(x) for x in levels) else 0.0
    gain = min(64.0, 0.32 / max(level, 0.005))
    upper_windows = _windows(source, check, upper=True)
    for (window, start), (upper, _) in zip(_windows(source, check), upper_windows, strict=True):
        check()
        note, onset = session.run(outputs, {input_name: window[None, :, None]})
        # A loud sub can mask upper voices. Reuse the same graph with the
        # band-limited input only on windows with sparse midrange evidence.
        upper_keys = slice(45 - 21, None)
        if level > 0.0004 and np.mean(note[0, :, upper_keys].max(axis=1) >= 0.5) < 0.3:
            extra_note, extra_onset = session.run(outputs, {input_name: (upper * gain)[None, :, None]})
            note[:, :, upper_keys] = np.maximum(note[:, :, upper_keys], extra_note[:, :, upper_keys])
            onset[:, :, upper_keys] = np.maximum(onset[:, :, upper_keys], extra_onset[:, :, upper_keys])
        note = note[0, BASIC_EDGE_FRAMES:-BASIC_EDGE_FRAMES]
        onset = onset[0, BASIC_EDGE_FRAMES:-BASIC_EDGE_FRAMES]
        times = (start + np.arange(len(note)) * BASIC_HOP) / BASIC_RATE
        keep = (times < duration) & (times < (start + BASIC_STRIDE) / BASIC_RATE)
        frames.append(note[keep])
        onsets.append(onset[keep])
        positions.append(times[keep])
    if not positions:
        return []
    notes = _decode(np.concatenate(frames), np.concatenate(onsets), np.concatenate(positions), duration)
    return [asdict(note) for note in notes]
