import io
import json
import math
import os
import shutil
import sys
from pathlib import Path

import mido
import numpy as np
import pytest
import soundfile as sf

from studio_worker.storage import SSD


RATE = 44_100
GUIDE_RATE = 48_000
STEMS = ("vocals", "bass", "drums", "other", "kick", "snare", "hihat", "perc")


@pytest.fixture
def ssd(tmp_path):
    root = tmp_path / "Volumes" / "Z Slim" / "StudioHub"
    root.mkdir(parents=True)
    return SSD(root)


def pulse_hits(path, hits, length=4, rate=RATE):
    samples = np.zeros(round(length * rate), dtype=np.float32)
    for seconds, hz, level, duration in hits:
        start = round(seconds * rate)
        t = np.arange(round(duration * rate)) / rate
        samples[start:start + len(t)] += level * np.cos(2 * np.pi * hz * t) * np.exp(-3 * t / duration)
    sf.write(path, np.column_stack((samples, samples)), rate, subtype="FLOAT")
    return path


def test_stem_cache_uses_content_hash_and_render_parameters(ssd, tmp_path):
    from studio_worker.daw_remake.stem_cache import StemCache, source_digest

    source = pulse_hits(tmp_path / "original.wav", [(0.23, 49, 0.6, 0.15)], length=1)
    copy = tmp_path / "same contents.wav"
    shutil.copyfile(source, copy)
    cache = StemCache(ssd)
    calls = []

    def build(directory):
        calls.append(directory)
        for stem in STEMS:
            shutil.copyfile(source, directory / f"{stem}.wav")

    params = {"model": "roformer", "window": [0, RATE]}
    first, hit = cache.get_or_create(source_digest(source), params, RATE, build)
    assert not hit and set(first) == set(STEMS)
    assert first["kick"].is_relative_to(ssd.root / "cache/stems" / source_digest(source))
    same, hit = cache.get_or_create(source_digest(copy), dict(reversed(list(params.items()))), RATE, build)
    assert hit and same == first and len(calls) == 1

    second, hit = cache.get_or_create(source_digest(source), {**params, "model": "drop-in"}, RATE, build)
    assert not hit and second != first and len(calls) == 2

    first["kick"].write_bytes(b"partial WAV")
    repaired, hit = cache.get_or_create(source_digest(source), params, RATE, build)
    assert not hit and len(calls) == 3 and sf.info(repaired["kick"]).frames == RATE
    pulse_hits(copy, [(0.23, 79, 0.6, 0.15)], length=1)
    assert source_digest(copy) != source_digest(source)


def test_failed_stem_builder_never_becomes_a_cache_hit(ssd, tmp_path):
    from studio_worker.daw_remake.stem_cache import StemCache, source_digest

    source = pulse_hits(tmp_path / "track.wav", [], length=1)
    cache = StemCache(ssd)
    digest = source_digest(source)

    def build(directory):
        shutil.copyfile(source, directory / "kick.wav")
        raise RuntimeError("model interrupted")

    with pytest.raises(RuntimeError, match="model interrupted"):
        cache.get_or_create(digest, {"model": "test"}, RATE, build)
    assert cache.lookup(digest, {"model": "test"}, RATE) is None


def make_grid(beat_times, *, scope="full_track", duration=None, segments=(), **options):
    from studio_worker.daw_remake.grid_lock import select_grid

    return select_grid(duration=beat_times[-1] if duration is None else duration, beats=beat_times,
                       downbeats=beat_times[::4], segments=segments, scope=scope, **options)


def test_raw_logic_guide_starts_at_bar_one_without_time_warp(tmp_path):
    from studio_worker.daw_remake.grid_lock import trim_audio

    origin = 0.142
    source = pulse_hits(tmp_path / "input.wav", [(origin, 149, 0.8, 0.12), (1.112, 149, 0.8, 0.1)],
                        length=2.2, rate=GUIDE_RATE)
    grid = make_grid([origin, 0.622, 1.112, 1.636, 2.142], duration=2.2)
    result = tmp_path / "vocal_logic_raw_bar1.wav"
    trim_audio(source, result, grid.start_sec, grid.end_sec, rate=GUIDE_RATE)
    raw, _ = sf.read(source, dtype="float32")
    cut, _ = sf.read(result, dtype="float32")
    assert grid.start_sec == pytest.approx(origin, abs=1 / RATE)
    assert cut[0, 0] == pytest.approx(0.8)
    np.testing.assert_array_equal(cut, raw[6816:])
    assert grid.is_variable_tempo


def test_hook_selects_labeled_chorus_and_snaps_explicit_range():
    beats = [0.2 + n * 0.5 for n in range(129)]
    segments = ({"start": 0.0, "end": 16.2, "label": "intro"},
                {"start": 16.22, "end": 48.16, "label": "chorus"})
    grid = make_grid(beats, scope="hook_loop", segments=segments)
    assert grid.start_sec == pytest.approx(16.2)
    assert grid.bars_count == 16
    assert grid.end_sec == pytest.approx(48.2)
    assert grid.markers == (("Chorus", 0.0),)

    grid = make_grid(beats, scope="hook_loop", start_sec=17.82, end_sec=34.42)
    assert (grid.start_sec, grid.end_sec, grid.bars_count) == pytest.approx((18.2, 34.2, 8))
    with pytest.raises(ValueError, match="start_sec.*end_sec"):
        make_grid(beats, scope="hook_loop", start_sec=18)


def test_hook_uses_loudest_eight_complete_bars():
    origin = 0.2
    beats = [origin + n * 0.5 for n in range(97)]
    energy = np.zeros(4820)
    energy[3220:] = 1.0
    grid = make_grid(beats, scope="hook_loop", energy=energy, energy_hop_sec=0.01)
    assert grid.start_sec == pytest.approx(32.2)
    assert grid.bars_count == 8


def test_constant_bpm_stretch_uses_canonical_map_and_exact_output_frames(ssd, tmp_path):
    from studio_worker.daw_remake.grid_lock import stretch_guide
    from studio_worker.vocal_align.warp import WarpMap

    grid = make_grid([0.0, 0.44, 1.02, 1.48, 2.0], bpm_step=0.5)
    source = pulse_hits(tmp_path / "guide in.wav", [(0.44, 149, 0.8, 0.10)], length=2.0, rate=GUIDE_RATE)
    output = tmp_path / "guide out.wav"
    mapping = tmp_path / "tempo warp map.json"
    grid.warp_map().write(mapping)
    native = Path(os.environ.get("STUDIOHUB_SSD_ROOT", "/unavailable")) / "bin/studio-stretch-cli"

    def run(command):
        assert command[1:] == ["--input", str(source), "--output", str(output), "--warp-map", str(mapping)]
        if native.is_file() and os.access(native, os.X_OK):
            import subprocess

            subprocess.run([str(native), *command[1:]], check=True)
            return
        warp = WarpMap.read(mapping)
        source_frames, target_frames = warp.frames(GUIDE_RATE, GUIDE_RATE * 2)
        samples, rate = sf.read(source, dtype="float32", always_2d=True)
        indices = np.interp(np.arange(target_frames[-1]), target_frames, source_frames)
        warped = np.column_stack([np.interp(indices, np.arange(len(samples)), channel) for channel in samples.T])
        sf.write(output, warped, rate, subtype="FLOAT")

    stretch_guide(Path("/native/studio-stretch-cli"), source, output, mapping, run)
    anchors = json.loads(mapping.read_text())
    assert [a["src_sec"] for a in anchors] == pytest.approx([0.0, 0.44, 1.02, 1.48, 2.0])
    assert [a["dst_sec"] for a in anchors] == pytest.approx([0.0, 0.5, 1.0, 1.5, 2.0])
    assert all(set(anchor) == {"src_sec", "dst_sec", "kind"} for anchor in anchors)
    samples, rate = sf.read(output, dtype="float32")
    assert rate == GUIDE_RATE and samples.shape == (96_000, 2)
    loud = np.flatnonzero(np.abs(samples[:, 0]) > 0.25)
    assert len(loud) and loud[0] / rate == pytest.approx(0.5, abs=0.055)


def midi_messages(track, kind):
    tick = 0
    result = []
    for message in track:
        tick += message.time
        if message.type == kind:
            result.append((tick, message))
    return result


def test_master_has_six_named_music_tracks_and_a_variable_tempo_conductor(tmp_path):
    from studio_worker.daw_remake.midi_extract import BeatNote, write_midi

    beats = [0.142, 0.582, 1.162, 1.622, 2.142, 2.642, 3.142, 3.642, 4.142, 4.642]
    segments = [{"start": 0.0, "end": 2.142, "label": "intro"},
                {"start": 2.142, "end": 4.142, "label": "verse"},
                {"start": 4.142, "end": 4.642, "label": "chorus"}]
    grid = make_grid(beats, segments=segments)
    parts = {role: [BeatNote(1.0, 1.25, note, 90)] for role, note in
             zip(("bass_808", "chords", "melody", "kick_midi", "snare_midi", "hihat_midi", "perc_midi"),
                 (31, 56, 71, 36, 38, 42, 51), strict=True)}
    exports = write_midi(tmp_path, grid, "G# minor", parts)
    logic = mido.MidiFile(exports["all_midi"])
    assert logic.type == 1
    assert [track.name for track in logic.tracks[1:]] == [
        "808 Bass", "Chords", "Top Melody", "Kick", "Snare", "Hi-Hat / Perc",
    ]
    conductor = logic.tracks[0]
    assert [(tick / logic.ticks_per_beat, event.text) for tick, event in midi_messages(conductor, "marker")] == [
        (0.0, "Intro"), (4.0, "Verse"), (8.0, "Chorus"),
    ]
    assert [(tick / logic.ticks_per_beat, event.tempo) for tick, event in midi_messages(conductor, "set_tempo")][:4] == [
        (0.0, 440_000), (1.0, 580_000), (2.0, 460_000), (3.0, 520_000),
    ]
    assert [event.note for _, event in midi_messages(logic.tracks[-1], "note_on")] == [42, 51]
    assert [event.channel for _, event in midi_messages(logic.tracks[-1], "note_on")] == [9, 9]
    flat = mido.MidiFile(exports["fl_all_midi"])
    assert len(midi_messages(flat.tracks[0], "set_tempo")) == 1
    fl_channels = [{event.channel for _, event in midi_messages(track, "note_on")} for track in flat.tracks[1:]]
    assert len({c for track in fl_channels for c in track}) == 6
    assert logic.filename != flat.filename
    for role, filename in {"bass_808": "808_Bass", "chords": "Chords", "melody": "Top_Melody",
                           "kick_midi": "Kick", "snare_midi": "Snare", "hihat_midi": "HiHat", "perc_midi": "Perc"}.items():
        assert exports[role].name == f"{filename}.mid"
        assert midi_messages(mido.MidiFile(exports[role]).tracks[0], "note_on")


def test_harmony_rejects_short_and_out_of_key_events_then_splits_chords_and_top_line():
    from studio_worker.daw_remake.midi_extract import TimedNote, harmonic_parts

    grid = make_grid([0.0, 0.5, 1.0, 1.5, 2.0])
    notes = [TimedNote(0.0, 2.0, p, 91) for p in (56, 59, 63)]
    notes += [TimedNote(0.04, 0.11, 80, 90), TimedNote(0.0, 1.0, 72, 100),
              TimedNote(0.21, 0.44, 68, 94), TimedNote(0.70, 0.98, 71, 94)]
    chord_notes, melody, progression = harmonic_parts(notes, grid, "G# minor")
    assert [(n.pitch, n.start, n.end) for n in chord_notes] == [(56, 0, 4), (59, 0, 4), (63, 0, 4)]
    assert [n.pitch for n in melody] == [68, 71]
    assert progression == [{"bar": 1, "beat": 1, "chord": "G#m", "duration_beats": 4.0}]


def test_bass_is_denoised_before_sixteenth_quantization_and_reports_root():
    from studio_worker.daw_remake.midi_extract import TimedNote, bass_part

    grid = make_grid([0.0, 0.5, 1.0, 1.5, 2.0])
    notes = [TimedNote(0.025, 0.09, 29, 99), TimedNote(0.116, 0.362, 31, 88),
             TimedNote(0.52, 0.89, 31, 90), TimedNote(1.013, 1.246, 30, 82)]
    bass, root = bass_part(notes, grid, "G minor")
    assert [(n.start, n.end) for n in bass] == [(0.25, 0.75), (1.0, 1.75), (2.0, 2.5)]
    assert all(n.pitch % 12 in {7, 9, 10, 0, 2, 3, 5} for n in bass)
    assert root == "G1 · 49 Hz"


def test_top_three_oneshots_prefer_clean_attacks_and_find_kick_fundamental(tmp_path):
    from studio_worker.daw_remake.midi_extract import drum_hits
    from studio_worker.daw_remake.oneshots import extract_oneshots

    times = (0.31, 1.02, 1.73, 2.44, 3.15)
    kick = pulse_hits(tmp_path / "kick.wav", [(t, 49, 0.82, 0.17) for t in times])
    snare = pulse_hits(tmp_path / "snare.wav", [(times[i], 220, 0.95, 0.095) for i in (0, 4)])
    hat = pulse_hits(tmp_path / "hihat.wav", [(0.68, 6400, 0.65, 0.05)])
    perc = pulse_hits(tmp_path / "perc.wav", [])
    stems = dict(kick=kick, snare=snare, hihat=hat, perc=perc)
    shots = extract_oneshots(stems, drum_hits(stems), tmp_path / "one shots")
    best = [shot for shot in shots if shot.role == "kick_shot"]
    assert {round(shot.onset_sec, 1) for shot in best} == {1.0, 1.7, 2.4}
    assert [shot.path.name for shot in best] == [f"Kick_{i}_49Hz_G1.wav" for i in (1, 2, 3)]
    assert all(shot.note_hint == "G1 · 49 Hz" for shot in best)
    assert sum(shot.role == "snare_shot" for shot in shots) == 2
    assert sum(shot.role == "hihat_shot" for shot in shots) == 1
    for shot in shots:
        cut, rate = sf.read(shot.path, dtype="float32")
        assert rate == GUIDE_RATE
        assert np.max(np.abs(cut)) == pytest.approx(10 ** (-1 / 20), abs=1e-6)
        assert np.max(np.abs(cut[[0, -1]])) < 1e-5


@pytest.fixture
def deterministic_models(monkeypatch):
    from studio_worker.daw_remake import pipeline
    from studio_worker.daw_remake.midi_extract import TimedNote

    separated = []

    def separate(_runner, _catalog, _profile, source, output):
        separated.append(source)
        for stem in STEMS:
            shutil.copyfile(source, output / f"{stem}.wav")

    def transcribe(_runner, _profile, _clips, _work):
        return [TimedNote(0.0, 0.4, 31, 90)], [TimedNote(0.0, 1.2, p, 90) for p in (55, 58, 62)]

    monkeypatch.setattr(pipeline, "separate_stems", separate)
    monkeypatch.setattr(pipeline, "transcribe", transcribe)
    return separated


def test_pipeline_publishes_manifest_contract_and_reuses_full_stems_for_hook(ssd, tmp_path, deterministic_models):
    from studio_worker import worker
    from studio_worker.daw_remake import run_remake

    # Constant exact-length source makes the stretch an identity.
    source = pulse_hits(tmp_path / "Private beat.wav", [(0.25, 49, 0.8, 0.14)], length=18.25)
    beats = [0.25 + 0.5 * i for i in range(37)]
    options = {"beat_finder": {"audio": {"musicalKey": "G minor"}, "structure": {
        "beats": beats, "downbeats": beats[::4],
        "segments": [{"startSeconds": 4.25, "endSeconds": 18.257, "label": "chorus"}],
    }}}
    full = run_remake(source, options=options | {"scope": "full_track"}, ssd=ssd)
    protocol = io.StringIO()
    request = {"id": "hook", "action": "v3", "module": "daw_remake", "input": str(source),
               "options": options | {"use_chorus_range": True}}
    worker.serve([json.dumps(request)], protocol, ssd)
    events = [json.loads(line) for line in protocol.getvalue().splitlines()]
    assert all((e["id"], e["action"], e["module"]) == ("hook", "v3", "daw_remake") for e in events)
    assert events[-1]["event"] == "result", events
    hook = Path(events[-1]["manifest_path"])
    assert events[-1]["artifacts"] == [{"role": "remake_manifest", "path": str(hook), "media_type": "application/json"}]
    progress = [e for e in events if e["event"] == "progress"]
    assert [e["progress"] for e in progress] == sorted(e["progress"] for e in progress)
    assert any(e.get("eta_sec", 0) > 0 for e in progress)
    assert len(deterministic_models) == 1
    for path, scope, hit, bars, offset in ((full, "full_track", False, 9, 0.25), (hook, "hook_loop", True, 7, 4.25)):
        assert path.name == "remake_manifest.json"
        doc = json.loads(path.read_text())
        assert set(doc) == {"schema_version", "track_title", "source_path", "scope", "bpm",
                            "is_variable_tempo", "key", "bars_count", "downbeat_offset_sec",
                            "chord_progression", "master_midi_path", "chips", "cache_hit", "output_dir"}
        assert doc["schema_version"] == 1
        assert doc["track_title"] == "Private beat" and doc["source_path"] == str(source)
        assert doc["output_dir"] == str(path.parent)
        assert (doc["scope"], doc["cache_hit"], doc["bars_count"]) == (scope, hit, bars)
        assert (doc["bpm"], doc["downbeat_offset_sec"]) == (120.0, offset)
        assert doc["is_variable_tempo"] is False
        assert Path(doc["master_midi_path"]).name == "Master_ALL_120bpm_Gm.mid"
        assert {"all_midi", "chords", "melody", "bass_808", "kick_midi", "snare_midi", "hihat_midi",
                "perc_midi", "vocal_bar1", "instrumental_bar1", "vocal_logic_raw"} <= {
                    c["role"] for c in doc["chips"]
                }
        assert len({c["id"] for c in doc["chips"]}) == len(doc["chips"])
        for chip in doc["chips"]:
            assert set(chip) == {"id", "category", "role", "label", "subtitle", "file_path",
                                 "daw_hint", "duration_sec", "note_hint"}
            assert chip["daw_hint"] in {"both", "logic_pro", "fl_studio"}
            assert chip["category"] in {"master_midi", "midi", "audio_guide", "oneshot"}
            file = Path(chip["file_path"])
            assert file.is_file() and file.is_relative_to(path.parent)
            assert math.isfinite(chip["duration_sec"]) and chip["duration_sec"] > 0
            assert isinstance(chip["note_hint"], str)
            if file.suffix == ".wav":
                assert sf.info(file).samplerate == GUIDE_RATE
        for chord in doc["chord_progression"]:
            assert set(chord) == {"bar", "beat", "chord", "duration_beats"}


def test_remake_reserves_the_shared_inference_lock_and_can_cancel_while_waiting(ssd, tmp_path, monkeypatch):
    from studio_worker.daw_remake import pipeline
    from studio_worker.release3.contracts import V3Error
    from studio_worker.storage import inference_lock_fds

    source = pulse_hits(tmp_path / "source.wav", [], length=1)
    called = False

    def run(_source, _options, _runner, _work, destination, _emit):
        nonlocal called
        called = True
        assert inference_lock_fds()
        with pytest.raises(RuntimeError, match="already running"):
            with ssd.inference_lock():
                pytest.fail("Remake and another inference job acquired the SSD together")
        return destination / "remake_manifest.json"

    monkeypatch.setattr(pipeline, "_run", run)
    checks = 0

    def cancel():
        nonlocal checks
        checks += 1
        if checks == 3:
            raise V3Error("cancelled", "cancelled in the SSD queue")

    with ssd.inference_lock(), pytest.raises(V3Error, match="cancelled in the SSD queue"):
        pipeline.run_remake(source, ssd=ssd, check_cancelled=cancel)
    assert not called
    pipeline.run_remake(source, ssd=ssd)
    assert called


def test_worker_cancel_before_terminal_publication_removes_completed_kit(ssd, tmp_path, monkeypatch):
    from studio_worker import worker
    from studio_worker.daw_remake import pipeline
    from studio_worker.release3.runtime import Cancellation

    def render(_source, _options, _runner, _work, destination, _emit):
        destination.mkdir()
        manifest = destination / "remake_manifest.json"
        manifest.write_text("{}")
        return manifest

    class CancelAtPublication(Cancellation):
        def check(self):
            if list((ssd.root / "outputs/daw_remake").glob("*/remake_manifest.json")):
                assert not list((ssd.root / "tmp/daw_remake").iterdir())
                self.requested = True
            super().check()

    monkeypatch.setattr(pipeline, "_run", render)
    source = pulse_hits(tmp_path / "source.wav", [], length=1)
    request = {"id": "hook", "action": "v3", "module": "daw_remake", "input": str(source), "options": {}}
    protocol = io.StringIO()
    worker.serve([json.dumps(request)], protocol, ssd, CancelAtPublication())
    events = [json.loads(line) for line in protocol.getvalue().splitlines()]
    assert events[-1]["event"] == "error" and events[-1]["code"] == "cancelled"
    assert not list((ssd.root / "outputs/daw_remake").iterdir())


def test_stage_admits_warning_pressure_and_rejects_critical(ssd, monkeypatch):
    from studio_worker.daw_remake import runtime
    from studio_worker.release3 import runtime as memory

    runner = runtime.StageRunner(ssd, check=lambda: None)
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    runner.call([sys.executable, "-c", "pass"], ssd.root)
    monkeypatch.setattr(memory, "pressure", lambda: 4)
    with pytest.raises(runtime.RemakeError, match="critical memory pressure"):
        runner.call([sys.executable, "-c", "pass"], ssd.root)


def test_child_does_not_finish_after_crossing_combined_memory_limit(ssd, monkeypatch):
    from studio_worker.daw_remake import runtime
    from studio_worker.release3 import runtime as memory

    runner = runtime.StageRunner(ssd, check=lambda: None)
    worker_pid = os.getpid()
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    monkeypatch.setattr(memory, "stage_footprint",
                        lambda pid: (80_000_000,) * 2 if pid == worker_pid else (8_450_000_000,) * 2)
    with pytest.raises(runtime.RemakeError) as failure:
        runner.call([sys.executable, "-c", "import time; time.sleep(2)"], ssd.root)
    assert failure.value.code == "memory_budget_exceeded"


def test_remake_admits_the_release_footprint_and_does_not_cap_mps_below_the_watchdog(ssd, monkeypatch):
    from studio_worker.daw_remake import runtime
    from studio_worker.release3 import runtime as memory

    worker_pid = os.getpid()
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    monkeypatch.setattr(memory, "stage_footprint",
                        lambda pid: (100_000_000,) * 2 if pid == worker_pid else (2_373_790_344,) * 2)
    runner = runtime.StageRunner(ssd, check=lambda: None)
    runner.call([sys.executable, "-c",
                 "import os; assert float(os.environ['PYTORCH_MPS_HIGH_WATERMARK_RATIO']) == 1.0"], ssd.root)


def test_measured_bar_survives_tempo_change_without_invented_beats():
    beats = [0, .5, 1, 1.55, 2.1, 2.4, 2.7, 3, 3.3, 3.6, 3.9, 4.2, 4.5, 4.8, 5.1, 5.4, 5.7]
    grid = make_grid(beats)
    assert grid.beat_times == pytest.approx(beats)
    assert grid.bars_count == 4


def test_explicit_bar_origin_is_honored_with_a_measured_beat_array():
    from studio_worker.daw_remake.grid_lock import select_grid

    grid = select_grid(duration=5, scope="full_track", beats=np.arange(0, 5.01, .5).tolist(), beat_offset=1)
    assert grid.start_sec == 1
    assert grid.beat_times == (0, .5, 1, 1.5, 2, 2.5, 3, 3.5, 4)
    assert grid.bars_count == 2


@pytest.mark.parametrize("level", [1.0, 0.008])
def test_swiftf0_synthesized_sub_bass_below_its_native_frequency_range(tmp_path, level):
    pytest.importorskip("swift_f0")
    from studio_worker.daw_remake.transcription import swiftf0_notes

    source = tmp_path / "sub.wav"
    samples = np.zeros(RATE * 2)
    time = np.arange(RATE) / RATE
    envelope = np.minimum(time / 0.035, 1.0) * np.minimum((1 - time) / 0.06, 1.0)
    # D1 at 36.708 Hz, with harmonics typical of a driven 808 patch.
    samples[RATE // 4:RATE + RATE // 4] = 0.3 * envelope * sum(
        np.sin(2 * np.pi * 36.708 * h * time) / h ** 1.4 for h in range(1, 7)
    )
    sf.write(source, samples * level, RATE, subtype="FLOAT")
    notes = swiftf0_notes(source, lambda: None)
    held = [n for n in notes if n["end"] - n["start"] > 0.4]
    assert [n["pitch"] for n in held] == [26]
    assert held[0]["start"] == pytest.approx(0.25, abs=0.07)
    assert held[0]["end"] == pytest.approx(1.25, abs=0.07)


def test_pinned_onnx_graph_detects_polyphony_across_its_window_boundary(tmp_path):
    pytest.importorskip("onnxruntime")
    from studio_worker.daw_remake.pipeline import CATALOG
    from studio_worker.daw_remake.transcription import basic_pitch_notes

    model = json.loads(CATALOG.read_text())["basic_pitch"]
    weights = Path(os.environ.get("STUDIOHUB_SSD_ROOT", "/unavailable")) / model["file"]
    if not weights.is_file():
        pytest.skip("Install the Basic Pitch ONNX asset with setup_remake_deps.sh.")
    samples = np.zeros(RATE * 3)
    time = np.arange(int(RATE * 1.6)) / RATE
    envelope = np.minimum(time / 0.04, 1.0) * np.minimum((1.6 - time) / 0.07, 1.0)
    samples[RATE:RATE + len(time)] = 0.12 * envelope * sum(
        np.sin(2 * np.pi * hz * h * time) / h ** 1.4 for hz in (196, 233.082, 293.665) for h in range(1, 7)
    )
    source = tmp_path / "G minor triad.wav"
    sf.write(source, samples, RATE, subtype="FLOAT")
    notes = basic_pitch_notes(source, weights, lambda: None)
    sustained = sorted([n for n in notes if n["end"] - n["start"] > 1.0], key=lambda n: n["pitch"])
    assert [n["pitch"] for n in sustained] == [55, 58, 62]
    assert all(n["start"] == pytest.approx(1.0, abs=0.08) for n in sustained)


def test_drumsep_percussion_keeps_tom_and_cymbal_classes_after_audio_mix(ssd, tmp_path, monkeypatch):
    from studio_worker.daw_remake import pipeline
    from studio_worker.daw_remake.midi_extract import drum_hits

    source = pulse_hits(tmp_path / "mix.wav", [], length=1)

    def predict(_runner, _catalog, _spec, stage, _model, _source, out):
        out.mkdir()
        if stage == "roformer":
            return {name: pulse_hits(out / f"{name}.wav", [], length=1)
                    for name in ("bass", "drums", "vocals", "other")}
        return {"toms": pulse_hits(out / "toms.wav", [(0.20, 100, 0.8, 0.13)], length=1),
                "ride": pulse_hits(out / "ride.wav", [(0.45, 3200, 0.6, 0.1)], length=1),
                **{name: pulse_hits(out / f"{name}.wav", [], length=1) for name in ("kick", "snare", "hh")}}

    monkeypatch.setattr(pipeline, "_predict", predict)
    output = ssd.root / "stems"
    output.mkdir()
    pipeline.separate_stems(None, None, {"model": "roformer", "drum_model": "drumsep"}, source, output)
    stems = {name: output / f"{name}.wav" for name in STEMS}
    hits = drum_hits(stems, percussion=pipeline._cached_percussion(stems["perc"], ssd, 0.2, 0.7))["perc"]
    assert {note for _, note, _ in hits} == {45, 51}
    assert [time for time, note, _ in hits if note == 45][0] == pytest.approx(0.0, abs=0.005)


def test_remake_drum_gate_drops_bleed_but_keeps_quiet_hits(tmp_path):
    from studio_worker.daw_remake.midi_extract import drum_hits, drum_parts

    kick = pulse_hits(tmp_path / "kick.wav", [(0.25, 55, 0.8, 0.12), (0.50, 55, 0.024, 0.12),
                                             (0.75, 55, 0.12, 0.12), (1.0, 55, 0.005, 0.12)])
    snare = pulse_hits(tmp_path / "snare.wav", [(0.5, 230, 0.005, 0.08)])
    silent = pulse_hits(tmp_path / "silent.wav", [])
    hits = drum_hits(dict(kick=kick, snare=snare, hihat=silent, perc=silent),
                     percussion=[(0.25, 45, 0.3), (0.5, 45, 0.015), (0.75, 51, 0.007), (1.0, 49, 0.003)])
    parts = drum_parts(hits, make_grid([n * 0.5 for n in range(9)]))
    assert [note.start for note in parts["kick_midi"]] == [0.5, 1.5]
    assert parts["kick_midi"][1].velocity < parts["kick_midi"][0].velocity
    assert not parts["snare_midi"]
    assert [(note.start, note.pitch) for note in parts["perc_midi"]] == [(0.5, 45), (1.5, 51)]


def test_swiftf0_splits_same_note_808_retriggers_over_a_voiced_tail(tmp_path):
    pytest.importorskip("swift_f0")
    from studio_worker.daw_remake.transcription import swiftf0_notes

    time = np.arange(2 * RATE) / RATE
    envelope = np.zeros(len(time))
    for attack in (0.25, 0.62):
        active = time >= attack
        envelope[active] += 0.29 * np.exp(-3.8 * (time[active] - attack))
    signal = envelope * (np.sin(2 * np.pi * 49 * time) + 0.22 * np.sin(2 * np.pi * 98 * time))
    source = tmp_path / "retrigger.wav"
    sf.write(source, signal, RATE, subtype="FLOAT")
    notes = [note for note in swiftf0_notes(source, lambda: None) if note["pitch"] == 31]
    assert len(notes) == 2
    assert [note["start"] for note in notes] == pytest.approx([0.25, 0.62], abs=0.075)


def test_audio_beat_detection_refines_the_first_attack_and_retains_tempo_drift(tmp_path):
    from studio_worker.daw_remake.beat_analysis import analyze
    from studio_worker.daw_remake.grid_lock import select_grid

    expected = np.r_[0.142, 0.142 + np.cumsum(np.linspace(0.39, 0.46, 32))]
    source = pulse_hits(tmp_path / "tempo drift.wav",
                        [(seconds, 70, 0.8 if i % 4 == 0 else 0.32, 0.09)
                         for i, seconds in enumerate(expected[:-1])],
                        length=expected[-1] + 0.06)
    result = analyze(source)
    grid = select_grid(duration=sf.info(source).duration, beats=result["beats"],
                       downbeats=result["downbeats"], scope="full_track")
    assert grid.start_sec == pytest.approx(0.142, abs=0.006)
    assert grid.is_variable_tempo
    assert grid.beat_times[12] == pytest.approx(expected[12] - 0.142, abs=0.03)
    assert grid.beat_times[28] == pytest.approx(expected[28] - 0.142, abs=0.03)


def test_guide_headroom_preserves_stereo_balance_and_both_guides_can_be_summed(tmp_path):
    from studio_worker.daw_remake import grid_lock

    pairs = []
    for version in ("raw", "locked"):
        paths = []
        for stem, level in (("vocal", 0.9), ("instrumental", 1.2)):
            path = tmp_path / f"{version}-{stem}.wav"
            audio = np.tile([level, -0.5 * level], (75_000, 1))
            if version == "raw":
                audio *= 0.5
            sf.write(path, audio, GUIDE_RATE, subtype="FLOAT")
            paths.append(path)
        pairs.append(paths)
    grid_lock.protect_guide_levels(pairs, lambda: None)
    pairs_audio = [[sf.read(path)[0] for path in pair] for pair in pairs]
    raw, locked = pairs_audio
    np.testing.assert_allclose(locked[0] / locked[1], 0.75, atol=1e-6)
    np.testing.assert_allclose(raw[1], locked[1] * 0.5, atol=1e-6)
    np.testing.assert_allclose(locked[0][:, 1], locked[0][:, 0] * -0.5, atol=1e-6)
    assert np.abs(locked[0] + locked[1]).max() == pytest.approx(10 ** (-1 / 20), abs=1e-6)


def test_late_drum_detection_keeps_short_attack_in_both_channels(tmp_path):
    from studio_worker.daw_remake.oneshots import _cut

    # A short stereo attack precedes the body that triggers the RMS detector.
    source = tmp_path / "hat.wav"
    hit = np.zeros((RATE, 2), dtype="float32")
    attack = round(0.2 * RATE)
    t = np.arange(round(0.1 * RATE)) / RATE
    hit[attack:attack + len(t), 0] = 0.07 * np.sin(2 * np.pi * 3000 * t) * np.exp(-15 * t)
    hit[attack:attack + 4, 1] = [0.2, 0.5, 0.9, 0.5]
    sf.write(source, hit, RATE, subtype="FLOAT")
    with sf.SoundFile(source) as stream:
        cut = _cut(stream, 0.212, 0.6, 0.035, 0.19)
    assert np.max(cut[:, 1]) == pytest.approx(0.9)
    assert np.max(cut[:, 0]) == pytest.approx(np.max(hit[:, 0]), rel=0.01)


def test_repeated_arpeggio_produces_a_supported_chord_and_keeps_the_played_line():
    from studio_worker.daw_remake.midi_extract import TimedNote, harmonic_parts

    grid = make_grid([n * 0.5 for n in range(9)])
    pitches = [53, 56, 60, 56] * 2
    notes = [TimedNote(i * 0.25, i * 0.25 + 0.21, pitch, 88) for i, pitch in enumerate(pitches)]
    # A passing scale in the next bar has no single supported harmony.
    notes += [TimedNote(2 + i * 0.25, 2.21 + i * 0.25, pitch, 85)
              for i, pitch in enumerate((53, 55, 56, 58, 60, 61, 63, 65))]
    chord, melody, progression = harmonic_parts(notes, grid, "F minor")
    assert progression == [{"bar": 1, "beat": 1, "chord": "Fm", "duration_beats": 4.0}]
    assert [n.pitch for n in chord] == [53, 56, 60]
    assert [n.pitch for n in melody[:8]] == pitches


def test_brief_weak_octave_splits_do_not_become_melodic_leaps():
    from studio_worker.daw_remake.midi_extract import TimedNote, bass_part, harmonic_parts

    grid = make_grid([n * 0.5 for n in range(9)])
    for base, part in ((36, lambda notes: bass_part(notes, grid, "C major")[0]),
                       (60, lambda notes: harmonic_parts(notes, grid, "C major")[1])):
        notes = [TimedNote(0.0, 0.5, base, 100), TimedNote(0.5, 0.6, base + 12, 57),
                 TimedNote(0.6, 1.0, base, 95), TimedNote(1.2, 1.7, base + 12, 95)]
        exported = part(notes)
        assert [n.pitch for n in exported] == [base, base + 12]
        assert exported[0].end == pytest.approx(2)


def test_partial_last_beat_does_not_create_millisecond_midi_events():
    from studio_worker.daw_remake.midi_extract import TimedNote, bass_part, drum_parts, harmonic_parts

    grid = make_grid([n * 0.5 for n in range(5)], duration=2.008)
    held = [TimedNote(0, 2.008, pitch, 91) for pitch in (60, 64, 67)]
    chords, _, progression = harmonic_parts(held, grid, "C major")
    assert len(chords) == 3 and len(progression) == 1
    assert not bass_part([TimedNote(1.97, 2.06, 36, 90)], grid, "C major")[0]
    hits = {"kick": [(1.998, 36, 1.0)], "snare": [], "hihat": [], "perc": []}
    assert not drum_parts(hits, grid)["kick_midi"]


def test_syncopated_sub_bass_does_not_set_the_tempo_of_steady_high_percussion(tmp_path):
    from studio_worker.daw_remake.beat_analysis import analyze
    from studio_worker.daw_remake.grid_lock import select_grid

    # A dotted-quarter bass ostinato against a straight 150 BPM hat pattern.
    hits = [(t, 55, 0.7, 0.12) for t in np.arange(0.2, 34, 0.6)]
    hits += [(t, 4300, 0.09 if i % 4 else 0.15, 0.028)
             for i, t in enumerate(np.arange(0.2, 34, 0.4))]
    source = pulse_hits(tmp_path / "ostinato.wav", hits, length=34.3, rate=16_000)
    grid = select_grid(duration=34.3, scope="hook_loop", **analyze(source))
    assert grid.bpm == pytest.approx(150, abs=1.5)


def test_mono_incompatible_hit_cannot_cancel_on_sampler_fold_down(tmp_path):
    from studio_worker.daw_remake.oneshots import extract_oneshots

    source = pulse_hits(tmp_path / "kick.wav", [(0.25, 55, 0.7, 0.16)], length=0.6)
    data, rate = sf.read(source)
    data[:, 1] *= -1
    sf.write(source, data, rate, subtype="FLOAT")
    silent = pulse_hits(tmp_path / "silent.wav", [], length=0.6)
    shots = extract_oneshots({"kick": source, "snare": silent, "hihat": silent},
                             {"kick": [(0.25, 36, 0.3)], "snare": [], "hihat": []}, tmp_path / "oneshots")
    exported, _ = sf.read(shots[0].path)
    assert np.abs(exported.mean(axis=1)).max() == pytest.approx(10 ** (-1 / 20), abs=1e-6)


def test_guides_recover_source_phase_and_sum_across_block_boundaries(tmp_path):
    from studio_worker.daw_remake import grid_lock

    t = np.arange(2 * GUIDE_RATE + 733) / GUIDE_RATE
    # Exercise opposite stereo polarity and a delayed estimate across blocks.
    v = np.column_stack((0.2 * np.sin(2 * np.pi * 710 * t), 0.1 * np.sin(2 * np.pi * 710 * t + 0.7)))
    b = np.column_stack((0.4 * np.cos(2 * np.pi * 89 * t), -0.3 * np.cos(2 * np.pi * 89 * t)))
    paths = [tmp_path / f"{stem}.wav" for stem in ("mix", "vocal", "instrumental")]
    for path, audio in zip(paths, (v + b, -np.roll(v, 210, axis=0), b)):
        sf.write(path, audio, GUIDE_RATE, subtype="FLOAT")
    grid_lock.reconcile_guides(*paths, lambda: None)
    clean_v, clean_b = [sf.read(path)[0] for path in paths[1:]]
    np.testing.assert_allclose(clean_v + clean_b, v + b, atol=1e-7)
    assert np.corrcoef(clean_v.ravel(), v.ravel())[0, 1] > 0.999
    assert np.corrcoef(clean_b.ravel(), b.ravel())[0, 1] > 0.999

    # A coherent pair must remain sample-identical even if both parts overlap in frequency.
    for path, audio in zip(paths[1:], (v + b * 0.5, b * 0.5)):
        sf.write(path, audio, GUIDE_RATE, subtype="FLOAT")
    before = [path.read_bytes() for path in paths[1:]]
    grid_lock.reconcile_guides(*paths, lambda: None)
    assert [path.read_bytes() for path in paths[1:]] == before


def test_recording_defers_admission_before_reserving_the_model_lock(ssd, tmp_path, monkeypatch):
    from studio_worker.daw_remake import pipeline
    from studio_worker.daw_remake.runtime import RemakeError

    source = pulse_hits(tmp_path / "source.wav", [], length=1)
    monkeypatch.setattr(pipeline, "daw_input_active", lambda _: True)
    events = []

    def cancel():
        if events:
            raise RemakeError("cancelled", "cancelled at admission")

    with pytest.raises(RemakeError, match="cancelled at admission"):
        pipeline.run_remake(source, ssd=ssd, emit=events.append, check_cancelled=cancel)
    assert events[-1]["stage"] == "daw_remake.waiting_for_recording"
    assert not (ssd.root / "tmp/studiohub-model.lock").exists()


def test_kick_body_flutter_does_not_create_new_midi_attacks(tmp_path):
    from studio_worker.daw_remake.midi_extract import drum_hits

    t = np.arange(2 * RATE) / RATE
    drum = np.zeros_like(t)
    for onset in (0.25, 1.05):
        dt = t[t >= onset] - onset
        body = np.cos(2 * np.pi * 56 * dt) * (1 + 0.39 * np.sin(2 * np.pi * 34 * dt))
        drum[t >= onset] += 0.65 * np.exp(-2.2 * dt) * body
    kick = tmp_path / "kick.wav"
    sf.write(kick, drum, RATE, subtype="FLOAT")
    silent = pulse_hits(tmp_path / "silent.wav", [], length=2)
    events = drum_hits({"kick": kick, "snare": silent, "hihat": silent, "perc": silent})
    assert [t for t, _, _ in events["kick"]] == pytest.approx((0.25, 1.05), abs=0.005)


def test_bass_spill_requires_a_matching_mix_fundamental_and_a_gap_in_the_bass_lane(tmp_path):
    from studio_worker.daw_remake import transcription
    from studio_worker.daw_remake.midi_extract import TimedNote

    # Time in the note lists is relative to the selected kit, the mix has a pickup.
    source = pulse_hits(tmp_path / "mix.wav", [(0.8, 49, 0.6, 0.36), (1.3, 73.42, 0.5, 0.35),
                                              (2.0, 49, 0.5, 0.35)], length=3)
    detected = TimedNote(1.48, 1.88, 30, 95)
    leaked = TimedNote(0.3, 0.65, 31, 72)
    candidates = [leaked, TimedNote(0.8, 1.14, 31, 78), TimedNote(1.5, 1.84, 31, 79),
                  TimedNote(2.0, 2.4, 31, 74), TimedNote(0.3, 0.65, 60, 127)]
    assert transcription.recover_bass([detected], candidates, source, 0.5, lambda: None) == [leaked, detected]

    # A numerical remnant in the sub band cannot confirm a bass instrument
    # when the actual mix contains only a loud upper-register tone.
    t = np.arange(RATE) / RATE
    thin_mix = 0.2 * np.sin(2 * np.pi * 994 * t) + 1e-6 * np.sin(2 * np.pi * 49 * t)
    sf.write(source, thin_mix, RATE, subtype="FLOAT")
    assert not transcription.recover_bass([], [leaked], source, 0, lambda: None)


def test_measured_bass_and_sparse_upper_line_export_a_dyad_without_inventing_its_third():
    from studio_worker.daw_remake.midi_extract import TimedNote, harmonic_parts

    grid = make_grid([n * 0.5 for n in range(9)])
    lows = [TimedNote(0.0, 1.0, 32, 90), TimedNote(1.0, 2.0, 29, 90)]
    upper = [TimedNote(0.1, 0.48, 63, 85), TimedNote(0.6, 0.93, 63, 81),
             TimedNote(1.01, 1.44, 56, 83), TimedNote(1.52, 1.91, 56, 81)]
    chords, melody, progression = harmonic_parts(lows + upper, grid, "F minor", bass=lows)
    assert [c["chord"] for c in progression] == ["G#5", "Fm(no5)"]
    assert [n.pitch for n in chords] == [32, 63, 29, 56]
    assert [n.pitch for n in melody] == [63, 63, 56, 56]
    assert not harmonic_parts(lows, grid, "F minor", bass=lows)[2]


def test_bass_dominant_backing_retains_its_independent_midrange_notes(tmp_path):
    pytest.importorskip("onnxruntime")
    from studio_worker.daw_remake.pipeline import CATALOG
    from studio_worker.daw_remake.transcription import basic_pitch_notes

    model = json.loads(CATALOG.read_text())["basic_pitch"]
    weights = Path(os.environ.get("STUDIOHUB_SSD_ROOT", "/unavailable")) / model["file"]
    if not weights.is_file():
        pytest.skip("Basic Pitch ONNX asset unavailable")
    t = np.arange(3 * RATE) / RATE
    bass = 0.65 * np.sin(2 * np.pi * 51.913 * t)
    lead = np.zeros_like(t)
    for start, freq in ((0.35, 311.127), (1.55, 349.228)):
        mask = (t >= start) & (t < start + 0.62)
        dt = t[mask] - start
        env = np.minimum(dt / .025, 1) * np.minimum((.62 - dt) / .04, 1)
        lead[mask] += 0.008 * env * sum(np.sin(2 * np.pi * freq * k * dt) / k for k in range(1, 6))
    source = tmp_path / "quiet-lead.wav"
    sf.write(source, np.column_stack((bass + lead, bass - lead)), RATE, subtype="FLOAT")
    notes = basic_pitch_notes(source, weights, lambda: None)
    held = {n["pitch"] for n in notes if n["end"] - n["start"] >= 0.3}
    assert {63, 65} <= held


def test_harmonix_uses_context_across_tiles_and_keeps_both_spectrogram_backends(monkeypatch):
    from types import SimpleNamespace
    mx = pytest.importorskip("mlx.core")
    if not mx.metal.is_available():
        pytest.skip("Harmonix uses MLX Metal")
    spec = pytest.importorskip("allin1_mlx.spectrogram")
    models = pytest.importorskip("allin1_mlx.models.allinone_mlx")
    from studio_worker.daw_remake import stage

    rate, hop, tile = 44_100, 441, 32
    # A non-integral final frame catches zero padding and off-by-one stitching.
    rng = np.random.default_rng(42)
    signals = [rng.normal(0, .08, 79 * hop + 123).astype(np.float32) for _ in range(4)]
    backends = ("_mlx_log_spectrogram_batch", "_mlx_log_spectrogram_fast_batch")
    reference = {name: getattr(spec, name)(signals, rate) for name in backends}
    layer = models.AllInOneEmbeddingsMLX(SimpleNamespace(
        dim_input=81, dim_embed=24, model="allin1", act_conv="elu", drop_conv=0.2))
    layer.eval()
    inputs = mx.array(reference[backends[0]])[..., None]
    expected = np.asarray(layer(inputs))
    seen = []
    forward = models.AllInOneEmbeddingsMLX.__call__

    def observe(layer, inputs):
        seen.append(inputs.shape[1])
        return forward(layer, inputs)

    monkeypatch.setattr(models.AllInOneEmbeddingsMLX, "__call__", observe)
    with stage._bounded_harmonix(mx, lambda: None, tile_frames=tile):
        for name in backends:
            actual = getattr(spec, name)(signals, rate, return_mx=True)
            np.testing.assert_allclose(np.asarray(actual), reference[name], rtol=2e-5, atol=2e-5)
        np.testing.assert_allclose(np.asarray(layer(inputs)), expected, rtol=2e-5, atol=2e-5)
    assert seen == [tile + 2, tile + 4, 18]


def test_melody_omits_isolated_upper_partial_but_keeps_an_established_register_change():
    from studio_worker.daw_remake.midi_extract import TimedNote, harmonic_parts

    grid = make_grid([n * 0.5 for n in range(9)])
    notes = [TimedNote(a, b, p, v) for a, b, p, v in [
        (0.0, 0.35, 60, 85), (0.35, 0.70, 62, 85), (0.70, 0.81, 96, 48),
        (0.81, 1.11, 64, 86), (1.11, 1.40, 65, 87),
        (1.40, 2.0, 77, 102), (2.0, 2.40, 79, 99),
    ]]
    _, melody, _ = harmonic_parts(notes, grid, "C major")
    assert [n.pitch for n in melody] == [60, 62, 64, 65, 77, 79]


def test_full_grid_repairs_short_dotted_pulse_only_when_percussion_disagrees():
    from studio_worker.daw_remake.beat_analysis import reconcile_pulses

    regular = np.arange(37) * 0.7
    # Six quarter notes have been counted as eight dotted eighths.
    beats = [*regular[:12], *np.linspace(regular[12], regular[18], 9), *regular[19:]]
    strong_pulses = np.arange(73) * 0.35
    fixed, bars = reconcile_pulses(beats, beats[::4], strong_pulses)
    assert fixed == pytest.approx(regular)
    assert bars == pytest.approx(regular[::4])
    # Both trackers follow a played tempo change, so the model grid stands.
    double = sorted([*beats, *((a + b) / 2 for a, b in zip(beats, beats[1:]))])
    fixed, bars = reconcile_pulses(beats, beats[::4], double)
    assert fixed == pytest.approx(beats)
    assert bars == pytest.approx(beats[::4])


def test_locked_guides_sum_to_joint_warp_after_independent_phase_changes(ssd, tmp_path):
    from types import SimpleNamespace
    from studio_worker.daw_remake import pipeline
    from studio_worker.daw_remake.grid_lock import GridLock

    work = tmp_path / "work"
    output = tmp_path / "guides"
    work.mkdir()
    output.mkdir()
    time = np.arange(RATE) / RATE
    voice = 0.9 * np.sin(2 * np.pi * 997 * time)
    bass = 0.5 * np.sin(2 * np.pi * 113 * time)
    mix = tmp_path / "mix.wav"
    sf.write(mix, np.column_stack((voice + bass, voice + bass)), RATE, subtype="FLOAT")
    clips = {}
    for part, data in (("vocals", voice), ("bass", bass), ("drums", time * 0), ("other", time * 0)):
        clips[part] = tmp_path / f"{part}.wav"
        sf.write(clips[part], np.column_stack((data, data)), RATE, subtype="FLOAT")

    # The native phase vocoder is signal-dependent. Simulate a phase decision
    # that disagrees between the isolated vocal and the full reference mix.
    maps = []

    def warp(command, directory, *, name):
        maps.append(Path(command[-1]).read_bytes())
        src = Path(command[2])
        audio, rate = sf.read(src, dtype="float32")
        sf.write(command[4], -audio if src.name.startswith("vocal") else audio, rate, subtype="FLOAT")

    runner = SimpleNamespace(ssd=ssd, check=lambda: None, call=warp)
    grid = GridLock(0., 1., (0., .45, 1.), 120., ())
    raw, locked = pipeline._guides(runner, grid, clips, mix, work, output)
    raw_sum, locked_sum = (sum(sf.read(path, dtype="float32")[0] for path in pair.values())
                           for pair in (raw, locked))
    # Separate FP32 rate conversions plus shared output gain can differ by a few ULPs.
    np.testing.assert_allclose(locked_sum, raw_sum, atol=1e-6)
    assert np.abs(raw_sum).max() <= 10 ** (-1 / 20) + 1e-6
    assert len(maps) == 3 and len(set(maps)) == 1
