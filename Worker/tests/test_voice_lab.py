import fcntl
import hashlib
import json
import math
import os
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest
import soundfile as sf

from studio_worker.release3 import runtime as memory


SR = 48_000


def tone(hz, seconds=1.0, level=0.1):
    time = np.arange(round(seconds * SR), dtype=np.float32) / np.float32(SR)
    return (level * np.sin(2 * np.pi * hz * time)).astype(np.float32)


def test_f0_mask_applies_to_backend_frames_before_interpolation():
    from studio_worker.voice_lab.pitch import mask_f0, sample_f0

    raw = np.array([100, 200, 400, 800, np.nan], dtype=np.float32)
    masked = mask_f0(raw, [0.5, 0.499, 0.6, np.nan, 1.0])
    np.testing.assert_array_equal(masked, [100, 0, 400, 0, 0])
    assert masked.dtype == np.float32
    np.testing.assert_array_equal(raw[:-1], [100, 200, 400, 800])
    np.testing.assert_array_equal(sample_f0(masked[:3], [0, .01, .02], [.004, .006, .01, .016]),
                                  [100, 0, 0, 400])


def test_swiftf0_boosts_whisper_for_analysis_only():
    from studio_worker.voice_lab.pitch import whisper_gain

    whisper = tone(180, level=.002)
    assert 20 * math.log10(np.sqrt(np.mean((whisper * whisper_gain(whisper)) ** 2))) == pytest.approx(-27)
    assert whisper_gain(tone(180)) == 1
    assert whisper_gain(np.zeros(SR, dtype=np.float32)) == 1


def test_sweetspot_moves_chest_an_octave_and_preserves_high_falsetto():
    from studio_worker.voice_lab.pitch import SweetspotAnalyzer, VocalRange

    chest, falsetto = np.linspace(102, 153, 100), np.linspace(271, 340, 60)
    source = np.r_[chest, np.zeros(10), falsetto].astype(np.float32)
    result = SweetspotAnalyzer().analyze(source, VocalRange(205, 390))
    assert result.source.low_hz == pytest.approx(110.2, abs=.2)
    np.testing.assert_allclose(result.semitones[:100], 12)
    np.testing.assert_allclose(result.semitones[100:], 0)


def test_sweetspot_keeps_vibrato_continuous_at_register_boundary():
    from studio_worker.voice_lab.pitch import SweetspotAnalyzer, VocalRange

    time = np.arange(300) / 100
    f0 = (152 * np.exp2(.48 * np.sin(2 * np.pi * 4 * time) / 12)).astype("float32")
    shift = SweetspotAnalyzer().analyze(f0, VocalRange(200, 245)).semitones
    conditioned = 12 * np.log2(f0) + shift
    assert abs(np.diff(conditioned)).max() < .15


@pytest.mark.parametrize(("preset", "count", "names"), [
    ("tight_doubles", 2, ["unison_L", "unison_R"]),
    ("tight_doubles", 4, ["unison_L", "unison_R", "octave_low", "octave_high"]),
    ("wide_harmonies", 6, ["unison_L", "unison_R", "third_L", "third_R", "seventh", "air_falsetto"]),
    ("gospel_choir", 8, ["unison", "unison_L", "unison_R", "octave_low", "third_L", "third_R", "fifth", "upper_choir"]),
    ("folk_cossack_choir", 6, ["unison_L", "bass_drone", "fifth_L", "descant_R", "unison_R", "fifth_R"]),
    ("folk_cossack_choir", 8, ["unison_L", "bass_drone", "fifth_L", "descant_R", "unison_R", "fifth_R", "descant_L", "chest_unison"]),
])
def test_choir_presets_supply_requested_parts(preset, count, names):
    from studio_worker.voice_lab.choir import choir_parts, layer_f0, parse_key

    parts = choir_parts(preset, count)
    assert [part.name for part in parts] == names
    f0 = np.full(500, 261.625565, dtype=np.float32)
    f0[:20] = 0
    semitones = {}
    for i, part in enumerate(parts):
        processed = layer_f0(f0, np.zeros_like(f0), part, parse_key("C major"), (), seed=i)
        np.testing.assert_array_equal(processed[:20], 0)
        semitones[part.name] = np.median(12 * np.log2(processed[20:] / f0[20:]))
        assert .3 <= abs(part.formant_st) <= .8
    if "bass_drone" in semitones:
        assert semitones["bass_drone"] == pytest.approx(-12, abs=.13)
        assert semitones["fifth_L"] == pytest.approx(7, abs=.13)
    if "seventh" in semitones:
        assert semitones["seventh"] == pytest.approx(11, abs=.13)
        assert semitones["third_R"] == pytest.approx(4, abs=.13)


@pytest.mark.parametrize("scale,tones", [
    ("dorian", (8, 10, 11, 13, 15, 17, 18)),
    ("phrygian", (8, 9, 11, 13, 15, 16, 18)),
    ("mixolydian", (8, 10, 12, 13, 15, 17, 18)),
])
def test_choir_accepts_modal_keys_from_the_picker(scale, tones):
    from studio_worker.voice_lab.choir import parse_key

    assert parse_key(f"G# {scale}") == tones


def test_chords_change_diatonic_harmony_before_synthesis():
    from studio_worker.voice_lab.choir import choir_parts, layer_f0, parse_chords, parse_key

    f0 = np.full(200, 261.625565, dtype=np.float32)
    chords = parse_chords([{"start_sec": 0, "chord": "C"}, {"start_sec": 1, "chord": "Cm"}])
    thirds = layer_f0(f0, np.zeros_like(f0), choir_parts("wide_harmonies")[3],
                      parse_key("C major"), chords, seed=7)
    interval = 12 * np.log2(thirds / f0)
    assert np.median(interval[:100]) == pytest.approx(4, abs=.14)
    assert np.median(interval[100:]) == pytest.approx(3, abs=.14)


def test_chunk_plan_pads_last_and_hann_reconstructs_with_unpaired_edges():
    from studio_worker.voice_lab.audio import ChunkPlan

    sr = 100
    plan = ChunkPlan(sr, 1810, seconds=10)
    assert [(chunk.start, chunk.valid) for chunk in plan.chunks] == [(0, 1000), (800, 1000), (1600, 210)]
    source = np.arange(1810, dtype=np.float32) / 1810
    chunks = [plan.get(source, chunk) for chunk in plan.chunks]
    assert chunks[-1].shape == (1000,)
    np.testing.assert_array_equal(chunks[-1][210:], 0)
    np.testing.assert_allclose(plan.join(iter(chunks)), source, rtol=2e-7)
    assert len(ChunkPlan(sr, 1000, seconds=10).chunks) == 1


def test_svc_chunk_splice_preserves_opposite_polarity_sustain_and_harmonics():
    from studio_worker.voice_lab.audio import ChunkPlan

    time = np.arange(11 * SR) / SR
    source = (.2 * np.sin(2 * np.pi * 220 * time) + .03 * np.sin(2 * np.pi * 4400 * time)).astype("float32")
    plan = ChunkPlan(SR, len(source), 10)
    rendered = plan.join((plan.get(source, block) * (-1)**i for i, block in enumerate(plan.chunks)),
                         independent_voices=True)
    np.testing.assert_allclose(rendered, source, atol=1e-6)
    assert np.abs(np.diff(rendered[8 * SR:10 * SR])).max() <= np.abs(np.diff(source)).max() + 1e-6


def test_soulx_uses_trained_discrete_f0_bins():
    from studio_worker.voice_lab.drivers import _soulx_pitch_bins

    base = 32.7031956625
    pitch = np.array([0, 20, base, base * 2**(9 / 1200), base * 2**(11 / 1200), 440, 4000])
    assert _soulx_pitch_bins(pitch, 361).tolist() == [0, 1, 1, 1, 2, 226, 360]


def test_soulx_whisper_pads_the_log_mel_grid(tmp_path, monkeypatch):
    from studio_worker.voice_lab.drivers import whisper

    torch = pytest.importorskip("torch")
    source = tmp_path / "source.wav"
    sf.write(source, tone(220), SR, subtype="FLOAT")
    class Encoder(torch.nn.Module):
        def forward(self, mel):
            assert mel.shape == (1, 80, 3000)
            assert torch.all(mel[:, :, 100:] == 0)
            return SimpleNamespace(last_hidden_state=mel[:, :, ::2].transpose(1, 2))
    def features(audio, **kwargs):
        assert len(audio) == 16000
        # A silent waveform gives nonzero log-mel padding with the default extractor.
        n = len(audio) // 160 if kwargs.get("padding") is False else 3000
        return SimpleNamespace(input_features=torch.full((1, 80, n), -1.5))
    transformers = SimpleNamespace(
        WhisperModel=SimpleNamespace(from_pretrained=lambda *a, **k: SimpleNamespace(encoder=Encoder())),
        WhisperFeatureExtractor=SimpleNamespace(from_pretrained=lambda *a, **k: features))
    monkeypatch.setitem(sys.modules, "transformers", transformers)
    files = {k: tmp_path / name for k, name in (("weights", "model.safetensors"), ("config", "config.json"),
                                                 ("features", "preprocessor_config.json"))}
    out = tmp_path / "content.npz"
    whisper({"model_id": "soulx-singer-svc", "files": files, "params": {}}, torch, "cpu")(
        {"input": source, "output": out})
    with np.load(out) as content:
        assert content["source"].shape == (1, 50, 80)


def test_preprocessing_normalizes_k_weighted_loudness_and_filters_rumble():
    from studio_worker.voice_lab.audio import integrated_lufs, normalize, pre_filter

    dry = pre_filter(tone(30, 2) + tone(440, 2))
    output = normalize(dry)
    assert integrated_lufs(output) == pytest.approx(-16, abs=.05)
    assert abs(np.vdot(dry, tone(30, 2))) < .04 * abs(np.vdot(dry, tone(440, 2)))


def test_export_ceiling_includes_upper_band_intersample_peaks():
    from scipy import signal
    from studio_worker.voice_lab.audio import export_headroom

    time = np.arange(SR // 10) / SR
    wave = 1.1 * np.sin(2 * np.pi * 20_000 * time + .4) * np.hanning(len(time))
    stereo = np.column_stack((wave, .6 * wave)).astype("float32")
    guarded = export_headroom(stereo)
    oversampled = signal.resample_poly(guarded, 4, 1, axis=0, window=signal.firwin(257, .25, window=("kaiser", 10)))
    assert 20 * np.log10(np.max(np.abs(oversampled))) <= -.999
    np.testing.assert_allclose(guarded[:, 1], .6 * guarded[:, 0], atol=2e-7)


def test_studio_post_dsp_controls_presence_and_both_sibilance_bands():
    from studio_worker.voice_lab.audio import studio_post_dsp

    low, harsh, esses, air = [tone(f, level=.30) for f in (440, 3500, 5500, 9500)]
    rendered = studio_post_dsp(low + harsh + esses + air)
    assert rendered.dtype == np.float32
    assert abs(np.vdot(rendered, low)) / np.vdot(low, low) == pytest.approx(1, abs=.08)
    for band in (harsh, esses, air):
        assert abs(np.vdot(rendered, band)) / np.vdot(band, band) < .8


def test_stereo_bus_keeps_common_low_end_and_correlation_above_half():
    from studio_worker.voice_lab.audio import phase_correlation, stereo_bus

    left = tone(100) + 2 * tone(3000)
    right = .25 * tone(100) - 2 * tone(3000) + tone(650)
    mixed = stereo_bus([(left, -1, 1), (right, 1, 1)])
    assert mixed.shape == (SR, 2)
    assert phase_correlation(mixed) > .5
    assert np.linalg.norm(np.mean(mixed, axis=1)) > 0.1
    low = tone(100)[SR // 2:]
    assert abs(np.vdot(mixed[SR // 2:, 0] - mixed[SR // 2:, 1], low)) < .4 * abs(
        np.vdot(mixed[SR // 2:, 0] + mixed[SR // 2:, 1], low))


def test_warp_map_uses_project_schema_and_fallback_preserves_grid_and_pitch():
    from studio_worker.voice_lab.warp import build_warp_map, stretch_fallback, validate_warp_map

    audio = tone(200, 3)
    kinds = np.repeat(["vowel", "consonant", "breath", "vowel"], (100, 50, 50, 100))
    warp = build_warp_map(audio.size, kinds, vowel_ms=25, consonant_ms=5, seed=9)
    points = validate_warp_map(warp, len(audio))
    assert points[0] == (0, 0)
    assert points[-1] == (len(audio), len(audio))
    assert warp[-1]["kind"] == warp[-2]["kind"]
    assert {anchor["kind"] for anchor in warp} == {"vowel", "consonant", "breath"}
    for prev, anchor in zip(warp, warp[1:]):
        assert set(anchor) == {"src_sec", "dst_sec", "kind"}
        bound = .025 if {prev["kind"], anchor["kind"]} == {"vowel"} else .005
        assert abs(anchor["src_sec"] - anchor["dst_sec"]) <= bound + 1 / SR
    rendered = stretch_fallback(audio, warp, formant_st=.5)
    assert rendered.shape == audio.shape
    assert np.argmax(np.abs(np.fft.rfft(rendered[SR:2 * SR]))) == pytest.approx(200, abs=2)


def test_warp_map_rejects_duplicate_sample_anchors():
    from studio_worker.voice_lab.warp import validate_warp_map

    with pytest.raises(ValueError):
        validate_warp_map([{"src_sec": 0, "dst_sec": 0, "kind": "vowel"},
                           {"src_sec": .000001, "dst_sec": .00001, "kind": "vowel"}], SR)


@pytest.mark.parametrize(("model_id", "rate", "out_rate", "tier", "stages"), [
    ("yingmusic-svc", 44_100, 44_100, "personal_research_only", ("content", "speaker", "acoustic", "vocoder")),
    ("soulx-singer-svc", 24_000, 48_000, "commercial_safe", ("content", "acoustic", "vocoder", "universr")),
    ("rvc-mlx-48k", 48_000, 48_000, "personal_research_only", ("content", "acoustic", "vocoder")),
    ("seed-vc", 44_100, 44_100, "personal_research_only", ("content", "speaker", "acoustic", "vocoder")),
])
def test_engine_model_contracts_and_catalog_license_filter(model_id, rate, out_rate, tier, stages):
    from studio_worker.voice_lab.models import Registry

    catalog = Registry()
    model = catalog.models[model_id]
    assert (model.sample_rate_hz, model.output_rate_hz, model.license_tier) == (rate, out_rate, tier)
    assert tuple(model.stages) == stages
    assert catalog.available(commercial_safe_only=True) == ("soulx-singer-svc",)
    assert model.license


def test_rvc_voice_uses_48k_manifest_protect_defaults_and_rejects_mislabeled_checkpoint(tmp_path):
    from studio_worker.voice_lab.models import Registry, VoiceLabError
    from studio_worker.voice_lab.stages import Volume

    path = tmp_path / "models/rvc_voices/camp"
    path.mkdir(parents=True)
    weights = path / "vocal.pth"
    weights.write_bytes(b"checkpoint")
    index = path / "vocal.index"
    index.write_bytes(b"index")
    manifest = {
        "artifact": weights.name, "sha256": hashlib.sha256(weights.read_bytes()).hexdigest(),
        "index": index.name, "index_sha256": hashlib.sha256(index.read_bytes()).hexdigest(),
        "sample_rate_hz": 48000, "vocoder": "TITAN", "encoder": "SPIN",
        "f0_range_hz": [105, 240], "revision": "local-v1", "license": "LicenseRef-Unpublished",
        "license_tier": "personal_research_only", "license_url": "https://example.com/local-weights",
    }
    file = path / "manifest.json"
    file.write_text(json.dumps(manifest))
    catalog = Registry()
    voice = catalog.rvc_voice(Volume(tmp_path), "camp", {})
    assert (voice.weights, voice.index, voice.encoder, voice.vocoder) == (weights, index, "SPIN", "TITAN")
    assert (voice.protect, voice.index_rate, voice.rms_mix_rate) == (.33, .40, 0)
    manifest["sample_rate_hz"] = 40000
    file.write_text(json.dumps(manifest))
    with pytest.raises(VoiceLabError, match="48 kHz"):
        catalog.rvc_voice(Volume(tmp_path), "camp", {})
    manifest["sample_rate_hz"] = 48000
    file.write_text(json.dumps(manifest))
    weights.write_bytes(b"mismatched")
    with pytest.raises(VoiceLabError, match="SHA-256"):
        catalog.rvc_voice(Volume(tmp_path), "camp", {})


def test_training_adam_keeps_parameter_identity_and_contiguous_state():
    torch = pytest.importorskip("torch")
    from studio_worker.voice_lab.drivers import contiguous_adam

    weight = torch.nn.Parameter(torch.ones((3, 4), dtype=torch.float32).T)
    assert not weight.is_contiguous()
    with contiguous_adam(torch):
        optimizer = torch.optim.Adam([weight], lr=.1)
        assert optimizer.param_groups[0]["params"][0] is weight
        assert weight.is_contiguous()
        weight.grad = torch.ones((3, 4)).T
        optimizer.step()
        optimizer.state[weight]["exp_avg"] = torch.ones((3, 4)).T
        optimizer.step()
        assert weight.grad.is_contiguous()
        assert optimizer.state[weight]["exp_avg"].is_contiguous()
        assert float(weight[0, 0].detach()) < .9


def job_paths(root):
    directory = root / "tmp" / "v3" / "test-job"
    directory.mkdir(parents=True)
    lead, reference = root / "lead.wav", root / "reference.wav"
    sf.write(lead, tone(261.625565, 1.31), SR, subtype="FLOAT")
    sf.write(reference, tone(261.625565, 1), SR, subtype="FLOAT")
    events = []
    context = SimpleNamespace(ssd_root=root, work_dir=directory, emit=events.append,
                              check_cancelled=lambda: None, run_stage=lambda _s, _m, _p, body: body())
    request = SimpleNamespace(input=lead, commercial_safe_only=True, options={
        "model_id": "soulx-singer-svc", "reference": str(reference), "choir_preset": "folk_cossack_choir",
        "layer_count": 6, "key": "C major", "render_mix": True,
    })
    return request, context, events


def test_v3_job_delivers_individual_dry_files_and_mono_safe_bus(tmp_path, monkeypatch):
    from studio_worker.voice_lab import run
    from studio_worker.voice_lab import stages
    from studio_worker.voice_lab.audio import phase_correlation
    from studio_worker.mix_matcher.dsp import true_peak_dbtp

    request, context, events = job_paths(tmp_path)
    request.options["apply_studio_post_dsp"] = True
    monkeypatch.setattr(memory, "pressure", lambda: 1)
    received_f0 = []

    def synthetic_model(_runtime, model, stage, tasks, params, directory, **kwargs):
        for task in tasks:
            size = 100 * kwargs["seconds"]
            if stage == "pitch":
                np.savez(task["output"], f0=np.full(size, 261.625565, dtype=np.float32),
                         confidence=np.ones(size, dtype=np.float32), time_sec=np.arange(size) * .01)
            elif stage == "content":
                np.savez(task["output"], source=np.ones((1, size // 2, 1), np.float32))
            elif stage == "acoustic":
                f0 = np.load(task["f0"], allow_pickle=False)
                received_f0.append(f0)
                np.save(task["output"], f0, allow_pickle=False)
            elif stage == "vocoder":
                f0 = np.load(task["mel"], allow_pickle=False)
                pitch = np.repeat(f0, task["output_rate"] // 100)
                phase = np.cumsum(2 * np.pi * pitch / task["output_rate"], dtype=np.float64)
                audio = 1.25 * np.sin(phase) + .05 * np.sin(10 * phase)
                sf.write(task["output"], audio, task["output_rate"], subtype="FLOAT")
            elif stage == "universr":
                audio, sample_rate = sf.read(task["input"], dtype="float32")
                assert sample_rate == 24_000
                sf.write(task["output"], np.repeat(audio, 2), 48_000, subtype="FLOAT")
            else:
                pytest.fail(f"Unexpected stage {stage} on {model}")

    monkeypatch.setattr(stages.Runtime, "run", synthetic_model)
    artifacts = run(request, context)
    dry = [artifact.path for artifact in artifacts if artifact.role == "dry_voice"]
    assert [item.name for item in dry] == [f"voice_{i:02}.wav" for i in range(1, 7)]
    for path, target in zip(dry, received_f0, strict=True):
        assert path.is_relative_to(context.work_dir)
        info = sf.info(path)
        assert (info.samplerate, info.channels, info.frames, info.subtype) == (SR, 1, 62_880, "FLOAT")
        samples, _ = sf.read(path, dtype="float32")
        assert np.isfinite(samples).all() and true_peak_dbtp(samples) <= -0.999
        voiced = samples[SR // 4:3 * SR // 4]
        spectrum = np.abs(np.fft.rfft(voiced * np.hanning(len(voiced)))) ** 2
        fundamental = float(np.median(target[25:75]))
        freqs = np.fft.rfftfreq(len(voiced), 1 / SR)
        assert freqs[np.argmax(spectrum)] == pytest.approx(fundamental, rel=.02)
        passband = (freqs >= .97 * fundamental) & (freqs <= 1.03 * fundamental)
        assert spectrum[passband].sum() / spectrum.sum() > .94
    assert np.median(received_f0[1][:131]) == pytest.approx(130.8, abs=1)  # bass octave
    assert np.median(received_f0[2][:131]) == pytest.approx(392, abs=3)    # open fifth
    assert not np.any(received_f0[2][131:])
    mix = next(artifact.path for artifact in artifacts if artifact.role == "voice_mix")
    mixed, rate = sf.read(mix, dtype="float32")
    assert phase_correlation(mixed) > .5
    assert rate == SR and np.isfinite(mixed).all() and true_peak_dbtp(mixed) <= -.999
    layout = json.loads(next(artifact.path for artifact in artifacts if artifact.role == "voice_layout").read_text())
    assert layout["layers"][1]["name"] == "bass_drone"
    progress = [event["progress"] for event in events if event["event"] == "progress"]
    assert progress and progress == sorted(progress) and progress[-1] < 1


@pytest.mark.parametrize("native", [False, True])
def test_svc_preserves_dry_pauses_unvoiced_consonants_and_quiet_singing(tmp_path, monkeypatch, native):
    from studio_worker.voice_lab import pipeline

    request, context, _ = job_paths(tmp_path)
    request.options = {"model_id": "soulx-singer-svc", "reference": request.options["reference"],
                       "chunk_seconds": 10, "render_mix": False}
    context.request = request
    if not native:
        request.options["f0_backend"] = "swiftf0"
    monkeypatch.setattr(memory, "pressure", lambda: 1)
    # A quiet recording with room bleed, two phrases, a short internal closure
    # and a softer unvoiced fricative. The middle inference chunk is all bleed.
    source = tone(190, 21.0, level=2e-8)
    source[SR:2*SR] = tone(190, level=.0002)
    source[SR+15_000:SR+16_440] = 0
    source[19*SR:20*SR] = tone(230, level=.0002)
    breath = slice(2*SR, 2*SR+SR//4)
    source[breath] = tone(5100, .25, level=.000018)
    sf.write(request.input, source, SR, subtype="FLOAT")
    generated = np.full_like(source, .2)
    conditioned = []

    def external_pitch(_runtime, model, stage, tasks, params, directory, **kwargs):
        assert stage == "pitch"
        for index, task in enumerate(tasks):
            times = np.arange(1000)*.01
            absolute = times+index*8
            hz = np.where((absolute >= 2.0) & (absolute < 2.25), 0., 190.)
            np.savez(task["output"], f0=hz, confidence=np.ones_like(hz), time_sec=times)

    def convert(_stages, voice, audio, pitch, *args):
        conditioned.append(pitch)
        return generated.copy()

    monkeypatch.setattr(pipeline.Runtime, "run", external_pitch)
    monkeypatch.setattr(pipeline.RenderStages, "reference", lambda *args: ({}, None))
    monkeypatch.setattr(pipeline.RenderStages, "convert", convert)
    monkeypatch.setattr(pipeline.RenderStages, "native_lead", lambda *args: generated.copy())
    artifacts = pipeline.run(request, context)
    converted, rate = sf.read(next(a.path for a in artifacts if a.role == "dry_voice"))
    assert rate == SR and len(converted) == len(source)
    if not native:
        assert np.all(conditioned[0][120:180] > 0)
        assert not np.any(conditioned[0][280:1850])
    assert np.max(np.abs(converted[3*SR:18*SR])) < .0002
    assert np.min(converted[SR+5000:2*SR-5000]) > .19
    assert np.min(converted[breath][2500:-2500]) > .18
    assert np.max(np.abs(np.diff(converted))) < .002


def test_commercial_filter_rejects_nested_voice_before_any_stage(tmp_path):
    from studio_worker.voice_lab import VoiceLabError, run

    request, context, _ = job_paths(tmp_path)
    request.options["voices"] = [{"model_id": "yingmusic-svc", "reference": request.options["reference"]}]
    context.run_stage = lambda *_: pytest.fail("A blocked voice reached the model gate.")
    with pytest.raises(VoiceLabError, match="commercial mode") as error:
        run(request, context)
    assert error.value.code == "license_tier_blocked"
    assert list(context.work_dir.iterdir()) == []


def test_rejects_unlimited_mps_watermark(monkeypatch):
    from studio_worker.voice_lab.models import VoiceLabError
    from studio_worker.voice_lab.stages import check_positive_mps_limit

    monkeypatch.setenv("PYTORCH_MPS_HIGH_WATERMARK_RATIO", "0.0")
    with pytest.raises(VoiceLabError, match="positive"):
        check_positive_mps_limit()


def test_legacy_profile_limit_does_not_disqualify_a_six_gb_model(tmp_path, monkeypatch):
    from studio_worker.voice_lab import stages

    monkeypatch.setattr(memory, "pressure", lambda: 1)
    request, context, _ = job_paths(tmp_path)
    runtime = stages.Runtime(context, request.commercial_safe_only)
    weights = tmp_path / "model.bin"
    weights.write_bytes(b"checkpoint")
    manifest = tmp_path / "models/voice_lab/profiles/universr.universr.mlx/manifest.json"
    manifest.parent.mkdir(parents=True)
    license_info = {"license": "MIT", "license_tier": "commercial_safe",
                    "license_url": "https://example.com/license", "revision": "v1"}
    manifest.write_text(json.dumps({
        **license_info, "schema_version": 1, "model_id": "universr", "stage": "universr", "backend": "mlx",
        "shape": {"chunk_seconds": 10, "sample_rate_hz": 24_000, "batch_size": 1}, "measured_on": stages.TARGET,
        "peak_footprint_bytes": 6_000_000_000, "peak_gpu_bytes": 5_000_000_000,
        "memory_budget_bytes": 3_000_000_000, "gpu_budget_bytes": 2_500_000_000,
        "files": {"weights": {**license_info, "path": weights.name,
                              "sha256": hashlib.sha256(weights.read_bytes()).hexdigest()}},
    }))
    profile, = runtime.profiles("universr", "universr", seconds=10, sample_rate=24_000, backends=("mlx",))
    assert profile.files["weights"] == weights.resolve()


def test_pinned_adapter_can_read_legacy_memory_fields_and_cleanup(tmp_path):
    adapter = tmp_path / "adapter.py"
    adapter.write_text("""
from pathlib import Path

def load(job, torch, device):
    assert job["budget"] == job["ceiling"] == 8_500_000_000
    assert job["gpu_budget"] == 0
    assert job["near_memory_target"](force_cleanup=True) is False
    return lambda task: Path(task["output"]).write_text("ok")
""")
    output = tmp_path / "output.txt"
    error = tmp_path / "error.json"
    request = tmp_path / "stage.json"
    request.write_text(json.dumps({
        "driver": "adapter", "backend": "onnx_cpu", "model_id": "custom", "stage": "render",
        "files": {"adapter": str(adapter)}, "tasks": [{"output": str(output)}], "params": {},
        "error": str(error), "stats": str(tmp_path / "stats.json"),
    }))
    env = {**os.environ, "PYTHONPATH": str(Path(__file__).resolve().parents[1]),
           "STUDIOHUB_SSD_ROOT": str(tmp_path)}
    status = subprocess.run([sys.executable, "-B", "-m", "studio_worker.voice_lab._stage", str(request)],
                            cwd=tmp_path, env=env, check=False).returncode
    assert status == 0, error.read_text() if error.is_file() else status
    assert output.read_text() == "ok"


def test_voice_lab_allows_warning_memory_pressure(tmp_path, monkeypatch):
    from studio_worker.voice_lab import VoiceLabError, stages

    request, context, _ = job_paths(tmp_path)
    runtime = stages.Runtime(context, request.commercial_safe_only)
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    monkeypatch.setattr(memory, "monotonic", lambda: 10.0)
    runtime.checkpoint()
    monkeypatch.setattr(memory, "pressure", lambda: 4)
    monkeypatch.setattr(memory, "monotonic", lambda: 10.1)
    with pytest.raises(VoiceLabError, match="critical memory pressure"):
        runtime.checkpoint()


def test_seed_training_limits_validate_duration_and_step_count():
    from studio_worker.voice_lab.models import Registry, VoiceLabError

    registry = Registry()
    assert registry.few_shot_steps(None, 60) == 200
    assert registry.few_shot_steps(300, 300) == 300
    for steps, seconds in ((99, 60), (301, 60), (200, 59.99), (200, 300.01)):
        with pytest.raises(VoiceLabError):
            registry.few_shot_steps(steps, seconds)


def test_rvc_inspects_actual_checkpoint_rate_without_loading_weights(tmp_path):
    torch = pytest.importorskip("torch")
    from studio_worker.voice_lab.models import VoiceLabError
    from studio_worker.voice_lab.rvc import check_checkpoint

    checkpoint = tmp_path / "voice.pth"
    config = [0] * 17 + [40000]
    torch.save({"sr": "48k", "config": config, "weight": {"test": torch.zeros(1)}}, checkpoint)
    with pytest.raises(VoiceLabError, match="48 kHz"):
        check_checkpoint(checkpoint)
    config[-1] = 48000
    torch.save({"sr": "48k", "config": config, "weight": {"test": torch.zeros(1)}}, checkpoint)
    assert check_checkpoint(checkpoint)[-1] == 48000


def test_rvc_converted_weights_cover_list_and_attribute_aliases():
    import mlx.core as mx
    import mlx.nn as nn

    from studio_worker.voice_lab.rvc import _load_mlx

    model = nn.Module()
    model.layer = nn.Linear(2, 2, bias=False)
    model.layers = [model.layer]
    _load_mlx(model, {"layer.weight": mx.array([[1.0, 0.0], [0.0, 2.0]])})
    actual = model.layers[0](mx.array([[3.0, 4.0]]))
    np.testing.assert_array_equal(np.array(actual), [[3.0, 8.0]])


def test_stage_subprocess_inherits_legacy_lock_and_releases_it(tmp_path, monkeypatch):
    from studio_worker.voice_lab import stages

    request, context, _ = job_paths(tmp_path)
    monkeypatch.setattr(memory, "pressure", lambda: 1)
    runtime = stages.Runtime(context, request.commercial_safe_only)
    lock_path = context.ssd_root / ".studiohub-inference.lock"
    probe = """
import fcntl, os, sys
assert os.fstat(int(sys.argv[1])).st_ino == os.stat(sys.argv[3]).st_ino
for path in sys.argv[2:]:
    with open(path, 'ab') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            continue
        sys.exit(1)
"""
    v3_lock = context.ssd_root / "tmp" / "studiohub-model.lock"
    with v3_lock.open("ab") as slot:
        fcntl.flock(slot, fcntl.LOCK_EX)
        context.stage_lock_fd = slot.fileno()
        assert runtime.command([sys.executable, "-c", probe, str(slot.fileno()), lock_path, v3_lock], context.work_dir,
                               model_stage=True) == 0
    with lock_path.open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)


def test_stage_terminates_process_over_budget(tmp_path, monkeypatch):
    from studio_worker.voice_lab import stages, VoiceLabError

    request, context, _ = job_paths(tmp_path)
    worker_pid = os.getpid()
    monkeypatch.setattr(memory, "pressure", lambda: 1)
    monkeypatch.setattr(memory, "stage_footprint",
                        lambda pid: (300_000_000,) * 2 if pid == worker_pid else (8_300_000_000,) * 2)
    runtime = stages.Runtime(context, request.commercial_safe_only)
    with pytest.raises(VoiceLabError, match="physical memory ceiling") as error:
        runtime.command([sys.executable, "-c", "import time; time.sleep(2)"], context.work_dir)
    assert error.value.code == "memory_budget_exceeded"


def test_refinegan_mlx_vocoder_keeps_pitch_guided_grid():
    mx = pytest.importorskip("mlx.core")
    torch = pytest.importorskip("torch")
    from studio_worker.voice_lab.refinegan import RefineGAN

    weights = {"m_source.merge.0.weight": torch.ones(1, 1)}

    def add_conv(name, output, input_, size):
        weights[f"{name}.weight"] = torch.full((output, input_, size), .015)

    add_conv("pre_conv", 2, 1, 3)
    add_conv("downsample_blocks.0", 4, 2, 3)
    add_conv("downsample_blocks.1", 8, 4, 3)
    add_conv("mel_conv", 8, 2, 3)
    add_conv("cond", 8, 2, 1)
    for level, channels, inputs in ((0, 8, 20), (1, 4, 10)):
        prefix = f"upsample_conv_blocks.{level}"
        add_conv(f"{prefix}.input_conv", channels, inputs, 3)
        for block in range(3):
            base = f"{prefix}.blocks.{block}"
            weights[f"{base}.0.weight"] = torch.zeros(channels)
            weights[f"{base}.2.weight"] = torch.zeros(channels)
            for j in range(3):
                add_conv(f"{base}.1.convs1.{j}", channels, channels, 3)
                add_conv(f"{base}.1.convs2.{j}", channels, channels, 3)
    add_conv("conv_post", 1, 4, 3)
    generator = RefineGAN(weights, (3, 2), 48_000)
    condition = mx.ones((1, 2, 5), dtype=mx.float32)
    style = mx.ones((1, 1, 2), dtype=mx.float32)
    mx.random.seed(7)
    low = np.asarray(generator(condition, mx.full((1, 5), 120.0), style))
    mx.random.seed(7)
    high = np.asarray(generator(condition, mx.full((1, 5), 240.0), style))
    assert low.shape == high.shape == (1, 30, 1)
    assert low.dtype == high.dtype == np.float32
    assert np.isfinite(low).all() and np.isfinite(high).all()
    assert not np.array_equal(low, high)


def test_ying_seed_cfg_runs_one_example_per_forward():
    torch = pytest.importorskip("torch")
    from studio_worker.voice_lab.seed import serial_cfg

    class Estimator(torch.nn.Module):
        def forward(self, x, scale, *, offset):
            assert x.shape == (1, 3)
            return x * scale + offset

    estimator = Estimator()
    serial_cfg(torch, estimator)
    features = torch.arange(6, dtype=torch.float32).reshape(2, 3)
    result = estimator(features, torch.tensor([2.0]), offset=torch.tensor([[2.0], [-5.0]]))
    assert torch.equal(result, torch.tensor([[2.0, 4.0, 6.0], [1.0, 3.0, 5.0]]))


def test_swiftf0_bootstraps_without_a_preinstalled_profile(tmp_path, monkeypatch):
    from studio_worker.release3.contracts import V3JobContext, V3Request
    from studio_worker.storage import SSD
    from studio_worker.voice_lab import stages

    request, context, events = job_paths(tmp_path)
    ctx = V3JobContext(V3Request("voice", "voice_lab", request.input, request.options, True),
                       SSD(tmp_path), context.work_dir, events.append, lambda: None)
    monkeypatch.setattr(memory, "pressure", lambda: 1)

    def execute(_runtime, profile, tasks, _params, _directory):
        assert ctx.stage_lock_fds
        assert profile.backend == "onnx_cpu"
        np.savez(tasks[0]["output"], f0=[260], confidence=[1], time_sec=[0])
        return {"peak_footprint_bytes": 1000, "peak_gpu_bytes": 0}

    monkeypatch.setattr(stages.Runtime, "_run", execute)
    output = context.work_dir / "pitch.npz"
    runtime = stages.Runtime(ctx, True)
    runtime.run("swiftf0", "pitch", [{"input": request.input, "output": output}], {},
                context.work_dir, seconds=10, sample_rate=16_000)
    with np.load(output) as result:
        assert result["f0"].tolist() == [260]


def test_universr_retries_smaller_python_windows_on_allocation_failure(tmp_path, monkeypatch):
    from studio_worker.suno_rescue import universr_block
    from studio_worker.voice_lab import drivers

    torch = pytest.importorskip("torch")
    attempts = []
    cleanup = []

    def enhance(samples, **options):
        attempts.append(samples.shape[0])
        assert options["input_sr"] == 24_000
        if samples.shape[0] >= 144_000:
            raise RuntimeError("DefaultCPUAllocator: can't allocate memory")
        return torch.full((samples.shape[0] * 2,), .25, dtype=torch.float32)

    model = SimpleNamespace(enhance=enhance)
    model.float = model.eval = lambda: model
    monkeypatch.setitem(sys.modules, "universr", SimpleNamespace(
        UniverSR=SimpleNamespace(from_pretrained=lambda *_args, **_kwargs: model)
    ))
    monkeypatch.setattr(universr_block, "limit_activations", lambda *_: None)
    source, output = tmp_path / "source.wav", tmp_path / "result.wav"
    sf.write(source, np.full(8 * 24_000, .1, np.float32), 24_000, subtype="FLOAT")
    run = drivers.universr({"files": {"weights": tmp_path / "pytorch_model.bin", "config": tmp_path / "config.yaml"},
                            "checkpoint": lambda: None, "clear_caches": lambda: cleanup.append("cleared")}, torch, "cpu")
    run({"input": source, "output": output, "output_rate": SR, "frames": 8 * SR, "seed": 0})

    assert 240_000 <= attempts[0] < 241_000 and 144_000 <= attempts[1] < 145_000
    assert attempts[2:] == [96_000] * 3 and cleanup == ["cleared", "cleared"]
    np.testing.assert_array_equal(sf.read(output, dtype="float32")[0], np.full(8 * SR, .25, np.float32))


def test_universr_restarts_all_chunks_in_python_after_a_native_abort(tmp_path, monkeypatch):
    from studio_worker.creative_ai.runtime import CreativeError
    from studio_worker.release3.audio_cpp_bridge import NATIVE_FALLBACK
    from studio_worker.voice_lab import stages

    request, ctx, events = job_paths(tmp_path)
    ctx.request = request
    runtime = stages.Runtime(ctx, True)
    monkeypatch.setattr(runtime, "prepare_native", lambda _: "universr" not in runtime.native_unavailable)
    outputs = [ctx.work_dir / f"enhanced-{index}.wav" for index in range(2)]
    source = ctx.work_dir / "vocoder.wav"
    sf.write(source, np.full(256, .25, np.float32), 24_000, subtype="FLOAT")
    tasks = [{"input": source, "output": file, "output_rate": SR, "frames": 512, "seed": 0} for file in outputs]

    def native(_ctx, *, output_path, **_):
        if not outputs[0].exists():
            sf.write(output_path, np.ones(512, np.float32), SR, subtype="FLOAT")
        else:
            ctx.emit({"event": "warning", "code": NATIVE_FALLBACK, "message": "audio-cli exited with status -6"})
            raise CreativeError(NATIVE_FALLBACK, "audio-cli exited with status -6")

    def python(profile, stages, _params, _directory):
        assert profile.backend == "pytorch_cpu"
        for task in stages:
            assert not task["output"].exists()
            sf.write(task["output"], np.full(task["frames"], .25, np.float32), SR, subtype="FLOAT")
        return {"peak_footprint_bytes": 1000, "peak_gpu_bytes": 0}

    monkeypatch.setattr(stages, "audio_cpp_bridge", native)
    monkeypatch.setattr(runtime, "_run", python)
    runtime.run("universr", "universr", tasks, {}, ctx.work_dir, seconds=10, sample_rate=24_000)
    assert [event["code"] for event in events] == [NATIVE_FALLBACK]
    assert all(np.all(sf.read(path, dtype="float32")[0] == .25) for path in outputs)


def test_rvc_stage_requires_profile_for_exact_voice_and_index(tmp_path, monkeypatch):
    from studio_worker.voice_lab import VoiceLabError, stages

    _, context, _ = job_paths(tmp_path)
    context.run_stage = lambda *_: pytest.fail("Unprofiled RVC index reached the model gate.")
    runtime = stages.Runtime(context, False)
    voice = tmp_path / "voice.pth"
    measured = SimpleNamespace(files={"voice": voice, "index": tmp_path / "measured.index"})
    monkeypatch.setattr(runtime, "profiles", lambda *_args, **_kwargs: iter([measured]))
    with pytest.raises(VoiceLabError, match="pin this voice and enabled index") as error:
        runtime.run("rvc-mlx-48k", "acoustic", [], {"weights": voice, "index_rate": .4, "index": tmp_path / "other.index"},
                    context.work_dir, seconds=10, sample_rate=SR)
    assert error.value.code == "unsupported_backend"


@pytest.mark.parametrize("profile", [False, True])
def test_native_universr_crossfades_before_the_backend_can_hard_splice(tmp_path, monkeypatch, profile):
    from studio_worker.voice_lab import stages

    request, ctx, _ = job_paths(tmp_path)
    ctx.request = request
    runtime = stages.Runtime(ctx, True)
    source = ctx.work_dir / "vocoder.wav"
    destination = ctx.work_dir / "extended.wav"
    rate = 24_000
    t = np.arange(10 * rate) / rate
    audio = (.18 * np.sin(2 * np.pi * 220 * t) + .05 * np.sin(2 * np.pi * 3000 * t)).astype("float32")
    sf.write(source, audio, rate, subtype="FLOAT")
    task = dict(input=source, output=destination, frames=len(t) * 2, output_rate=SR, seed=7)
    call_lengths = []

    def enhance(src, dst):
        x, sr = sf.read(src, dtype="float32")
        assert sr == rate
        call_lengths.append(len(x))
        # Independent predictions can differ in DC at their edges. Mimic a native
        # hard splice if given a buffer larger than the backend analysis window.
        y = np.repeat(x, 2) + (.12 if len(call_lengths) % 2 else -.12)
        y[287232:] -= .24
        sf.write(dst, y, SR, subtype="FLOAT")

    monkeypatch.setattr(runtime, "prepare_native", lambda _: True)
    if profile:
        def command(argv, *args, **kwargs):
            enhance(argv[argv.index("--audio") + 1], argv[argv.index("--out") + 1])
            return 0
        monkeypatch.setattr(runtime, "command", command)
        runtime._run_audio_cpp(SimpleNamespace(model_id="universr", stage="universr",
                                               files={"executable": "audio-cli", "weights": "gguf"}), [task])
    else:
        def native(_, *, input_path, output_path, **kwargs):
            enhance(input_path, output_path)
        monkeypatch.setattr(stages, "audio_cpp_bridge", native)
        runtime.run("universr", "universr", [task], {}, ctx.work_dir, seconds=10, sample_rate=rate)

    rendered, out_rate = sf.read(destination, dtype="float32")
    assert len(call_lengths) >= 2 and max(call_lengths) <= 143616
    assert all(n % 256 == 0 for n in call_lengths)
    assert out_rate == SR and rendered.shape == (10 * SR,)
    residual = rendered - np.repeat(audio, 2)
    assert np.max(np.abs(np.diff(residual))) < .0001
    assert np.isfinite(rendered).all() and np.max(np.abs(rendered)) < .999
