import copy
import json
import os
from pathlib import Path

import numpy as np
import pytest
from scipy import signal


WORKER = Path(__file__).resolve().parents[1]
RATE = 48_000


def test_matcher_reaches_input_validation_at_six_gb(monkeypatch):
    from studio_worker.mix_matcher.budget import MatcherError
    from studio_worker.mix_matcher.matcher import fit_vocal
    from studio_worker.release3 import runtime

    monkeypatch.setattr(runtime, "pressure", lambda: 2)
    monkeypatch.setattr(runtime, "physical_bytes", lambda: 6_000_000_000)
    with pytest.raises(MatcherError, match="Expected sample rate") as error:
        fit_vocal(np.zeros(1), np.zeros(1), sample_rate=5)
    assert error.value.code == "invalid_request"
    monkeypatch.setattr(runtime, "pressure", lambda: 4)
    with pytest.raises(MatcherError, match="critical memory pressure"):
        fit_vocal(np.zeros(1), np.zeros(1), sample_rate=5)


def test_afx_replaces_legacy_mps_watermarks_before_initializing_the_allocator(monkeypatch):
    torch = pytest.importorskip("torch")
    from studio_worker.mix_matcher import afx

    monkeypatch.setenv("PYTORCH_MPS_HIGH_WATERMARK_RATIO", "0.3")
    monkeypatch.setenv("PYTORCH_MPS_LOW_WATERMARK_RATIO", "1.4")
    monkeypatch.setattr(afx, "_verify_checkpoint", lambda _: None)
    monkeypatch.setattr(torch.mps, "is_available", lambda: True)

    def initialize(fraction):
        assert fraction == float(os.environ["PYTORCH_MPS_HIGH_WATERMARK_RATIO"]) == 1
        assert float(os.environ["PYTORCH_MPS_LOW_WATERMARK_RATIO"]) <= fraction
        raise RuntimeError("test stops before loading weights")

    monkeypatch.setattr(torch.mps, "set_per_process_memory_fraction", initialize)
    with pytest.raises(RuntimeError, match="test stops before loading weights"):
        afx.AfxRep("checkpoint.pth")


@pytest.fixture
def spec_preset():
    spec = (WORKER.parent / "SPEC_V3.md").read_text(encoding="utf-8")
    return json.loads(spec.split("```json\n", 1)[1].split("```", 1)[0])


def test_spec_preset_round_trips_into_both_app_group_folders(spec_preset):
    from studio_worker.mix_matcher.schema import app_group_path, dumps_preset, loads_preset

    for scope, folder in (("vocal", "vocal_presets"), ("mix", "presets")):
        spec_preset["scope"] = scope
        assert loads_preset(dumps_preset(spec_preset)) == spec_preset
        assert app_group_path(spec_preset) == Path(folder, "neutral-vocal.json")


def test_every_nested_key_is_required_even_for_disabled_effects(spec_preset):
    from studio_worker.mix_matcher.schema import PresetValidationError, validate_preset

    def objects(value, path=()):
        if isinstance(value, dict):
            yield path, value
            for key, item in value.items():
                yield from objects(item, (*path, key))
        elif isinstance(value, list):
            for index, item in enumerate(value):
                yield from objects(item, (*path, index))

    for path, obj in objects(spec_preset):
        for key in (*obj, "unexpected"):
            broken = copy.deepcopy(spec_preset)
            parent = broken
            for component in path:
                parent = parent[component]
            if key in parent:
                del parent[key]
            else:
                parent[key] = True
            with pytest.raises(PresetValidationError):
                validate_preset(broken)


@pytest.mark.parametrize(
    ("path", "value"),
    [
        (("schema_version",), True), (("schema_version",), 2), (("id",), "state"),
        (("id",), "../preset"), (("name",), "  "), (("scope",), "master"),
        (("input_gain_db",), 24.01), (("output_gain_db",), -24.01),
        (("eq", "enabled"), 1), (("eq", "bands"), []),
        (("eq", "bands", 0, "type"), "peaking"),
        (("eq", "bands", 1, "frequency_hz"), 19.99),
        (("eq", "bands", 3, "gain_db"), float("nan")), (("eq", "bands", 2, "q"), 18.01),
        (("dynamic_eq", "frequency_hz"), 3600), (("dynamic_eq", "q"), 0),
        (("dynamic_eq", "max_reduction_db"), -1), (("deesser", "stages"), []),
        (("deesser", "stages", 0, "band_low_hz"), 3500),
        (("deesser", "stages", 1, "band_high_hz"), 10500),
        (("deesser", "stages", 0, "threshold_dbfs"), -80.1),
        (("deesser", "stages", 0, "attack_ms"), 0.09),
        (("deesser", "stages", 1, "release_ms"), 0.99),
        (("multiband_compressor", "crossover_hz"), [3500, 220]),
        (("multiband_compressor", "bands"), []),
        (("multiband_compressor", "bands", 2, "makeup_db"), 25),
        (("multiband_compressor", "bands", 1, "ratio"), 0.75),
        (("multiband_compressor", "bands", 0, "knee_db"), 24.1),
        (("saturation", "drive_db"), -0.1), (("saturation", "wet"), 1.01),
        (("saturation", "mode"), "tape"), (("saturation", "model_id"), "missing"),
        (("opto_compressor", "slow_release_ms"), 119),
        (("transient_shaper", "attack_db"), 12.01),
        (("transient_shaper", "sustain_db"), None), (("ms_imager", "width"), 2.01),
        (("ms_imager", "side_hpf_hz"), 219), (("reverb", "pre_delay_ms"), 251),
        (("reverb", "decay_s"), 0.09), (("reverb", "damping_hz"), 20001),
        (("delay", "time_ms"), 0), (("delay", "feedback"), 0.951),
        (("delay", "low_cut_hz"), 6500), (("delay", "high_cut_hz"), 20001),
        (("target_lufs",), -70.1),
    ],
)
def test_schema_rejects_invalid_values(spec_preset, path, value):
    from studio_worker.mix_matcher.schema import PresetValidationError, validate_preset

    parent = spec_preset
    for component in path[:-1]:
        parent = parent[component]
    parent[path[-1]] = value
    with pytest.raises(PresetValidationError):
        validate_preset(spec_preset)


def test_schema_rejects_duplicate_keys_non_utf8_nyquist_and_wrong_filename(spec_preset):
    from studio_worker.mix_matcher.schema import PresetValidationError, loads_preset, validate_preset

    encoded = json.dumps(spec_preset)
    with pytest.raises(PresetValidationError):
        loads_preset(encoded.replace('"wet": 1', '"wet": 1, "wet": 1', 1))
    with pytest.raises(PresetValidationError):
        loads_preset(b"\xff")
    with pytest.raises(PresetValidationError):
        validate_preset(spec_preset, sample_rate=22_000)
    with pytest.raises(PresetValidationError):
        validate_preset(spec_preset, filename="different.json")


def test_model_mode_requires_a_matching_registered_identifier(spec_preset):
    from studio_worker.mix_matcher import PresetValidationError, validate_preset

    spec_preset["saturation"].update(mode="nam_a2", model_id="local-preamp")
    with pytest.raises(PresetValidationError):
        validate_preset(spec_preset, models={"local-preamp": "rtneural_s4d"})
    validate_preset(spec_preset, models={"local-preamp": "nam_a2"})


def test_subbass_protection_limits_the_combined_curve_and_shelf_q(spec_preset):
    from studio_worker.mix_matcher.dsp import eq_response_db, protect_subbass

    bands = spec_preset["eq"]["bands"]
    for i, band in enumerate(bands):
        band.update(frequency_hz=45 + 8 * i, gain_db=24.0, q=18.0)
    protected = protect_subbass(bands, RATE)
    frequencies = np.geomspace(20, 100, 513)
    response = eq_response_db(protected, frequencies, RATE)
    assert protected[0]["q"] <= 2 ** -0.5
    assert all(band["frequency_hz"] >= 120 for band in protected[1:])
    assert np.max(np.abs(response)) <= 3.001
    assert np.max(np.abs(np.diff(response) / np.diff(np.log2(frequencies)))) < 4.1


def _mix(seconds=15):
    rng = np.random.default_rng(85)
    frames = seconds * RATE
    time = np.arange(frames, dtype=np.float32) / RATE
    mid = signal.lfilter([0.22], [1.0, -0.78], rng.standard_normal(frames, dtype=np.float32))
    mid *= 0.21 + 0.08 * np.sin(2 * np.pi * 2.3 * time) ** 2
    mid += 0.14 * np.sin(2 * np.pi * 53 * time)
    side = 0.03 * rng.standard_normal(frames, dtype=np.float32)
    return np.column_stack((mid + side, mid - side)).astype(np.float32)


def test_mastering_converges_towards_reference_eq():
    from studio_worker.mix_matcher import fit_mastering
    from studio_worker.mix_matcher.dsp import eq_response_db
    from studio_worker.mix_matcher.schema import validate_preset

    source = _mix()
    shelf = signal.butter(2, 2400, "highpass", fs=RATE, output="sos")
    reference = (source + 0.9 * signal.sosfilt(shelf, source, axis=0)).astype(np.float32)
    fitted = fit_mastering(source, reference, RATE, steps=100)

    validate_preset(fitted.preset, sample_rate=RATE)
    assert fitted.preset["scope"] == "mix"
    assert fitted.after_loss < 0.55 * fitted.before_loss
    response = eq_response_db(fitted.preset["eq"]["bands"], [250, 7000], RATE)
    assert response[1] - response[0] > 3.0
    assert abs(fitted.rendered_lufs - fitted.preset["target_lufs"]) < 1.0
    assert len(fitted.mastering_controls) == 46
    assert "limiter" not in fitted.preset


def test_linkwitz_riley_bands_recombine_without_crossover_notches():
    from studio_worker.mix_matcher.dsp import split_lr4

    impulse = np.zeros((RATE, 1), dtype=np.float32)
    impulse[0, 0] = 1
    low, mid, high = split_lr4(impulse, RATE, 220, 3500)
    summed = np.abs(np.fft.rfft((low + mid + high)[:, 0]))
    np.testing.assert_allclose(summed, 1.0, atol=1e-4)
    for band, center in ((low, 45), (mid, 1200), (high, 9000)):
        assert abs(np.fft.rfft(band[:, 0])[center]) > 0.85


def test_true_peak_limiter_catches_inter_sample_peak():
    from studio_worker.mix_matcher.dsp import limit_true_peak, true_peak_dbtp

    time = np.arange(RATE, dtype=np.float64) / RATE
    wave = np.sin(2 * np.pi * (RATE / 4) * time + np.pi / 4).astype(np.float32)
    source = np.column_stack((wave, 0.2 * wave))
    assert 20 * np.log10(np.max(source)) < -2.9
    assert true_peak_dbtp(source) > -0.3
    output = limit_true_peak(source, RATE, ceiling_dbtp=-1.0, lookahead_ms=3, release_ms=100)
    assert true_peak_dbtp(output) <= -0.999
    assert true_peak_dbtp(output) > -1.1
    np.testing.assert_allclose(output[:, 1], 0.2 * output[:, 0], atol=1e-7)


def test_delay_preview_preserves_a_ping_pong_tail():
    from studio_worker.mix_matcher import render_preset
    from studio_worker.mix_matcher.schema import neutral_preset

    preset = neutral_preset("vocal")
    preset["delay"].update(enabled=True, time_ms=100, feedback=0.5, wet=1)
    source = np.zeros((1000, 2), dtype=np.float32)
    source[0, 0] = 0.5
    output = render_preset(source, preset, include_tail=True)

    assert not np.any(output[:4800])
    assert output[4800, 0] > 0.1
    assert output[4800, 1] == 0
    assert output[9600, 1] > 0.05


def test_watermark_zero_is_rejected_even_without_using_mps(monkeypatch):
    from studio_worker.mix_matcher import fit_vocal
    from studio_worker.mix_matcher.budget import MatcherError

    monkeypatch.setenv("PYTORCH_MPS_HIGH_WATERMARK_RATIO", "0.0")
    audio = np.ones(RATE, dtype=np.float32) * 0.02
    with pytest.raises(MatcherError, match="HIGH_WATERMARK_RATIO"):
        fit_vocal(audio, audio, steps=100)


def test_vocal_wav_job_exports_preset_and_float_preview(tmp_path):
    import soundfile as sf

    from studio_worker.mix_matcher import loads_preset, match_wavs

    rng = np.random.default_rng(14)
    rate = 44_100
    time = np.arange(2 * rate) / rate
    dry = (0.14 * np.sin(2 * np.pi * 200 * time) + 0.04 * rng.standard_normal(len(time)))
    dry *= 0.4 + 0.6 * np.sin(2 * np.pi * 3 * time)**2
    reference = dry + 0.45 * signal.sosfilt(signal.butter(2, 1600, "highpass", fs=rate, output="sos"), dry)
    source_path, reference_path = tmp_path / "dry.wav", tmp_path / "reference.wav"
    sf.write(source_path, dry, rate, subtype="FLOAT")
    sf.write(reference_path, reference, rate, subtype="FLOAT")
    result = match_wavs(source_path, reference_path, tmp_path / "result", scope="vocal",
                        ssd_root=tmp_path, steps=100, preview=True)

    assert loads_preset(result.preset_path.read_bytes(), filename=result.preset_path) == result.preset
    assert result.fit.after_loss < result.fit.before_loss
    info = sf.info(result.preview_path)
    assert (info.samplerate, info.channels, info.subtype) == (RATE, 1, "FLOAT")
    assert info.frames >= 2 * RATE
    assert not result.reference_verified


def test_release_renderer_requirement_leaves_no_unverified_artifact(tmp_path):
    from studio_worker.mix_matcher import match_wavs
    from studio_worker.mix_matcher.budget import MatcherError

    output = tmp_path / "result"
    with pytest.raises(MatcherError, match="studio-preset-render-cli") as error:
        match_wavs(tmp_path / "source.wav", tmp_path / "reference.wav", output,
                   scope="vocal", ssd_root=tmp_path, require_reference_renderer=True)
    assert error.value.code == "unsupported_backend"
    assert not output.exists()
