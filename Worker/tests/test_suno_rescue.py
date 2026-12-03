import io
import json
import os
import signal
import subprocess
import sys
import threading
import weakref
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import numpy as np
import pytest
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from studio_worker.storage import SSD
from studio_worker.creative_ai.runtime import CreativeError
from studio_worker.suno_rescue import run_suno_rescue
from studio_worker.suno_rescue import audio, backends, catalog, macos, pipeline, runtime
from studio_worker.suno_rescue.catalog import CATALOG_PATH


KARAOKE = "mvsep_karaoke_bs_roformer"
DEREVERB = "mvsep_dereverb_bs_roformer"
DEEFFECT = "deeffect_vocals"
APOLLO = "apollo_vocal_lew"
APOLLO_ORIGINAL = "apollo_original"
UNIVERSR = "universr_48k"
MOSSFORMER = "mossformer2_se_48k_mlx"


@pytest.fixture
def job(tmp_path, monkeypatch):
    ssd = SSD(tmp_path)
    (tmp_path / "tmp").mkdir()
    source = tmp_path / "processed demo.wav"
    grid = np.arange(48_000, dtype=np.float32) / 48_000
    samples = np.column_stack((0.2 * np.sin(2 * np.pi * 187 * grid),
                               0.1 * np.sin(2 * np.pi * 251 * grid)))
    sf.write(source, samples, 48_000, subtype="FLOAT")
    monkeypatch.setattr(SSD, "configure", lambda: ssd)
    monkeypatch.setattr(pipeline, "supervise", lambda _: nullcontext(SimpleNamespace(check=lambda: None)))
    monkeypatch.setattr(pipeline.Catalog, "materialize",
                        lambda _, model_id, emit, **kwargs: (tmp_path / "w", tmp_path / "c"))
    calls = []

    def process(spec, directory, supervisor, on_chunk):
        calls.append(spec.copy())
        samples, rate = sf.read(spec["input"], dtype="float32", always_2d=True)
        assert rate == spec["sample_rate"]
        assert np.isfinite(samples).all()
        sf.write(spec["output"], samples * 0.5, rate, subtype="FLOAT")
        on_chunk(1, 1, 0)
        return 123_000_000

    monkeypatch.setattr(pipeline, "run_stage_process", process)
    return source, samples, calls


def test_spectral_branch_restores_lead_and_publishes_three_aligned_stems(job):
    source, samples, calls = job
    events = []
    result = run_suno_rescue({"id": "a", "input": str(source), "deeffect": True, "input_sr": 16_000}, events.append)
    assert [c["id"] for c in calls] == ["viperx-1297", KARAOKE, DEREVERB, DEEFFECT, APOLLO, UNIVERSR]
    assert [(c["chunk_seconds"], c["overlap_seconds"]) for c in calls] == [(10, 2)] * 4 + [(10, 4), (10, 2)]
    assert calls[-1]["input_sr"] == 16_000
    assert set(result["stems"]) == {"vocals_lead", "vocals_backing", "instrumental"}
    assert {path.name for path in Path(result["output_dir"]).iterdir()} == {
        "lead_rescued.wav", "backing_vocals.wav", "instrumental.wav",
    }
    assert result["peak_memory_bytes"] == 123_000_000
    for stem, gain in {"vocals_lead": 1/64, "vocals_backing": 1/4, "instrumental": 1/2}.items():
        path = result["stems"][stem]
        info = sf.info(path)
        assert (info.samplerate, info.channels, info.subtype, info.frames) == (48_000, 2, "FLOAT", len(samples))
        np.testing.assert_allclose(sf.read(path, dtype="float32")[0][64:-64], (samples * gain)[64:-64], atol=3e-5)
    assert {event["id"] for event in events} == {"a"}
    fractions = [event["progress"] for event in events if event["event"] == "progress"]
    assert fractions == sorted(fractions)
    assert [event["model"] for event in events if "completed_chunks" in event] == [c["id"] for c in calls]
    assert events[-1]["event"] == "result"
    assert events[-1]["progress"] == 1
    assert all(json.dumps(event, allow_nan=False) for event in events)


@pytest.mark.parametrize("bits", [24, 32])
def test_export_preserves_original_grid_top_octave_and_linked_true_peak_headroom(job, bits):
    from scipy.signal import firwin, resample_poly

    interpolation = firwin(257, 0.25, window=("kaiser", 10))

    source, _, _ = job
    # Deliberately off both the 44.1 kHz grid and the file I/O block size.
    t = np.arange(96_012) / 48_000
    low = np.sin(2 * np.pi * 375 * t)
    air = np.sin(2 * np.pi * 23_800 * t)
    samples = (2.1 * low + 0.25 * air).astype(np.float32)
    sf.write(source, np.column_stack((samples, -samples)), 48_000, subtype="FLOAT")
    result = run_suno_rescue({"input": str(source), "wav_bits": bits}, None)
    outputs = {}
    for stem, path in result["stems"].items():
        y, rate = sf.read(path, dtype="float32", always_2d=True)
        assert rate == 48_000 and y.shape == (len(t), 2)
        assert np.isfinite(y).all() and (abs(y) < 0.999).all()
        assert np.max(abs(resample_poly(y, 4, 1, axis=0, window=interpolation))) <= 10 ** (-1 / 20) + 2e-6
        np.testing.assert_allclose(y[:, 0], -y[:, 1], atol=3e-7)
        outputs[stem] = y[:96_000, 0].astype(float)

    # At 375 Hz the mock separator returns half the bus as lead/backing.
    # Above its Nyquist boundary the original 48 kHz mix belongs in the
    # residual. The common export attenuation must preserve both ratios.
    center = slice(480, 95_520)  # 1.98 seconds; use direct least-squares projections.
    basis = np.column_stack((low[center], air[center]))
    lo, hi = np.linalg.lstsq(basis, outputs["instrumental"][center], rcond=None)[0]
    gain = lo / 1.05
    assert 0 < gain < 1
    assert hi == pytest.approx(0.25 * gain, rel=0.005)
    backing_low = np.linalg.lstsq(basis, outputs["vocals_backing"][center], rcond=None)[0][0]
    assert backing_low == pytest.approx(lo / 2, rel=0.001)


@pytest.mark.parametrize("source_rate", [44_100, 48_000])
def test_multiband_export_keeps_calibration_and_pitch_on_both_input_grids(job, source_rate):
    source, _, _ = job
    tones = np.array([100, 1000, 6000, 16_000])
    amplitudes = np.array([0.12, 0.21, 0.054, 0.018])

    def basis(t):
        return np.sin(2 * np.pi * t[:, None] * tones)

    signal = basis(np.arange(source_rate) / source_rate) @ amplitudes
    sf.write(source, np.column_stack((signal, 0.5 * signal)), source_rate, subtype="FLOAT")
    result = run_suno_rescue({"input": str(source)}, None)
    middle = slice(4800, 43_200)  # Integer cycles, away from file edges.
    probe = basis(np.arange(48_000)[middle] / 48_000)
    for role, expected_gain in {"vocals_lead": 1/32, "vocals_backing": 1/4, "instrumental": 1/2}.items():
        y, rate = sf.read(result["stems"][role], always_2d=True)
        assert rate == 48_000 and y.shape == (48_000, 2)
        measured = 2 * probe.T @ y[middle, 0] / len(probe)
        error_db = 20 * np.log10(measured / (expected_gain * amplitudes))
        np.testing.assert_allclose(error_db, 0, atol=0.1)


@pytest.mark.parametrize("source_rate", [24_000, 44_100, 48_000])
def test_automatic_spectral_preserves_supported_sibilants_and_rejects_stationary_hiss(tmp_path, source_rate):
    from scipy.signal import butter, sosfilt
    from studio_worker.suno_rescue.spectral import _restore_attacks, preserve_vocal_detail

    def vocal(t, oscillator, audible):
        # Alternate 160 ms sibilants and rests across the streamed processing boundaries.
        envelope = np.exp(-((np.remainder(t + .2, .4) - .2) / .046) ** 2)
        tone = .1 * np.sin(2 * np.pi * 440 * t)
        air = .018 * oscillator(2 * np.pi * 13_250 * t) * envelope if audible else 0
        return np.column_stack((tone + air, .4 * (tone + air)))

    dry, restored, output = (tmp_path / f"{n}.wav" for n in ("dry", "sr", "output"))
    duration = 4
    t = np.arange(48_000 * duration) / 48_000
    source_t = np.arange(source_rate * duration) / source_rate
    src = vocal(source_t, np.sin, source_rate > 24_000)
    if source_rate > 24_000:
        noise = np.random.default_rng(42).standard_normal(len(src))
        hiss = sosfilt(butter(5, [15_000, 17_000], fs=source_rate, btype="bandpass", output="sos"), noise)
        src += .012 * np.column_stack((hiss, .4 * hiss))
    predicted = vocal(t, np.cos, True)
    sf.write(dry, src, source_rate, subtype="FLOAT")
    sf.write(restored, predicted, 48_000, subtype="FLOAT")
    preserve_vocal_detail(dry, restored, output, lambda: None)
    y, rate = sf.read(output, dtype="float32", always_2d=True)
    assert rate == 48_000 and y.shape == predicted.shape and np.isfinite(y).all()
    np.testing.assert_allclose(y[:, 1], .4 * y[:, 0], atol=2e-6)
    if source_rate == rate:
        # A continuous analysis and a memory-bounded export must match at every splice.
        continuous = _restore_attacks(src.astype("float32"), predicted.astype("float32"))
        np.testing.assert_allclose(y, continuous, atol=2e-7)
    band = butter(5, [12_500, 14_000], fs=rate, btype="bandpass", output="sos")
    target = vocal(t, np.sin, True) if source_rate > 24_000 else predicted
    expected = sosfilt(band, target[:, 0])
    assert np.corrcoef(sosfilt(band, y[:, 0]), expected)[0, 1] > .96
    rejection = sosfilt(butter(5, [15_000, 17_000], fs=rate, btype="bandpass", output="sos"), y[:, 0])
    assert np.sqrt(np.mean(rejection ** 2)) < .00015


@pytest.mark.parametrize("frames", [1, 143, 390_144])
def test_automatic_spectral_keeps_exact_silence_and_short_grids(tmp_path, frames):
    from studio_worker.suno_rescue.spectral import preserve_vocal_detail

    dry, restored, output = (tmp_path / f"{n}.wav" for n in ("dry", "sr", "output"))
    for path in (dry, restored):
        sf.write(path, np.zeros((frames, 2), dtype="float32"), 48_000, subtype="FLOAT")
    preserve_vocal_detail(dry, restored, output, lambda: None)
    y, rate = sf.read(output, always_2d=True)
    assert rate == 48_000 and y.shape == (frames, 2) and not y.any()


def test_spectral_blend_uses_both_channels_when_only_one_has_strong_evidence(tmp_path):
    from studio_worker.suno_rescue.spectral import preserve_vocal_detail

    dry, restored, output = (tmp_path / f"{n}.wav" for n in ("dry", "sr", "output"))
    t = np.arange(48_000 * 3) / 48_000
    envelope = np.exp(-((np.remainder(t + .2, .4) - .2) / .046) ** 2)
    original = .1 * envelope * np.sin(2 * np.pi * 13_250 * t)
    predicted = .1 * envelope * np.cos(2 * np.pi * 13_250 * t)
    sf.write(dry, np.column_stack((original, .08 * original)), 48_000, subtype="FLOAT")
    sf.write(restored, np.column_stack((predicted, predicted)), 48_000, subtype="FLOAT")
    preserve_vocal_detail(dry, restored, output, lambda: None)
    y = sf.read(output)[0]
    attack = (envelope > .85) & (t > .25) & (t < 2.75)
    # The right channel alone disagrees by ~22 dB. The stereo evidence retains
    # its original phase and level on the same sibilants as the left channel.
    np.testing.assert_allclose(y[attack, 1], .08 * original[attack], atol=.002)


@pytest.mark.parametrize("input_rate", [None, 16_000, 24_000])
def test_original_high_band_is_only_restored_for_automatic_spectral(job, monkeypatch, input_rate):
    source, _, _ = job
    preserve = Mock(side_effect=lambda dry, restored, output, check: restored)
    monkeypatch.setattr(pipeline, "preserve_vocal_detail", preserve)
    options = {} if input_rate is None else {"input_sr": input_rate}
    run_suno_rescue({"input": str(source), **options}, None)
    assert preserve.call_count == (1 if input_rate is None else 0)


def test_native_universr_uses_a_single_aligned_window_with_smooth_joins(job, monkeypatch):
    from scipy.signal import resample_poly

    source, _, _ = job
    rate = 48_000
    t = np.arange(12 * rate + 13) / rate
    samples = (0.25 * np.sin(2 * np.pi * 300 * t)).astype(np.float32)
    sf.write(source, samples, rate, subtype="FLOAT")
    check = lambda: None
    render = pipeline.Render(catalog.Catalog(SSD(source.parent)), source.parent / "tmp",
                             SimpleNamespace(check=check), lambda _: None, 1, 24_000,
                             SimpleNamespace(check_cancelled=check))
    sizes = []

    def native(ctx, *, input_path, output_path, request_options, **kwargs):
        low, low_rate = sf.read(input_path, dtype="float32")
        assert low_rate == request_options["input_sample_rate"] == 24_000
        # The pinned backend concatenates internal chunks without a crossfade
        # and discards any partial 512-sample iSTFT hop.
        assert request_options["audio_chunk_duration_sec"] == 0
        assert len(low) * 2 <= 287_232 and len(low) * 2 % 512 == 0
        sizes.append(len(low))
        reconstructed = resample_poly(low, 2, 1)
        # Expose hard joins if the adapter ever concatenates predictions.
        sf.write(output_path, reconstructed + 0.05 * (-1) ** len(sizes), rate, subtype="FLOAT")

    monkeypatch.setattr(pipeline, "audio_cpp_bridge", native)
    output = render.predict(UNIVERSR, source)
    wave, actual_rate = sf.read(output)
    assert len(sizes) >= 3 and len(wave) == len(t) and actual_rate == rate
    # A 300 Hz sine at -12 dBFS has at most a 0.00982 intersample step.
    for joins in (5.984, 5.984 - 2, 6, 10):
        for frame in np.arange(round(rate * joins), len(t) - 32, round(rate * joins)):
            assert np.max(abs(np.diff(wave[frame-4:frame+5]))) < 0.0105


def test_branch_b_publishes_only_a_dry_pcm24_mono_lead(job):
    source, samples, calls = job
    destination = source.parent / "Voice Lab"
    destination.mkdir()
    result = run_suno_rescue({
        "input": str(source), "mode": "dry-lead-extract", "source_is_vocals": True,
        "wav_bits": 24, "output_dir": str(destination),
    }, None)
    assert [c["id"] for c in calls] == [KARAOKE, DEREVERB]
    assert set(result["stems"]) == {"vocals_lead"}
    path = Path(result["stems"]["vocals_lead"])
    assert set(destination.iterdir()) == {path}
    assert (sf.info(path).samplerate, sf.info(path).channels, sf.info(path).subtype) == (48_000, 1, "PCM_24")
    np.testing.assert_allclose(sf.read(path)[0][64:-64], samples.mean(axis=1)[64:-64] / 4, atol=3e-5)


@pytest.mark.parametrize("universr", [False, True])
def test_rap_is_a_separate_mono_pipeline(job, universr):
    source, _, calls = job
    speech_like = np.random.default_rng(8).normal(size=(48_000, 2)).astype(np.float32) * 0.02
    sf.write(source, speech_like, 48_000, subtype="FLOAT")
    result = run_suno_rescue({
        "input": str(source), "mode": "dry-rap-speech-rescue", "content": "dry_rap", "universr": universr,
    }, None)
    assert [c["id"] for c in calls] == [MOSSFORMER] + ([UNIVERSR] if universr else [])
    assert calls[-1].get("input_sr") == (24_000 if universr else None)
    assert set(result["stems"]) == {"vocals"}
    assert sf.info(result["stems"]["vocals"]).channels == 1


@pytest.mark.parametrize("content", [None, "singing", "speech"])
def test_rap_blocks_undeclared_content_and_sustained_singing(job, content):
    source, _, calls = job
    t = np.arange(71_000, dtype=np.float32) / 48_000
    note = 0.2 * np.sin(2 * np.pi * 220 * t + 0.45 * np.sin(2 * np.pi * 5 * t))
    sf.write(source, note, 48_000, subtype="FLOAT")
    with pytest.raises(ValueError, match="speech|Sustained"):
        run_suno_rescue({"input": str(source), "mode": "dry-rap-speech-rescue", "content": content}, None)
    assert not calls
    assert not (source.parent / "outputs").exists()


@pytest.mark.parametrize(("seconds", "overlap_seconds"), [(10, 2), (10, 4), (6, 2), (4, 2)])
def test_streaming_hann_reconstructs_channel_alignment_and_non_aligned_tail(tmp_path, seconds, overlap_seconds):
    rate = 8_000
    frames = 21 * rate + 137
    samples = np.random.default_rng(9).uniform(-0.7, 0.7, (frames, 2)).astype(np.float32)
    source, target = tmp_path / "source.wav", tmp_path / "out.wav"
    sf.write(source, samples, rate, subtype="FLOAT")
    chunks = []

    def predict(block):
        assert (block.shape, block.dtype) == ((seconds * rate, 2), np.float32)
        chunks.append(block[0].copy())
        return block

    progress = []
    audio.overlap_add(source, target, seconds, overlap_seconds, predict, lambda *event: progress.append(event))
    rendered, actual_rate = sf.read(target, dtype="float32", always_2d=True)
    np.testing.assert_allclose(rendered, samples, rtol=0, atol=1e-7)
    hops = (seconds - overlap_seconds) * rate
    np.testing.assert_array_equal(chunks, samples[np.arange(len(chunks)) * hops])
    assert actual_rate == rate
    assert [event[:2] for event in progress] == [(index + 1, len(chunks)) for index in range(len(chunks))]


def test_hann_crossfade_uses_complementary_tapers(tmp_path):
    rate = 100
    source, target = tmp_path / "source.wav", tmp_path / "out.wav"
    sf.write(source, np.ones(10 * rate + 17, dtype=np.float32), rate, subtype="FLOAT")
    levels = iter((0.25, 0.75))
    audio.overlap_add(source, target, 10, 2, lambda block: np.full_like(block, next(levels)), lambda *_: None)
    actual = sf.read(target, dtype="float32")[0]
    fade = (1 - np.cos(np.linspace(0, np.pi, 2 * rate))) / 2
    np.testing.assert_allclose(actual[8 * rate:10 * rate], 0.25 + 0.5 * fade, atol=1e-7)
    assert actual[0] == 0.25
    assert actual[-1] == 0.75


def test_rejects_nonfinite_model_waveform(tmp_path):
    source, target = tmp_path / "source.wav", tmp_path / "out.wav"
    sf.write(source, np.ones(33, dtype=np.float32), 48_000, subtype="FLOAT")
    with pytest.raises(ValueError, match="invalid fp32 audio"):
        audio.overlap_add(source, target, 10, 2, lambda block: np.full_like(block, np.nan), lambda *_: None)


@pytest.mark.parametrize("block_length", (1, 13, 64, 4096))
def test_true_peak_keeps_bandlimited_intersample_transient_across_blocks(block_length):
    from scipy.signal import firwin, resample_poly

    samples = np.zeros((385, 2), dtype=np.float32)
    # Force many taps to add constructively between two samples.
    kernel = firwin(257, 0.25, window=("kaiser", 10)) * 4
    samples[140:204, 1] = 0.46 * np.sign(kernel[2::4][::-1])
    reconstruction = resample_poly(samples, 4, 1, axis=0, window=kernel / 4)
    reference = np.max(abs(reconstruction))
    assert np.max(abs(samples)) < 0.5 and reference > 1
    measured = audio.true_peak_amplitude(samples[i:i+block_length] for i in range(0, len(samples), block_length))
    assert reference <= measured + 2e-6 <= reference + 0.005


def test_transcode_preserves_nonempty_sub_filter_length_wavs(tmp_path):
    source, target = tmp_path / "source.wav", tmp_path / "out.wav"
    sf.write(source, np.full(16, 0.2, dtype=np.float32), 48_000, subtype="FLOAT")
    audio.transcode(source, target, 44_100, 2)
    data, rate = sf.read(target, dtype="float32")
    assert rate == 44_100
    assert data.shape == (15, 2)
    assert np.isfinite(data).all() and data.any()
    np.testing.assert_array_equal(data[:, 0], data[:, 1])


@pytest.mark.parametrize("recording", [False, True])
def test_core_audio_guard_uses_logic_input_stream_and_its_hardware_device(recording, monkeypatch):
    monitor = macos.Recording.__new__(macos.Recording)
    monitor.known_inputs = {}
    properties = {(1, b"prs#", b"glob"): [2, 3], (2, b"piri", b"glob"): [1],
                  (3, b"piri", b"glob"): [int(recording)],
                  (3, b"pdv#", b"inpt"): [8], (8, b"gone", b"glob"): [1]}
    monkeypatch.setattr(monitor, "read", lambda dev, code, scope=b"glob": properties[dev, code, scope], raising=False)
    monkeypatch.setattr(monitor, "bundle_id", {2: "com.apple.Safari", 3: "com.apple.logic10"}.get, raising=False)
    assert monitor.active() is recording


def test_recording_guard_keeps_the_known_route_during_a_hal_refresh(monkeypatch):
    monitor = macos.Recording.__new__(macos.Recording)
    monitor.known_inputs = {}
    properties = {(1, b"prs#", b"glob"): [3], (3, b"piri", b"glob"): [1],
                  (3, b"pdv#", b"inpt"): [8], (8, b"gone", b"glob"): [1],
                  (1, b"dIn ", b"glob"): [9], (9, b"gone", b"glob"): [0]}
    monkeypatch.setattr(monitor, "read", lambda dev, code, scope=b"glob": properties[dev, code, scope], raising=False)
    monkeypatch.setattr(monitor, "bundle_id", Mock(side_effect=["com.apple.logic10", None, None]), raising=False)
    assert monitor.active()
    properties[3, b"pdv#", b"inpt"] = None
    assert monitor.active()
    properties[3, b"piri", b"glob"] = [0]
    assert not monitor.active()


def test_catalog_fetches_only_verified_artifacts_inside_ssd(tmp_path, monkeypatch):
    calls = []
    events = []

    def fetch(artifact, path, progress):
        calls.append((artifact, path))
        if progress is not None:
            progress(30, 50, 30, 2 / 3)

    monkeypatch.setattr(catalog, "fetch", fetch)
    resolver = catalog.Catalog(SSD(tmp_path))
    weights, config = resolver.materialize(APOLLO, events.append)
    folder = tmp_path / "models" / "suno-rescue" / APOLLO
    assert weights.parent == config.parent == folder
    assert calls[0][0].sha256 == resolver.models[APOLLO]["weights"]["sha256"]
    assert calls[1][0].sha256 == resolver.models[APOLLO]["config"]["sha256"]
    assert events[0]["model_id"] == APOLLO
    assert events[0]["event"] == "download_progress"


def test_v3_apollo_prefers_only_a_verified_local_lew_pair(tmp_path):
    resolver = catalog.Catalog(SSD(tmp_path))
    folder = tmp_path / "models" / "suno-rescue" / APOLLO
    folder.mkdir(parents=True)
    assert resolver.apollo_for_v3() == APOLLO_ORIGINAL

    entry = resolver.models[APOLLO]
    for kind in ("weights", "config"):
        path = folder / Path(entry[kind]["url"]).name
        path.write_text(kind)
        entry[kind]["sha256"] = catalog.digest(path)

    assert resolver.apollo_for_v3() == APOLLO
    path.write_text("modified")
    assert resolver.apollo_for_v3() == APOLLO_ORIGINAL


def test_no_failed_or_non_finite_stage_is_published(job, monkeypatch):
    source, _, _ = job
    target = source.parent / "requested"
    target.mkdir()

    def fail(spec, *_):
        sf.write(spec["output"], np.zeros(31, dtype=np.float32), 44_100)
        raise runtime.MemoryBudgetError("stage exceeded the memory budget")

    monkeypatch.setattr(pipeline, "run_stage_process", fail)
    with pytest.raises(runtime.MemoryBudgetError, match="memory budget"):
        run_suno_rescue({"input": str(source), "output_dir": str(target)}, None)
    assert not list(target.iterdir())
    assert not list((source.parent / "tmp").iterdir())


def test_a_rescue_job_obeys_the_existing_worker_inference_lock(job):
    source, _, calls = job
    with SSD(source.parent).inference_lock(), pytest.raises(RuntimeError, match="already running"):
        run_suno_rescue({"input": str(source)}, None)
    assert not calls


def test_roformer_fallback_restarts_the_stage_without_regressing_progress(job, monkeypatch):
    source, _, _ = job
    original = pipeline.run_stage_process
    attempts = []
    events = []

    def process(spec, directory, supervisor, on_chunk):
        if spec["id"] == KARAOKE:
            attempts.append(spec["backend"])
            if len(attempts) == 1:
                on_chunk(1, 2, 2)
                Path(spec["output"]).touch()
                raise runtime.BackendError("unsupported model on MLX")
            assert not Path(spec["output"]).exists()
        return original(spec, directory, supervisor, on_chunk)

    monkeypatch.setattr(pipeline, "run_stage_process", process)
    run_suno_rescue({"input": str(source), "mode": "dry-lead-extract", "source_is_vocals": True}, events.append)
    assert attempts == ["mlx-roformer", "pymss-cpu"]
    assert [e["code"] for e in events if e["event"] == "warning"] == ["roformer_fallback"]
    progress = [e["progress"] for e in events if e["event"] == "progress"]
    assert progress == sorted(progress)


@pytest.mark.parametrize("model_id", [APOLLO_ORIGINAL, UNIVERSR])
def test_memory_headroom_retries_with_shorter_windows_and_discards_partial_output(job, monkeypatch, model_id):
    source, _, _ = job
    ssd = SSD(source.parent)
    events = []
    render = pipeline.Render(catalog.Catalog(ssd), source.parent / "tmp", SimpleNamespace(check=lambda: None),
                             events.append, 1, 24_000)
    attempts = []

    def process(spec, directory, supervisor, on_chunk):
        output = Path(spec["output"])
        assert not output.exists()
        attempts.append((spec["chunk_seconds"], spec["overlap_seconds"]))
        output.write_bytes(str(spec["chunk_seconds"]).encode())
        on_chunk(1, len(attempts), 2)
        if spec["chunk_seconds"] > 4:
            raise runtime.ChunkMemoryError("The model could not allocate memory")
        return 2_000_000_000

    monkeypatch.setattr(pipeline, "run_stage_process", process)
    output = render.predict(model_id, source)
    assert [seconds for seconds, _ in attempts] == [10, 6, 4]
    assert all(2 * overlap <= seconds for seconds, overlap in attempts)
    assert output.read_bytes() == b"4"
    assert render.position == 1
    assert [event["code"] for event in events if event["event"] == "warning"] == ["smaller_chunk"] * 2
    progress = [event["progress"] for event in events if event["event"] == "progress"]
    assert progress == sorted(progress)


def test_v3_spectral_uses_python_apollo_when_lew_is_absent(job, monkeypatch):
    source, _, calls = job
    work = source.parent / "tmp" / "job"
    work.mkdir()
    ssd = SSD(source.parent)
    request = SimpleNamespace(input=source, options={"mode": "suno"}, commercial_safe_only=False)
    ctx = SimpleNamespace(request=request, ssd=ssd, work_dir=work, supervisor=None,
                          check_cancelled=lambda: None, emit=lambda event: None,
                          run_stage=lambda stage, model_id, profile_id, body: body())
    native_models = []

    def native(ctx, *, model_id, **kwargs):
        native_models.append(model_id)
        raise CreativeError("unsupported_backend", "native model missing")

    monkeypatch.setattr(pipeline, "audio_cpp_bridge", native)
    artifacts = pipeline.run(request, ctx)

    assert native_models == ["universr"]
    assert len(artifacts) == 3
    assert [(call["id"], call["backend"]) for call in calls[-2:]] == [
        (APOLLO_ORIGINAL, "apollo-mlx"), (UNIVERSR, "universr-cpu"),
    ]
    assert (calls[-2]["chunk_seconds"], calls[-2]["overlap_seconds"]) == (10, 4)


def test_native_failure_restarts_the_entire_suno_stage(job, monkeypatch):
    source, samples, calls = job
    samples = np.tile(samples[:, :1], (15, 1))
    sf.write(source, samples, 48_000, subtype="FLOAT")
    scratch = source.parent / "tmp"
    ssd = SSD(source.parent)
    events = []
    ctx = SimpleNamespace(check_cancelled=lambda: None, emit=events.append,
                          run_stage=lambda stage, model_id, profile_id, body: body())
    render = pipeline.Render(catalog.Catalog(ssd), scratch, SimpleNamespace(check=ctx.check_cancelled),
                             events.append, 1, 24_000, ctx)
    native_calls = []

    def native(ctx, *, input_path, output_path, request_options, **kwargs):
        native_calls.append(request_options)
        if len(native_calls) == 2:
            ctx.emit({"event": "warning", "code": "native_fallback", "message": "audio-cli exited with status -6"})
            raise CreativeError("native_fallback", "audio-cli exited with status -6")
        sf.write(output_path, np.ones(480_000, dtype=np.float32), 48_000, subtype="FLOAT")

    monkeypatch.setattr(pipeline, "audio_cpp_bridge", native)
    output = render.predict(MOSSFORMER, source)

    assert native_calls == [None, None]
    assert calls[0]["input"] == str(source) and calls[0]["backend"] == "mossformer-mlx"
    np.testing.assert_array_equal(sf.read(output, dtype="float32", always_2d=True)[0], samples * 0.5)
    assert [event["code"] for event in events if event["event"] == "warning"] == ["native_fallback"]
    progress = [event["progress"] for event in events if event["event"] == "progress"]
    assert progress == sorted(progress)


def test_original_apollo_config_loads_weights_only(tmp_path, monkeypatch):
    torch = pytest.importorskip("torch")
    omegaconf = pytest.importorskip("omegaconf")
    from pymss_core.modules import apollo_mlx
    from pymss_core.modules.look2hear.apollo import Apollo

    monkeypatch.setattr(apollo_mlx, "_roformer", apollo_mlx._roformer)
    model_args = {"sr": 44_100, "win": 20, "feature_dim": 16, "layer": 1}
    stored = Apollo(**model_args).state_dict()
    weights = tmp_path / "pytorch_model.bin"
    torch.save({"state_dict": stored, "model_args": omegaconf.OmegaConf.create(model_args)}, weights)
    config = tmp_path / "apollo.yaml"
    config.write_text(json.dumps({"model": {"_target_": "look2hear.models.apollo.Apollo", **model_args}}))

    recovered = backends.load_model({"id": APOLLO_ORIGINAL, "backend": "apollo-mlx", "sample_rate": 44_100,
                                     "weights": weights, "config": config}, SimpleNamespace(), torch)

    assert not recovered.training
    torch.testing.assert_close(recovered.state_dict()["BN.0.1.weight"], stored["BN.0.1.weight"])


def test_universr_receives_antialiased_fp32_and_the_exact_ode_options():
    t = np.arange(48_000, dtype=np.float32) / 48_000
    source = (0.3 * np.sin(2 * np.pi * 1000 * t) + 0.4 * np.sin(2 * np.pi * 14_000 * t)).astype(np.float32)

    def enhance(samples, **opts):
        assert samples.dtype == np.float32
        assert opts == {"input_sr": 16_000, "target_sr": 48_000, "ode_method": "midpoint",
                        "ode_steps": 4, "guidance_scale": 1.5, "seed": 42}
        reference = 0.3 * np.sin(2 * np.pi * 1000 * np.arange(16_000) / 16_000)
        np.testing.assert_allclose(samples[64:15_936], reference[64:-64], atol=0.002)
        return SimpleNamespace(cpu=lambda: SimpleNamespace(numpy=lambda: np.zeros((1, 48_000 + 1536), np.float32)))

    model = SimpleNamespace(enhance=enhance)
    assert backends.universr_channel(model, source, 16_000).shape == (48_000,)


def test_universr_keeps_near_dual_mono_phase_with_shared_flow_noise():
    original = np.full((48_000, 2), 0.15, dtype=np.float32)
    original[:, 1] = np.nextafter(original[:, 0], np.float32(1))
    counter = 0

    def enhance(low, seed=None, **options):
        nonlocal counter
        counter += 1
        # The upstream model draws independent random high-band excitation
        # unless given a seed. Use a repeatable impulse train to model it.
        noise = np.random.default_rng(counter if seed is None else seed).normal(0, 0.03, (1, len(low) * 2))
        return SimpleNamespace(cpu=lambda: SimpleNamespace(numpy=lambda: noise.astype(np.float32)))

    actual = backends.per_channel(SimpleNamespace(enhance=enhance), original,
                                  lambda model, wave: backends.universr_channel(model, wave, 24_000),
                                  reuse_identical=True)
    assert counter == 2 and np.corrcoef(actual.T)[0, 1] > 0.999


def test_universr_memory_bounded_block_preserves_global_normalization():
    import torch

    from studio_worker.suno_rescue.universr_block import tiled_block

    generator = torch.Generator().manual_seed(5)
    block = torch.nn.Module()
    block.dwconv = torch.nn.Conv2d(4, 4, kernel_size=7, padding=3, groups=4, padding_mode="reflect")
    block.norm = torch.nn.LayerNorm(4)
    block.pwconv1 = torch.nn.Linear(4, 16)
    block.act = torch.nn.GELU()
    block.grn = SimpleNamespace(gamma=torch.ones(1, 1, 1, 16) * 0.3, beta=torch.ones(1, 1, 1, 16) * -0.2)
    block.pwconv2 = torch.nn.Linear(16, 4)
    block.drop_path = torch.nn.Identity()
    signal = torch.randn((1, 4, 9, 23), generator=generator)
    with torch.no_grad():
        activation = block.act(block.pwconv1(block.norm(block.dwconv(signal).permute(0, 2, 3, 1))))
        magnitude = torch.linalg.vector_norm(activation, dim=(1, 2), keepdim=True)
        normalized = magnitude / (magnitude.mean(dim=-1, keepdim=True) + 1e-6)
        expected = signal + block.pwconv2(
            block.grn.gamma * (activation * normalized) + block.grn.beta + activation,
        ).permute(0, 3, 1, 2)
        actual = tiled_block(torch, block, signal, tile_frames=6)
    assert actual.dtype == torch.float32
    torch.testing.assert_close(actual, expected, atol=4e-7, rtol=1e-6)


def test_universr_projects_full_conditioning_without_a_full_spatial_tensor():
    import torch

    from studio_worker.suno_rescue.universr_block import project_conditioning

    generator = torch.Generator().manual_seed(7)
    signal = torch.randn((1, 2, 9, 21), generator=generator)
    condition = torch.randn((1, 5, 21), generator=generator)
    gain = torch.randn((9, 5), generator=generator)
    bias = torch.randn((9, 5), generator=generator)
    conv = torch.nn.Conv2d(7, 3, kernel_size=1)
    with torch.no_grad():
        full = condition.unsqueeze(2) * gain.T[None, :, :, None] + bias.T[None, :, :, None]
        expected = conv(torch.cat((signal, full), dim=1))
        actual = project_conditioning(torch, conv, signal, condition, gain, bias, tile_frames=7)
    torch.testing.assert_close(actual, expected, atol=4e-7, rtol=1e-6)


def test_universr_vector_field_reflect_pads_and_reuses_only_the_current_condition():
    import torch
    from torch.nn import functional as F

    from studio_worker.suno_rescue.universr_block import _bounded_vector_field

    x = torch.rand((1, 2, 9, 21))
    y = torch.rand((1, 5, 4, 21))
    conv = torch.nn.Conv2d(7, 3, 1)
    gain, bias = torch.rand((9, 5)), torch.rand((9, 5))
    encoder = Mock(side_effect=lambda low, *_: low.mean(dim=2))
    net = SimpleNamespace(
        _pad_frames=lambda signal: (F.pad(signal, (0, 3, 0, 0), mode="reflect"), 3),
        sr_to_idx={24: 0}, sr_embedder=lambda _: torch.zeros((1, 2)),
        time_embedder=lambda t: t, sr_projector=lambda x: x, freq_pos_enc=lambda: gain,
        sr_to_lr_bins={24: 4}, conditioning_encoder=encoder,
        uncond_emb=torch.zeros(5), hr_freq_bins=9,
        film_generator=lambda _: torch.cat((gain, bias), dim=-1),
        init_conv=(conv, torch.nn.Identity()), encoders=[], decoders=[],
        midcoder=lambda x, _: x * 0.5, final_conv=torch.nn.Identity(),
    )
    forward = _bounded_vector_field(torch, net)
    with torch.no_grad():
        a = forward(x, 0, y, 24)
        b = forward(x, 1, y, 24)
        uncond = forward(x, 0, None, 24)
        forward(x, 0, y.clone(), 24)
        padded_x = F.pad(x, (0, 3, 0, 0), mode="reflect")
        cond = F.pad(y, (0, 3, 0, 0), mode="reflect").mean(dim=2)
        spatial = cond.unsqueeze(2) * gain.T[None, :, :, None] + bias.T[None, :, :, None]
        expected = conv(torch.cat((padded_x, spatial), dim=1))[..., :21] * 1.5
    assert encoder.call_count == 2
    torch.testing.assert_close(a, expected)
    torch.testing.assert_close(a, b)
    assert not torch.allclose(a, uncond)


def test_dual_mono_apollo_calls_the_same_model_on_each_channel_in_fp32():
    model = object()
    calls = []
    chunk = np.broadcast_to(np.array([0.2, -0.3], np.float32), (64, 2)).copy()

    def predict(instance, channel):
        assert instance is model
        assert channel.shape == (64,)
        assert channel.dtype == np.float32
        calls.append(channel.copy())
        return channel * 2

    result = backends.per_channel(model, chunk, predict)
    np.testing.assert_array_equal(calls, chunk.T)
    np.testing.assert_array_equal(result, chunk * 2)


def test_apollo_attention_tiles_internal_bands_without_changing_the_wave_window():
    from studio_worker.suno_rescue.backends import apollo_attention

    mx = SimpleNamespace(eval=Mock(), concatenate=np.concatenate)
    features = np.linspace(-1, 1, 13 * 4 * 9, dtype=np.float32).reshape((13, 4, 9))
    model = object()
    batches = []

    def predict(module, tile, dtype):
        assert module is model
        assert tile.dtype == dtype == np.float32
        batches.append(len(tile))
        return tile + 0.1

    result = apollo_attention(mx, predict, model, features, np.float32, token_budget=36)
    assert batches == [4, 4, 4, 1]
    np.testing.assert_array_equal(result, features + 0.1)


def test_universr_can_share_one_stochastic_prediction_across_dual_mono():
    chunk = np.full((36, 2), 0.2, dtype=np.float32)
    enhance = Mock(return_value=np.linspace(0.1, 0.2, len(chunk), dtype=np.float32))
    result = backends.per_channel(None, chunk, enhance, reuse_identical=True)
    assert enhance.call_count == 1
    np.testing.assert_array_equal(result[:, 0], result[:, 1])


def test_roformer_keeps_fp32_on_both_sides_of_the_half_precision_network():
    mx = SimpleNamespace(float16=np.float16, float32=np.float32)
    model = SimpleNamespace(set_dtype=Mock())

    def forward(spectrum, *, stem_idx):
        assert spectrum.dtype == np.float16
        assert stem_idx == 0
        return spectrum * 2

    model._forward_model = forward
    backends.roformer_network_precision(mx, model)
    model.set_dtype.assert_called_once_with(np.float16)
    original = np.array([0.25], dtype=np.float32)
    assert model._forward_model(original, stem_idx=0).dtype == np.float32


def test_loaded_roformer_norm_matches_checkpoint_on_silence_quiet_and_loud_frames(monkeypatch):
    mx = pytest.importorskip("mlx.core")
    nn = pytest.importorskip("mlx.nn")
    from mlx.utils import tree_flatten
    from mlx_audio_separator.separator.models.roformer import loader
    from mlx_audio_separator.separator.models.roformer.bs_roformer import BandSplit, L2Norm

    class TinyRoformer(nn.Module):
        def __init__(self):
            super().__init__()
            self.band_split = BandSplit(256, (8, 8), use_grouped=True)
            self.final_norm = L2Norm(256)

        def _forward_model(self, x, stem_idx=None):
            return self.final_norm(x)

    monkeypatch.setenv("MLX_AUDIO_SEPARATOR_ROFORMER_FAST_NORM", "1")
    with mx.stream(mx.cpu):
        model = TinyRoformer()
        weights = np.linspace(.25, 1.5, 256).astype(np.float16)
        model.final_norm.weight = mx.array(weights)
        tensors = dict(tree_flatten(model.parameters()))
        monkeypatch.setattr(backends, "_state_dict", lambda *_: tensors)
        monkeypatch.setattr(loader, "convert_torch_to_mlx_weights", lambda state: state)
        monkeypatch.setattr(loader, "create_bs_roformer_mlx", lambda _: model)
        loaded = backends._mlx_roformer({"weights": "unused"}, mx, None, {})
        values = np.linspace(-1, 1, 256)[None, :] * np.array([[0], [1e-6], [1], [400]])
        x = values.astype(np.float16).astype(np.float32)
        expected = x / np.maximum(np.linalg.norm(x, axis=1, keepdims=True), 1e-12) * 16 * weights
        actual = np.asarray(loaded._forward_model(mx.array(x)))
        np.testing.assert_allclose(actual, expected, rtol=.002, atol=.002)
        assert not loaded.band_split.use_grouped
        band = mx.array(np.full((1, 8), 4, dtype=np.float16))
        np.testing.assert_allclose(np.asarray(loaded.band_split.to_features_0.norm(band)), 1, atol=.001)


def test_pymss_fallback_accepts_sample_major_predictions_and_uses_requested_stem(tmp_path):
    source, target = tmp_path / "source.wav", tmp_path / "out.wav"
    samples = np.full((160, 2), [0.25, -0.5], dtype=np.float32)
    sf.write(source, samples, 44_100, subtype="FLOAT")
    training = SimpleNamespace(instruments=["NoReverb", "Reverb"])

    def separate(block, pbar, stems):
        assert block.shape == (2, 441_000)
        assert not pbar and stems == ["NoReverb"]
        return {"NoReverb": block.T * 0.5}

    model = SimpleNamespace(config=SimpleNamespace(training=training), separate=separate)
    spec = {"backend": "pymss-cpu", "native_stem": "noreverb", "input": source, "output": target,
            "chunk_seconds": 10, "overlap_seconds": 2}
    mx = SimpleNamespace(clear_cache=Mock())
    torch = SimpleNamespace(mps=SimpleNamespace(empty_cache=Mock()))
    backends.render_model(spec, model, mx, torch, Mock())
    np.testing.assert_array_equal(sf.read(target, dtype="float32")[0], samples * 0.5)


@pytest.mark.parametrize("failed", [None, "direct", "chained"])
def test_stage_releases_the_only_model_before_gc_and_both_caches(monkeypatch, failed):
    order = []
    models = []

    class Model:
        pass

    def load(spec, mx, torch):
        model = Model()
        models.append(weakref.ref(model, lambda _: order.append("delete")))
        return model

    def collect():
        assert models[0]() is None
        order.append("gc")

    def fail(_model):
        raise RuntimeError("inference failed")

    def render(_spec, model, *_args):
        if failed:
            try:
                fail(model)
            except RuntimeError as exc:
                if failed == "chained":
                    raise runtime.BackendError("inference failed") from exc
                raise

    mx = SimpleNamespace(clear_cache=lambda: order.append("mlx"))
    torch = SimpleNamespace(no_grad=nullcontext, autocast=lambda *_args, **_kwargs: nullcontext(),
                            mps=SimpleNamespace(empty_cache=lambda: order.append("mps")))
    monkeypatch.setattr(backends, "load_model", load)
    monkeypatch.setattr(backends, "render_model", render)
    monkeypatch.setattr(backends.gc, "collect", collect)
    context = pytest.raises(RuntimeError, match="inference failed") if failed else nullcontext()
    with context:
        backends.execute_stage({"backend": "apollo-mlx"}, mx, torch, Mock())
    assert order == ["delete", "gc", "mlx", "mps"]


@pytest.mark.parametrize("ratio", ["0", "0.0", "-0.2", "nan", "inf", "invalid"])
def test_rejects_unbounded_mps_before_configuring_storage(job, monkeypatch, ratio):
    source, _, calls = job
    monkeypatch.setenv("PYTORCH_MPS_HIGH_WATERMARK_RATIO", ratio)
    with pytest.raises(ValueError, match="PYTORCH_MPS_HIGH_WATERMARK_RATIO"):
        run_suno_rescue({"input": str(source)}, None)
    assert not calls


def test_model_child_clears_caches_at_seven_gb_and_finishes(monkeypatch):
    from studio_worker.release3 import runtime as memory

    mx = pytest.importorskip("mlx.core")
    torch = pytest.importorskip("torch")
    clear_mlx, clear_mps, collect = Mock(), Mock(), Mock()
    mlx_limit, mps_limit = Mock(), Mock()
    monkeypatch.setattr(mx, "set_memory_limit", mlx_limit)
    monkeypatch.setattr(mx, "set_cache_limit", Mock())
    monkeypatch.setattr(mx, "clear_cache", clear_mlx)
    monkeypatch.setattr(torch.mps, "set_per_process_memory_fraction", mps_limit)
    monkeypatch.setattr(torch.mps, "empty_cache", clear_mps)
    monkeypatch.setattr(memory.gc, "collect", collect)
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    current = 6_000_000_000
    own_pid = os.getpid()
    monkeypatch.setattr(memory, "stage_footprint",
                        lambda pid: (current, 9_000_000_000) if pid == own_pid else (200_000_000,) * 2)
    monkeypatch.setattr(runtime, "stage_footprint", memory.stage_footprint)
    events = []
    monkeypatch.setattr(runtime, "protocol_stdout", lambda: nullcontext(events.append))
    monkeypatch.setattr(runtime.signal, "signal", lambda *_: None)
    monkeypatch.setattr(sys, "stdin", io.StringIO('{"backend":"mlx-roformer"}'))

    def render(_spec, _mx, _torch, checkpoint):
        nonlocal current
        checkpoint(1, 2, 1)
        clear_mlx.assert_not_called()
        clear_mps.assert_not_called()
        current = 6_800_000_000
        checkpoint(2, 2, 0)

    monkeypatch.setattr(backends, "execute_stage", render)
    assert runtime.child_main() == 0, events
    assert events[-1] == {"peak_memory_bytes": 9_000_000_000}
    mlx_limit.assert_not_called()
    mps_limit.assert_not_called()
    collect.assert_called_once()
    clear_mlx.assert_called_once()
    clear_mps.assert_called_once()


def test_cpu_torch_allocator_error_is_retryable():
    assert runtime.is_allocation_failure(RuntimeError("DefaultCPUAllocator: can't allocate memory"))


def test_watchdog_stops_a_stage_independently_of_progress(monkeypatch):
    from studio_worker.release3 import runtime as memory

    terminated = threading.Event()
    child = SimpleNamespace(pid=-12, poll=lambda: 0 if terminated.is_set() else None, wait=Mock())
    supervisor = SimpleNamespace(check=Mock(), input_active=lambda: False)
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    monkeypatch.setattr(memory, "stage_footprint", lambda pid: (8_600_000_000,) * 2 if pid == child.pid
                        else (50_000_000, 50_000_000))
    signals = []

    def send(sig):
        signals.append(sig)
        if sig == signal.SIGKILL:
            terminated.set()

    with runtime.watch_stage(child, send, supervisor) as audit:
        assert terminated.wait(1)
    assert isinstance(audit.failure, runtime.MemoryBudgetError)
    assert signals == [signal.SIGKILL]


def test_stage_environment_ignores_ambient_unbounded_mlx_settings(monkeypatch):
    monkeypatch.setenv("MLX_FIXED_CHUNK_SAMPLES", "44100000")
    monkeypatch.setenv("MLX_USE_FAST_SDP", "0")
    monkeypatch.setenv("MLX_AUDIO_SEPARATOR_ROFORMER_COMPILE_FULLGRAPH", "1")
    settings = runtime._environment()
    fixed_chunk = settings.get("MLX_FIXED_CHUNK_SAMPLES")
    assert fixed_chunk is None
    assert settings["MLX_USE_FAST_SDP"] == "1"
    assert settings["MLX_AUDIO_SEPARATOR_ROFORMER_COMPILE_FULLGRAPH"] == "0"


def test_catalog_keeps_public_and_unverified_checkpoint_terms_distinct():
    catalog = json.loads(CATALOG_PATH.read_text())["models"]
    assert set(catalog) == {KARAOKE, DEREVERB, DEEFFECT, APOLLO, APOLLO_ORIGINAL, UNIVERSR, MOSSFORMER}
    assert catalog[DEEFFECT]["license"] == "CC-BY-NC-SA-4.0"
    assert catalog[APOLLO]["license"] == "LicenseRef-Unpublished"
    assert catalog[APOLLO_ORIGINAL]["license"] == "CC-BY-SA-4.0"
    assert catalog[UNIVERSR]["license"] == "CC-BY-4.0"
    assert catalog[MOSSFORMER]["license"] == "Apache-2.0"
    for model in catalog.values():
        assert model["license_source"].startswith("https://")
        for name in ("weights", "config"):
            assert len(bytes.fromhex(model[name]["sha256"])) == 32


def test_cli_keeps_ndjson_in_sync_across_invalid_requests():
    result = subprocess.run(
        [sys.executable, "-B", "-m", "studio_worker.suno_rescue"],
        env={**os.environ, "PYTHONPATH": str(Path(__file__).resolve().parents[1])},
        input='invalid JSON\n{"id":"invalid-source","input":42}\n', text=True,
        capture_output=True, check=True,
    )
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert [(event["id"], event["event"]) for event in events] == [(None, "error"), ("invalid-source", "error")]


def test_subprocess_protocol_redirects_native_stdout_to_stderr():
    script = """
import os
from studio_worker.suno_rescue.runtime import protocol_stdout
with protocol_stdout() as emit:
    os.write(1, b'native library log\\n')
    emit({'event': 'progress', 'progress': 0.5})
"""
    result = subprocess.run(
        [sys.executable, "-B", "-c", script],
        env={**os.environ, "PYTHONPATH": str(Path(__file__).resolve().parents[1])},
        text=True, capture_output=True, check=True,
    )
    assert json.loads(result.stdout) == {"event": "progress", "progress": 0.5}
    assert result.stderr == "native library log\n"
