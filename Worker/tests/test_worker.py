import io
import json
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf


@pytest.fixture
def separation(tmp_path, monkeypatch):
    from studio_worker import worker
    from studio_worker.storage import SSD

    ssd = SSD(tmp_path)
    (tmp_path / "tmp").mkdir()
    source = tmp_path / "beat.wav"
    t = np.arange(4096, dtype=np.float32) / 44100
    mix = np.column_stack((0.75 * np.cos(2 * np.pi * 123 * t),
                           0.5 * np.sin(2 * np.pi * 321 * t)))
    sf.write(source, mix, 44100, subtype="FLOAT")
    observed = []

    def fake_run(catalog, model, source, directory, stems, quality, *, on_download=None, on_chunk=None):
        data, sr = sf.read(source, dtype="float32", always_2d=True)
        observed.append((model, source.name, stems, quality, data))
        scales = {"vocals": 0.25 if model == "viperx-1297" else 0.5, "drums": 0.25,
                  "bass": 0.25, "guitar": 0.125, "piano": 0.125, "other": 0.125,
                  "instrument": 0.25, "instrumental": 0.75, "noreverb": 0.8}
        if model == "karaoke-anvuew":
            scales.update(vocals=0.6, instrumental=0.4)
        result = {}
        for stem in stems or ("kick", "snare", "toms", "hh", "ride", "crash"):
            result[stem] = directory / f"{stem}.wav"
            sf.write(result[stem], data * scales.get(stem, 0.1), sr, subtype="FLOAT")
        if on_chunk:
            on_chunk(1, 2, 0.5)
        return result

    monkeypatch.setattr(worker, "run_model", fake_run)
    return worker, ssd, source, mix, observed


def test_subtraction_and_waveform_ensemble_use_the_previous_residual(separation):
    worker, ssd, source, mix, runs = separation
    request = {"id": "mix-1", "input": str(source), "output_dir": "project/stems",
               "vocal_models": ["bs-roformer-sw-fp16", "viperx-1297"]}
    events = []
    result = worker.run_job(request, ssd, events.append)

    assert [(model, source, stems) for model, source, stems, _, _ in runs] == [
        ("bs-roformer-sw-fp16", "mix.wav", ("vocals",)),
        ("viperx-1297", "mix.wav", ("vocals",)),
        ("bs-roformer-sw-fp16", "vocal_free.wav", ("drums",)),
        ("bs-roformer-sw-fp16", "drum_free.wav", ("bass", "guitar", "piano")),
    ]
    np.testing.assert_allclose(runs[2][4], mix * 0.625, atol=1e-7)
    np.testing.assert_allclose(runs[3][4], mix * 0.46875, atol=1e-7)
    stems = result["stems"]
    np.testing.assert_allclose(sf.read(stems["vocals"])[0], mix * 0.375, atol=1e-7)
    recombined = sum(sf.read(stems[s])[0] for s in ("vocals", "drums", "bass", "guitar", "piano", "other"))
    np.testing.assert_allclose(recombined, mix, atol=1e-7)
    assert sf.info(stems["other"]).subtype == "FLOAT"
    assert all(Path(path).parent == ssd.root / "project/stems" for path in stems.values())
    milestones = [event["progress"] for event in events if event["event"] == "progress"]
    assert milestones == sorted(milestones)


@pytest.mark.parametrize(("mode", "tta", "precision", "overlap"), [
    ("balanced", False, "float16", 4),
    ("ultra", False, "float32", 8),
    ("ultra", True, "float32", 8),
])
def test_quality_applies_to_every_model(separation, mode, tta, precision, overlap):
    worker, ssd, source, _, runs = separation
    result = worker.run_job({"input": str(source), "quality": mode, "tta": tta}, ssd, lambda event: None)
    assert all((quality.precision, quality.overlap, quality.tta) == (precision, overlap, tta)
               for _, _, _, quality, _ in runs)
    assert Path(result["output_dir"]).is_relative_to(ssd.root)


def test_rejects_tta_in_balanced_and_output_paths_off_ssd(separation):
    worker, ssd, source, _, runs = separation
    with pytest.raises(ValueError, match="Ultra"):
        worker.run_job({"input": str(source), "tta": True}, ssd, lambda event: None)
    with pytest.raises(ValueError, match="inside STUDIOHUB_SSD_ROOT"):
        worker.run_job({"input": str(source), "output_dir": "../escape"}, ssd, lambda event: None)
    assert not runs


def test_failed_model_leaves_no_partially_published_job(separation, monkeypatch):
    worker, ssd, source, _, _ = separation

    def fail(*args, **kwargs):
        raise RuntimeError("model failed")

    monkeypatch.setattr(worker, "run_model", fail)
    with pytest.raises(RuntimeError, match="model failed"):
        worker.run_job({"input": str(source), "output_dir": "export"}, ssd, lambda event: None)
    assert not (ssd.root / "export").exists()
    assert not list((ssd.root / "tmp").iterdir())


def test_ndjson_survives_bad_requests_and_reports_completion(separation):
    worker, ssd, source, mix, observed = separation
    cases = [
        ("fast-preview", {}, ["bs-roformer-sw-fp16"], {"vocals", "bass", "drums", "guitar", "piano", "other"}),
        ("clean-instrumental", {}, ["becruily-deux"], {"instrumental"}),
        ("studio-instrumental", {}, ["hyperace-v2-inst", "becruily-deux", "scnet-xl-ihf"], {"instrumental"}),
        ("clean-acapella", {"include_instrumental": True}, ["hyperace-v2-voc", "viperx-1297"],
         {"vocals", "instrumental"}),
        ("full-beat-6-stem", {}, ["bs-roformer-sw-fp16"], {"vocals", "bass", "drums", "guitar", "piano", "other"}),
        ("pro-beat-drum-kit-10-stem", {},
         ["hyperace-v2-voc", "viperx-1297", "bs-roformer-sw-fp16", "scnet-xl-ihf", "drumsep"],
         {"vocals", "bass", "guitar", "piano", "other"}),
        ("drum-to-midi-only", {"bpm": 120}, ["bs-roformer-sw-fp16", "drumsep"], set()),
        ("drum-to-midi-only", {"bpm": 120, "source_is_drums": True}, ["drumsep"], set()),
    ]
    requests = io.StringIO("{broken json\n" + "".join(
        json.dumps({"input": str(source), "id": str(index), "preset": preset, **options}) + "\n"
        for index, (preset, options, _, _) in enumerate(cases)
    ))
    protocol = io.StringIO()
    worker.serve(requests, protocol, ssd)
    events = [json.loads(line) for line in protocol.getvalue().splitlines()]
    assert events[0]["event"] == "error"
    for index, (preset, _, models, stems) in enumerate(cases):
        track_events = [event for event in events if event["id"] == str(index)]
        result = track_events[-1]
        assert result["event"] == "result", result
        assert set(result["stems"]) == stems
        assert [observed.pop(0)[0] for _ in models] == models
        progress = [event for event in track_events if event.get("completed_chunks") == 1]
        assert len(progress) == len(models)
        assert [event["progress"] for event in progress] == sorted(event["progress"] for event in progress)
        folder = Path(result["output_dir"])
        if preset == "clean-instrumental":
            assert folder.name == "beat [Clean Instrumental]"
            np.testing.assert_allclose(sf.read(folder / "instrumental.wav")[0], mix * 0.5, atol=1e-7)
        if preset == "studio-instrumental":
            np.testing.assert_allclose(sf.read(folder / "instrumental.wav")[0], mix * 0.5, atol=1e-7)
        if preset == "drum-to-midi-only":
            assert {path.name for path in folder.iterdir()} == {"drums.mid"}
            assert Path(result["drums_midi"]).is_file()
        if preset == "pro-beat-drum-kit-10-stem":
            assert len(list(folder.rglob("*.wav"))) == 10
            assert Path(result["drum_stems"]["cymbals"]).is_file()
        assert not (folder / "vocal_free.wav").exists()
        assert not (folder / "drum_free.wav").exists()
    assert Path(events[-1]["output_dir"]).name == "beat [Drum-to-MIDI Only] (2)"
    assert not observed


def test_ssd_lock_prevents_overlapping_model_jobs(separation):
    worker, ssd, source, _, runs = separation
    with ssd.inference_lock(), pytest.raises(RuntimeError, match="already running"):
        worker.run_job({"input": str(source)}, ssd, lambda event: None)
    assert not runs


@pytest.mark.parametrize(("preset", "models", "stem", "scale"), [
    ("clean-instrumental", ["hyperace-v2-inst", "becruily-deux"], "instrumental", 0.25),
    ("studio-instrumental", ["hyperace-v2-inst", "becruily-deux"], "instrumental", 0.25),
    ("clean-acapella", ["hyperace-v2-voc", "viperx-1297"], "vocals", 0.5),
    ("pro-beat-drum-kit-10-stem", ["hyperace-v2-voc", "viperx-1297", "bs-roformer-sw-fp16",
                                  "scnet-xl-ihf", "drumsep"], "vocals", 0.5),
])
def test_phase_fix_uses_the_matching_model_pair_and_publishes_the_resynthesis(
    separation, monkeypatch, preset, models, stem, scale,
):
    worker, ssd, source, mix, runs = separation
    events = []
    predict = worker.run_model

    def invert_reference(catalog, model, *args, **kwargs):
        tracks = predict(catalog, model, *args, **kwargs)
        if model in {"becruily-deux", "viperx-1297"}:
            for track in tracks.values():
                samples, rate = sf.read(track, dtype="float32")
                sf.write(track, -samples, rate, subtype="FLOAT")
        return tracks

    monkeypatch.setattr(worker, "run_model", invert_reference)

    result = worker.run_job({"input": str(source), "preset": preset, "phase_fix": True}, ssd, events.append)

    assert [run[0] for run in runs] == models
    # Bins below the reference floor retain the original phase.
    np.testing.assert_allclose(sf.read(result["stems"][stem])[0], -mix * scale, atol=2e-5)
    progress = [event for event in events if event["event"] == "progress"]
    effects = [event for event in progress if event.get("effect") == "phase_fix"]
    assert len(effects) == 1
    assert effects[0]["stage"] == stem
    assert [event["progress"] for event in progress] == sorted(event["progress"] for event in progress)


@pytest.mark.parametrize(("preset", "flag", "message"), [
    ("fast-preview", True, "phase_fix is unavailable"),
    ("drum-to-midi-only", True, "phase_fix is unavailable"),
    ("studio-instrumental", "true", "phase_fix must be a boolean"),
])
def test_invalid_phase_fix_requests_fail_before_running_a_model(separation, preset, flag, message):
    worker, ssd, source, _, runs = separation
    with pytest.raises(ValueError, match=message):
        worker.run_job({"input": str(source), "preset": preset, "phase_fix": flag}, ssd, lambda event: None)
    assert not runs


@pytest.mark.parametrize("stages", [
    ("dereverb",), ("denoise",), ("karaoke",), ("dereverb", "denoise", "karaoke"),
])
def test_vocal_post_fx_are_optional_and_run_in_order_on_the_separated_vocals(separation, stages):
    worker, ssd, source, mix, runs = separation
    events = []
    result = worker.run_job({"input": str(source), "preset": "clean-acapella", "include_instrumental": True,
                             "phase_fix": True, **dict.fromkeys(reversed(stages), True)}, ssd, events.append)

    assert [run[0] for run in runs[:2]] == ["hyperace-v2-voc", "viperx-1297"]
    stage_models = {
        "dereverb": ("dereverb-anvuew", ("noreverb",)),
        "denoise": ("denoise-gabox", ("instrumental",)),
        "karaoke": ("karaoke-anvuew", ("vocals", "instrumental")),
    }
    assert [(model, stems) for model, _, stems, _, _ in runs[2:]] == [stage_models[stage] for stage in stages]
    expected = 0.5 * mix
    for stage, (_, _, _, _, samples) in zip(stages, runs[2:], strict=True):
        np.testing.assert_allclose(samples, expected, atol=2e-6)
        expected *= {"dereverb": 0.8, "denoise": 0.75, "karaoke": 1.0}[stage]

    stems = result["stems"]
    np.testing.assert_allclose(sf.read(stems["instrumental"])[0], 0.5 * mix, atol=2e-6)
    if "karaoke" in stages:
        assert set(stems) == {"instrumental", "vocals_lead", "vocals_backing"}
        np.testing.assert_allclose(sf.read(stems["vocals_lead"])[0], 0.6 * expected, atol=2e-6)
        np.testing.assert_allclose(sf.read(stems["vocals_backing"])[0], 0.4 * expected, atol=2e-6)
    else:
        assert set(stems) == {"instrumental", "vocals"}
        np.testing.assert_allclose(sf.read(stems["vocals"])[0], expected, atol=2e-6)
    assert {Path(path).name for path in stems.values()} == {p.name for p in Path(result["output_dir"]).glob("*.wav")}
    progress = [event for event in events if event["event"] == "progress"]
    effect_progress = [event for event in progress if event.get("effect") in stages]
    assert tuple(dict.fromkeys(event["effect"] for event in effect_progress)) == stages
    assert all(event["stage"] == "vocals" for event in effect_progress)
    assert [event["progress"] for event in progress] == sorted(event["progress"] for event in progress)


@pytest.mark.parametrize(("preset", "options", "message"), [
    ("studio-instrumental", {"dereverb": True}, "Post-FX"),
    ("drum-to-midi-only", {"denoise": True}, "Post-FX"),
    ("clean-acapella", {"karaoke": 1}, "karaoke must be a boolean"),
])
def test_rejects_post_fx_requests_without_a_compatible_stem_or_with_invalid_flags(separation, preset, options, message):
    worker, ssd, source, _, runs = separation
    with pytest.raises(ValueError, match=message):
        worker.run_job({"input": str(source), "preset": preset, **options}, ssd, lambda event: None)
    assert not runs


def test_gabox_can_clean_the_only_stem_in_an_instrumental_preset(separation):
    worker, ssd, source, mix, runs = separation
    events = []
    result = worker.run_job({"input": str(source), "preset": "studio-instrumental", "phase_fix": True,
                             "denoise": True}, ssd, events.append)

    model, _, stems, _, samples = runs[-1]
    assert model == "denoise-gabox"
    assert stems == ("instrumental",)
    np.testing.assert_allclose(samples, 0.25 * mix, atol=2e-6)
    assert set(result["stems"]) == {"instrumental"}
    np.testing.assert_allclose(sf.read(result["stems"]["instrumental"])[0], 0.75 * samples, atol=2e-6)
    assert {event["stage"] for event in events if event.get("effect") == "denoise"} == {"instrumental"}


def test_failed_post_fx_does_not_publish_separation_or_partial_effect_output(separation, monkeypatch):
    worker, ssd, source, _, _ = separation
    predict = worker.run_model

    def fail_karaoke(catalog, model, *args, **kwargs):
        if model == "karaoke-anvuew":
            raise RuntimeError("Karaoke failed")
        return predict(catalog, model, *args, **kwargs)

    monkeypatch.setattr(worker, "run_model", fail_karaoke)
    with pytest.raises(RuntimeError, match="Karaoke failed"):
        worker.run_job({"input": str(source), "preset": "full-beat-6-stem", "output_dir": "export",
                        "dereverb": True, "karaoke": True}, ssd, lambda event: None)
    assert not (ssd.root / "export").exists()
    assert not list((ssd.root / "tmp").iterdir())
