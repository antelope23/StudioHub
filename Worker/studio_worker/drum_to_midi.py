import gc
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
from importlib import import_module
from pathlib import Path
from uuid import uuid4

import mido
import numpy as np
import soundfile as sf
from scipy.signal import find_peaks

from .audio import BLOCK_FRAMES, SAMPLE_RATE, float_wav


TICKS_PER_BEAT = 480
GRID_TICKS = TICKS_PER_BEAT // 16
GM_DRUMS = {
    "kick": 36, "bass_drum": 36, "snare": 38, "snare_drum": 38,
    "hh": 42, "hi_hat": 42, "hihat": 42, "closed_hh": 42, "closed_hi_hat": 42,
    "tom_low": 45, "low_tom": 45, "tom_high": 47, "high_tom": 47, "mid_tom": 47,
    "ride": 51, "ride_cymbal": 51, "crash": 49, "crash_cymbal": 49,
}
COMBINED_STEMS = {"tom", "toms", "cymbal", "cymbals"}
TEMPO_STEMS = ("bass", "drums", "other", "vocals", "guitar", "piano")
MAX_TEMPO_FRAMES = 90 * SAMPLE_RATE


def _tempo_value(bpm):
    if type(bpm) not in (int, float) or not 60_000_000 / 0xFFFFFF <= bpm <= 60_000_000:
        raise ValueError("BPM must be a positive, finite tempo representable in a MIDI file.")
    return mido.bpm2tempo(bpm)


def _rms_envelope(audio, hop, frames=-1):
    energy = []
    for chunk in audio.blocks(blocksize=1024 * hop, frames=frames, dtype="float32", always_2d=True):
        squared = np.mean(chunk * chunk, axis=1)
        if len(squared) % hop:
            squared = np.pad(squared, (0, -len(squared) % hop))
        energy.append(squared.reshape(-1, hop).mean(axis=1))
    if not energy:
        return np.empty(0, dtype=np.float32)
    power = np.concatenate(energy)
    return np.sqrt(np.convolve(np.pad(power, 2), np.full(5, 0.2), mode="valid"))


def _classify(stem, audio, sample):
    if stem in GM_DRUMS:
        return GM_DRUMS[stem]
    audio.seek(min(sample, audio.frames))
    data = audio.read(round(0.075 * audio.samplerate), dtype="float32", always_2d=True)
    if len(data) < 4:
        return 45 if stem in ("tom", "toms") else 49
    channel = data[:, np.argmax(np.mean(data * data, axis=0))]
    fft_size = max(4096, 2 ** math.ceil(math.log2(len(channel))))
    power = np.abs(np.fft.rfft(channel * np.hanning(len(channel)), n=fft_size)) ** 2
    frequencies = np.fft.rfftfreq(fft_size, 1 / audio.samplerate)
    if stem in ("tom", "toms"):
        band = (frequencies >= 55) & (frequencies <= 320)
        if not band.any():
            return 45
        fundamental = frequencies[band][np.argmax(power[band])]
        return 45 if fundamental < 150 else 47
    band = (frequencies >= 1200) & (frequencies <= 12_000)
    if not band.any():
        return 49
    spectrum = power[band] + 1e-12
    flatness = np.exp(np.mean(np.log(spectrum))) / np.mean(spectrum)
    return 49 if flatness >= 0.18 else 51


def _hits(stem, path):
    with sf.SoundFile(path) as audio:
        hop = max(1, round(audio.samplerate * 0.002))
        rms = _rms_envelope(audio, hop)
        if not len(rms) or rms.max() < 0.0002:
            return []
        earlier = np.pad(rms, (3, 0))[:len(rms)]
        attack = np.maximum(rms - earlier, 0)
        # A rise must be steep relative to the local energy as well as loud
        # enough relative to that stem. This rejects most ringing and bleed.
        attack[attack < 0.26 * rms] = 0
        note = GM_DRUMS.get(stem)
        separation = 0.016 if note == 42 else (0.05 if note in (49, 51) or stem.startswith("cymbal") else 0.034)
        peaks, _ = find_peaks(
            np.pad(attack, 1), height=max(0.0002, 0.07 * attack.max()),
            distance=max(1, round(separation * audio.samplerate / hop)),
        )
        peaks = peaks - 1
        hits = []
        for index, peak in enumerate(peaks):
            end = min(len(rms), peak + max(1, round(0.04 * audio.samplerate / hop)))
            if index + 1 < len(peaks):
                end = min(end, peaks[index + 1])
            amplitude = float(rms[peak:end].max())
            sample = peak * hop
            hits.append((sample / audio.samplerate, _classify(stem, audio, sample), amplitude))
        return hits


def write_drum_midi(stems, bpm, directory, *, beat_offset=0.0):
    tempo = _tempo_value(bpm)
    if type(beat_offset) not in (int, float) or not math.isfinite(beat_offset) or beat_offset < 0:
        raise ValueError("beat_offset must be a nonnegative offset in seconds.")
    origin = mido.second2tick(beat_offset, TICKS_PER_BEAT, tempo)
    notes = {}
    mapped = False
    for stem, path in stems.items():
        if stem not in GM_DRUMS and stem not in COMBINED_STEMS:
            continue
        mapped = True
        hits = _hits(stem, path)
        peak_rms = max((rms for _, _, rms in hits), default=1.0)
        for seconds, note, rms in hits:
            tick = mido.second2tick(seconds, TICKS_PER_BEAT, tempo)
            tick = max(0, origin + GRID_TICKS * round((tick - origin) / GRID_TICKS))
            velocity = max(1, min(127, round(127 * math.sqrt(rms / peak_rms))))
            notes[tick, note] = max(notes.get((tick, note), 0), velocity)
    if not mapped:
        raise ValueError("DrumSep did not produce any recognizable GM drum stems.")

    midi = mido.MidiFile(type=0, ticks_per_beat=TICKS_PER_BEAT)
    track = midi.add_track("Drums")
    track.append(mido.MetaMessage("set_tempo", tempo=tempo, time=0))
    events = []
    for (tick, note), velocity in notes.items():
        events.append((tick, True, note, velocity))
        events.append((tick + GRID_TICKS // 2, False, note, 0))
    previous = 0
    for tick, is_on, note, velocity in sorted(events):
        track.append(mido.Message(
            "note_on" if is_on else "note_off", channel=9, note=note, velocity=velocity, time=tick - previous,
        ))
        previous = tick
    output = directory / "drums.mid"
    midi.save(output)
    return output


def _excerpt(source, destination, start):
    with sf.SoundFile(source) as original, float_wav(destination) as output:
        original.seek(start)
        remaining = MAX_TEMPO_FRAMES
        while remaining:
            count = min(BLOCK_FRAMES, remaining)
            output.write(original.read(count, dtype="float32", always_2d=True))
            remaining -= count


def detect_drum_tempo(source):
    """Track the beat on the drum signal without separating other instruments."""
    hop = SAMPLE_RATE // 100
    with sf.SoundFile(source) as audio:
        start = max(0, (audio.frames - MAX_TEMPO_FRAMES) // 2)
        audio.seek(start)
        envelope = _rms_envelope(audio, hop, min(audio.frames, MAX_TEMPO_FRAMES))
    if len(envelope) < 100 or envelope.max(initial=0) < 0.0002:
        return None, 0.0
    from librosa.beat import beat_track

    onsets = np.maximum(0, np.diff(envelope, prepend=0))
    tempo, beats = beat_track(onset_envelope=onsets, sr=SAMPLE_RATE, hop_length=hop, trim=False)
    bpm = float(np.asarray(tempo).item())
    if len(beats) < 2 or not 30 <= bpm <= 300:
        return None, 0.0
    return bpm, (start + int(beats[0]) * hop) / SAMPLE_RATE


def detect_tempo(source, stems, ssd, run_child):
    with tempfile.TemporaryDirectory(prefix=f"{uuid4().hex}-", dir=ssd.path("tmp")) as work:
        directory = Path(work)
        stem_dir = directory / "stems"
        stem_dir.mkdir()
        frames = sf.info(source).frames
        offset = 0.0
        if frames > MAX_TEMPO_FRAMES:
            start = (frames - MAX_TEMPO_FRAMES) // 2
            offset = start / SAMPLE_RATE
            excerpt = directory / "excerpt.wav"
            _excerpt(source, excerpt, start)
            source = excerpt
            for stem in TEMPO_STEMS:
                _excerpt(stems[stem], stem_dir / f"{stem}.wav", start)
        else:
            for stem in TEMPO_STEMS:
                target = stem_dir / f"{stem}.wav"
                try:
                    os.link(stems[stem], target)
                except OSError:
                    shutil.copyfile(stems[stem], target)
        result_dir = directory / "analysis"
        command = [
            sys.executable, "-B", "-c",
            "from studio_worker.drum_to_midi import allin1_cli; allin1_cli()",
            "--model", "harmonix-fold0",
            "--mlx-batch-size", "1", "--no-multiprocess", "--no-ensemble-parallel",
            "--no-mlx-in-memory", "--no-mlx-compile",
            "--mlx-weights-dir", str(ssd.path("models/all-in-one-mlx")),
            "--out-dir", str(result_dir), "--stems-dir", str(stem_dir), str(source),
        ]
        try:
            run_child(command, directory)
        except subprocess.CalledProcessError as exc:
            raise RuntimeError(f"Tempo detection exited with status {exc.returncode}. See stderr.") from exc
        result = json.loads((result_dir / f"{source.stem}.json").read_text(encoding="utf-8"))
        bpm = result.get("bpm")
        _tempo_value(bpm)
        grid = result.get("downbeats") or result.get("beats") or [0.0]
        return bpm, offset + grid[0]


def allin1_cli():
    import mlx.core as mx
    import mlx.nn as nn
    from allin1_mlx.cli import main, make_parser
    from allin1_mlx.models.loaders_mlx import _resolve_fallback_model

    analysis = import_module("allin1_mlx.analyze")
    load_pretrained = analysis.load_pretrained_model_mlx

    class SingleFold(nn.Module):
        def __init__(self, model):
            super().__init__()
            self.model = model
            self.cfg = model.cfg

        def __call__(self, samples, return_embeddings=True):
            result = self.model(samples)
            if not return_embeddings:
                result.embeddings = None
            return result

    mx.set_cache_limit(0)
    original_argv = sys.argv[:]
    try:
        options = make_parser().parse_args()
        cache_dir = options.mlx_weights_dir
        if cache_dir is None:
            raise ValueError("Tempo analysis requires --mlx-weights-dir on the external SSD.")
        # 1.0.14 disables automatic downloads with an explicit weights
        # directory. Seed that directory with its checksum-verified resolver.
        for suffix in (".npz", ".yaml"):
            if (cache_dir / f"{options.model}_mlx{suffix}").is_symlink():
                raise ValueError("Tempo weight files cannot be symlinks.")
        weights = _resolve_fallback_model(options.model, cache_dir=cache_dir)
        sys.argv.extend(("--mlx-weights-path", str(weights)))
        # The pinned CLI passes this keyword to a single fold as well as to ensembles.
        analysis.load_pretrained_model_mlx = lambda *args, **kwargs: SingleFold(load_pretrained(*args, **kwargs))
        main()
    finally:
        analysis.load_pretrained_model_mlx = load_pretrained
        sys.argv[:] = original_argv
        gc.collect()
        mx.clear_cache()
