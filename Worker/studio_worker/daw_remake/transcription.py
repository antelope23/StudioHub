"""SwiftF0 and Spotify Basic Pitch model stages, using ONNX Runtime only."""

import math
from dataclasses import asdict

import numpy as np
import soundfile as sf
from scipy.signal import butter, find_peaks, sosfilt

from ..drum_to_midi import _rms_envelope
from .midi_extract import TimedNote


BASIC_RATE = 22_050
BASIC_HOP = 256
BASIC_SAMPLES = 43_844
BASIC_EDGE_FRAMES = 15
BASIC_EDGE = BASIC_EDGE_FRAMES * BASIC_HOP
BASIC_STRIDE = BASIC_SAMPLES - 2 * BASIC_EDGE


def _mono_blocks(source, rate, check):
    import soxr

    with sf.SoundFile(source) as audio:
        converter = soxr.ResampleStream(audio.samplerate, rate, 1, dtype="float32", quality="HQ")
        for block in audio.blocks(blocksize=65_536, dtype="float32", always_2d=True):
            check()
            yield converter.resample_chunk(block.mean(axis=1), last=audio.tell() == audio.frames)


def _velocity(level):
    return int(np.clip(round(127 * float(level)), 1, 127))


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


def _windows(source, check):
    buffer = np.zeros(BASIC_EDGE, dtype="float32")
    origin = 0
    length = 0
    for block in _mono_blocks(source, BASIC_RATE, check):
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
    for window, start in _windows(source, check):
        check()
        note, onset = session.run(outputs, {input_name: window[None, :, None]})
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
