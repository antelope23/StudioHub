import argparse
import io
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import mido
import numpy as np
import pytest
import soundfile as sf


SAMPLE_RATE = 44_100


def write_hits(path, hits, length=2.0):
    signal = np.zeros(int(SAMPLE_RATE * length), dtype=np.float32)
    rng = np.random.default_rng(1234)
    for time, frequency, gain, duration in hits:
        start = round(time * SAMPLE_RATE)
        t = np.arange(int(duration * SAMPLE_RATE)) / SAMPLE_RATE
        carrier = rng.normal(size=len(t)) * 0.5 if frequency is None else np.cos(2 * np.pi * frequency * t)
        signal[start:start + len(t)] += carrier * gain * np.exp(-3 * t / duration)
    sf.write(path, signal, SAMPLE_RATE, subtype="FLOAT")
    return path


def midi_contents(path):
    midi = mido.MidiFile(path)
    tick = 0
    onsets = []
    for message in midi.tracks[0]:
        tick += message.time
        if message.type == "note_on" and message.velocity:
            assert message.channel == 9
            onsets.append((tick, message.note, message.velocity))
    return midi, onsets


def test_extracts_gm_onsets_and_dynamics_from_separate_wav_stems(tmp_path):
    from studio_worker.drum_to_midi import write_drum_midi

    stems = {
        "kick": write_hits(tmp_path / "kick.wav", [(0.002, 80, 0.8, 0.09), (0.504, 80, 0.24, 0.09)]),
        "snare": write_hits(tmp_path / "snare.wav", [(0.253, 330, 0.6, 0.09)]),
        "hh": write_hits(tmp_path / "hh.wav", [(0.128, 7000, 0.4, 0.017), (0.159, 7500, 0.3, 0.017)]),
        "toms": write_hits(tmp_path / "toms.wav", [(0.750, 105, 0.4, 0.12), (1.004, 218, 0.45, 0.12)]),
        "ride": write_hits(tmp_path / "ride.wav", [(1.250, 2800, 0.4, 0.13)]),
        "crash": write_hits(tmp_path / "crash.wav", [(1.50, None, 0.4, 0.16)]),
    }
    path = write_drum_midi(stems, 120, tmp_path)
    midi, onsets = midi_contents(path)
    assert path == tmp_path / "drums.mid"
    assert midi.ticks_per_beat == 480
    assert [event.tempo for event in midi.tracks[0] if event.type == "set_tempo"] == [500000]
    assert [(tick, note) for tick, note, _ in onsets] == [
        (0, 36), (120, 42), (150, 42), (240, 38), (480, 36),
        (720, 45), (960, 47), (1200, 51), (1440, 49),
    ]
    assert onsets[0][2] > onsets[4][2] >= 1


def test_five_stem_drums_route_combined_cymbals_and_consider_beat_phase(tmp_path):
    from studio_worker.drum_to_midi import write_drum_midi

    cymbals = write_hits(tmp_path / "cymbals.wav", [(0.015, 2600, 0.5, 0.12), (0.517, None, 0.5, 0.14)])
    path = write_drum_midi({"cymbals": cymbals}, 120, tmp_path, beat_offset=0.0125)
    _, onsets = midi_contents(path)
    assert [(tick, note) for tick, note, _ in onsets] == [(12, 51), (492, 49)]


def test_silence_has_a_tempo_but_no_notes(tmp_path):
    from studio_worker.drum_to_midi import write_drum_midi

    kick = write_hits(tmp_path / "kick.wav", [], length=0.1)
    midi, onsets = midi_contents(write_drum_midi({"kick": kick}, 90, tmp_path))
    assert not onsets
    assert next(event.tempo for event in midi.tracks[0] if event.type == "set_tempo") == 666667
    with pytest.raises(ValueError, match="BPM"):
        write_drum_midi({"kick": kick}, float("nan"), tmp_path)


@pytest.mark.parametrize("first_fails", [False, True])
def test_worker_runs_drumsep_then_bpm_tool_in_unique_ssd_directories(tmp_path, monkeypatch, first_fails):
    from studio_worker import worker
    from studio_worker.restoration import SourceAudio
    from studio_worker.storage import SSD

    ssd = SSD(tmp_path)
    (tmp_path / "tmp").mkdir()
    source = write_hits(tmp_path / "beat.wav", [(0.25, 80, 0.7, 0.07)])
    scratch_paths = []
    observed = []

    def model(catalog, name, source, directory, stems, quality, **callbacks):
        if name == "drumsep":
            assert source.name == "drums.wav"
            observed.append(name)
            return {"kick": write_hits(directory / "kick.wav", [(0.25, 80, 0.7, 0.07)])}
        audio, rate = sf.read(source, always_2d=True)
        outputs = {}
        for stem in stems:
            outputs[stem] = directory / f"{stem}.wav"
            sf.write(outputs[stem], audio * 0.25, rate, subtype="FLOAT")
        return outputs

    def allin1(command, cwd):
        observed.append("tempo")
        scratch_paths.append(cwd)
        assert cwd.is_relative_to(ssd.root / "tmp")
        assert "--stems-dir" in command and "--no-multiprocess" in command
        assert "--no-ensemble-parallel" in command
        assert command[command.index("--mlx-batch-size") + 1] == "1"
        assert command[command.index("--model") + 1] == "harmonix-fold0"
        weights = Path(command[command.index("--mlx-weights-dir") + 1])
        assert weights == ssd.root / "models/all-in-one-mlx"
        stems = Path(command[command.index("--stems-dir") + 1])
        assert {path.stem for path in stems.glob("*.wav")} == {
            "bass", "drums", "vocals", "other", "guitar", "piano",
        }
        if first_fails and len(scratch_paths) == 1:
            raise subprocess.CalledProcessError(4, command)
        output = Path(command[command.index("--out-dir") + 1])
        output.mkdir()
        (output / f"{Path(command[-1]).stem}.json").write_text(
            json.dumps({"bpm": 120, "downbeats": [0.0], "beats": [0.0, 0.5]}),
        )

    monkeypatch.setattr(worker, "run_model", model)
    monkeypatch.setattr(worker, "run_child", allin1)
    monkeypatch.setattr(worker.ModelCatalog, "prepare_tempo", lambda catalog, on_download: on_download(4, 8, 16, 0.25))
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio("pcm_f32le", None))
    requests = io.StringIO("".join(
        json.dumps({"input": str(source), "drum_to_midi": True, "id": str(number)}) + "\n"
        for number in range(2)
    ))
    protocol = io.StringIO()
    worker.serve(requests, protocol, ssd)
    events = [json.loads(line) for line in protocol.getvalue().splitlines()]
    terminal = [event for event in events if event["event"] in ("result", "error")]
    downloads = [event for event in events if event["event"] == "download_progress"]
    assert [item["model_id"] for item in downloads] == ["harmonix-fold0", "harmonix-fold0"]
    assert all(item["downloaded_bytes"] == 4 and item["total_bytes"] == 8 for item in downloads)
    assert [event["event"] for event in terminal] == (["error", "result"] if first_fails else ["result", "result"])
    if first_fails:
        assert "tempo" in terminal[0]["message"].lower()
    for result in terminal[int(first_fails):]:
        assert result["bpm"] == 120
        midi = Path(result["drums_midi"])
        assert midi == Path(result["drum_stems"]["kick"]).with_name("drums.mid")
        assert [(tick, note) for tick, note, _ in midi_contents(midi)[1]] == [(240, 36)]
    assert observed == ["drumsep", "tempo", "drumsep", "tempo"]
    assert scratch_paths[0] != scratch_paths[1]


def test_tempo_excerpt_restores_the_beat_origin_on_the_full_timeline(tmp_path, monkeypatch):
    from studio_worker import drum_to_midi
    from studio_worker.storage import SSD

    ssd = SSD(tmp_path)
    (tmp_path / "tmp").mkdir()
    monkeypatch.setattr(drum_to_midi, "MAX_TEMPO_FRAMES", SAMPLE_RATE)
    source = tmp_path / "long.wav"
    sf.write(source, np.zeros((2 * SAMPLE_RATE, 2), dtype=np.float32), SAMPLE_RATE, subtype="FLOAT")
    stems = dict.fromkeys(("bass", "drums", "other", "vocals", "guitar", "piano"), source)

    def allin1(command, cwd):
        excerpt = Path(command[-1])
        assert excerpt.is_relative_to(cwd)
        assert sf.info(excerpt).frames == SAMPLE_RATE
        result_dir = Path(command[command.index("--out-dir") + 1])
        result_dir.mkdir()
        (result_dir / "excerpt.json").write_text('{"bpm": 100, "beats": [0.1]}')

    assert drum_to_midi.detect_tempo(source, stems, ssd, allin1) == (100, 0.6)


def test_tempo_cli_populates_a_fresh_ssd_weights_directory_before_analysis(tmp_path, monkeypatch):
    from studio_worker.drum_to_midi import allin1_cli

    weights = tmp_path / "fresh_weights"
    weights.mkdir()
    monkeypatch.setattr(sys, "argv", ["allin1-mlx", "--model", "harmonix-fold0", "--mlx-weights-dir", str(weights)])
    parser = argparse.ArgumentParser()
    parser.add_argument("--model")
    parser.add_argument("--mlx-weights-dir", type=Path)
    calls = []

    def resolve(model, cache_dir):
        assert cache_dir == weights
        calls.append("verify")
        for suffix in (".npz", ".yaml"):
            (cache_dir / f"{model}_mlx{suffix}").touch()
        return cache_dir / f"{model}_mlx.npz"

    def analyze():
        assert (weights / "harmonix-fold0_mlx.npz").exists()
        assert (weights / "harmonix-fold0_mlx.yaml").exists()
        assert sys.argv[-2:] == ["--mlx-weights-path", str(weights / "harmonix-fold0_mlx.npz")]
        assert analysis.load_pretrained_model_mlx()(None, return_embeddings=False).embeddings is None
        calls.append("analyze")

    class Model:
        cfg = object()

        def __call__(self, samples):
            return SimpleNamespace(embeddings=1)

    analysis = SimpleNamespace(load_pretrained_model_mlx=Model)
    core = SimpleNamespace(
        set_cache_limit=lambda limit: calls.append(limit), clear_cache=lambda: calls.append("clear"),
    )
    nn = SimpleNamespace(Module=object)
    monkeypatch.setitem(sys.modules, "mlx", SimpleNamespace(core=core, nn=nn))
    monkeypatch.setitem(sys.modules, "mlx.core", core)
    monkeypatch.setitem(sys.modules, "mlx.nn", nn)
    monkeypatch.setitem(sys.modules, "allin1_mlx.analyze", analysis)
    monkeypatch.setitem(sys.modules, "allin1_mlx.cli", SimpleNamespace(main=analyze, make_parser=lambda: parser))
    monkeypatch.setitem(sys.modules, "allin1_mlx.models.loaders_mlx", SimpleNamespace(_resolve_fallback_model=resolve))
    allin1_cli()
    assert calls == [0, "verify", "analyze", "clear"]
