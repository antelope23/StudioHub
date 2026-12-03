import fcntl
import hashlib
import json
import os
import struct
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import numpy as np
import pytest
import soundfile as sf

from studio_worker import creative_ai
from studio_worker.creative_ai import audio_cpp_bridge as bridge
from studio_worker.creative_ai import sam_audio
from studio_worker.release3 import runtime as memory


class Job:
    def __init__(self, root):
        self.ssd_root = root
        self.work_dir = root / "tmp" / "v3" / "job with spaces"
        self.work_dir.mkdir(parents=True)
        self.events = []
        self.stages = []
        self.active = False

    def emit(self, event):
        self.events.append(event)

    def check_cancelled(self):
        pass

    def run_stage(self, stage, model_id, profile_id, body):
        assert not self.active
        self.stages.append((stage, model_id, profile_id))
        self.active = True
        try:
            return body()
        finally:
            self.active = False


@pytest.fixture
def job(tmp_path):
    return Job(tmp_path / "Volumes" / "Z Slim" / "StudioHub")


def wave(path, *, frames=4800, rate=48_000, channels=1):
    path.parent.mkdir(parents=True, exist_ok=True)
    sf.write(path, np.ones((frames, channels), dtype=np.float32) * 0.1, rate, subtype="FLOAT")
    return path


def request(source, **options):
    return SimpleNamespace(input=source, options=options, commercial_safe_only=False)


def test_mlx_child_keeps_aggressive_caching_and_admits_live_memory_below_the_ceiling(job, monkeypatch):
    from studio_worker.creative_ai import child

    mx = pytest.importorskip("mlx.core")
    cache_limit, memory_limit = Mock(), Mock()
    monkeypatch.setattr(mx, "set_cache_limit", cache_limit)
    monkeypatch.setattr(mx, "set_memory_limit", memory_limit)
    monkeypatch.setattr(mx, "get_peak_memory", lambda: 9_000_000_000)
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    own_pid = os.getpid()
    monkeypatch.setattr(memory, "stage_footprint",
                        lambda pid: (6_000_000_000, 9_000_000_000) if pid == own_pid else (200_000_000,) * 2)
    monkeypatch.setenv("STUDIOHUB_SSD_ROOT", str(job.ssd_root))
    payload = job.work_dir / "stage.json"
    payload.write_text(json.dumps({"scratch": str(job.work_dir)}))
    monkeypatch.setattr(child, "model_assets", lambda *_: job.work_dir)
    infer = Mock()
    monkeypatch.setattr(sam_audio, "infer", infer)

    child.run("sam_separate", "sam-audio-small-fp16", payload, Mock())
    infer.assert_called_once()
    cache_limit.assert_called_once_with(0)
    memory_limit.assert_not_called()


def test_zero_mps_watermark_is_removed_before_child_import(job, monkeypatch):
    from studio_worker.creative_ai.runtime import child_environment

    monkeypatch.setenv("PYTORCH_MPS_HIGH_WATERMARK_RATIO", "0.00")
    monkeypatch.setenv("HF_HOME", "/internal/cache")
    env = child_environment(job.ssd_root)
    assert float(env.get("PYTORCH_MPS_HIGH_WATERMARK_RATIO", "1")) > 0
    assert Path(env["HF_HOME"]).is_relative_to(job.ssd_root)
    assert Path(env["TMPDIR"]).is_relative_to(job.ssd_root)


def test_mlx_launches_the_ssd_venv_symlink_within_the_stage(job, monkeypatch):
    from studio_worker.creative_ai import runtime

    native = job.ssd_root / "python" / "native python"
    native.parent.mkdir()
    native.touch(mode=0o755)
    launcher = job.ssd_root / ".venv" / "bin" / "python"
    launcher.parent.mkdir(parents=True)
    launcher.symlink_to(native)
    monkeypatch.setenv("STUDIOHUB_CREATIVE_PYTHON", str(launcher))

    def run_child(argv, *, cwd, env, ctx, on_line):
        assert job.active
        assert argv[0] == str(launcher)
        assert cwd == job.work_dir
        on_line('{"progress": 0.5}')
        on_line('{"done": true}')

    monkeypatch.setattr(runtime, "run_child", run_child)
    seen = []
    runtime.run_mlx_stage(job, "ace_plan", "acestep-5Hz-lm-0.6B", {"scratch": str(job.work_dir)}, seen.append)
    assert seen == [0.5]
    assert job.stages == [("creative_ai.ace_plan", "acestep-5Hz-lm-0.6B", "ace-step-0.6b-mlx-q4")]


def test_cancelled_child_is_reaped_and_inherits_the_model_lock(job, monkeypatch):
    from studio_worker.creative_ai.runtime import child_environment, run_child

    monkeypatch.setattr(memory, "pressure", lambda: 1)
    live_pid = []

    def check_cancelled():
        if live_pid:
            raise creative_ai.CreativeError("cancelled", "cancelled")

    job.check_cancelled = check_cancelled
    with (job.ssd_root / "tmp" / "studiohub-model.lock").open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        command = [sys.executable, "-B", "-c", """
import os, sys, time
os.fstat(int(sys.argv[1]))
print(os.getpid(), flush=True)
time.sleep(30)
""", str(lock.fileno())]
        with pytest.raises(creative_ai.CreativeError) as raised:
            run_child(command, cwd=job.work_dir, env=child_environment(job.ssd_root), ctx=job,
                      on_line=lambda line: live_pid.append(int(line)))
    assert raised.value.code == "cancelled"
    with pytest.raises(ProcessLookupError):
        os.kill(live_pid[0], 0)


def test_creative_child_reports_a_peak_above_the_ceiling_and_succeeds(job, monkeypatch, capsys):
    from studio_worker.creative_ai.runtime import child_environment, run_child

    worker_pid = os.getpid()
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    monkeypatch.setattr(memory, "stage_footprint",
                        lambda pid: (200_000_000,) * 2 if pid == worker_pid else (6_000_000_000, 9_000_000_000))
    lines = []
    env = {**child_environment(job.ssd_root), "STUDIOHUB_CREATIVE_PROFILE": "1"}
    run_child([sys.executable, "-c", "print('done')"], cwd=job.work_dir, env=env, ctx=job, on_line=lines.append)
    assert lines == ["done"]
    assert "process_peak_bytes=9000000000" in capsys.readouterr().err


def test_native_child_reports_allocator_failure_from_stderr(job, monkeypatch):
    from studio_worker.creative_ai.runtime import child_environment, run_child

    job.request = SimpleNamespace(module="vocal_rescue")
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    with (job.ssd_root / "tmp" / "studiohub-model.lock").open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        job.stage_lock_fds = (lock.fileno(),)
        command = [sys.executable, "-c", "import sys; sys.stderr.write('Metal failed to allocate buffer'); sys.exit(1)"]
        with pytest.raises(creative_ai.CreativeError, match="failed to allocate buffer") as error:
            run_child(command, cwd=job.work_dir, env=child_environment(job.ssd_root), ctx=job,
                      on_line=lambda _: None, native_logs=True)
    assert error.value.code == "memory_budget_exceeded"


@pytest.mark.parametrize("sent_key,expected_key", [
    ("F♯ minor", "F# minor"),
    ("G# harmonic minor", "G# harmonic minor"),
    ("G# dorian", "G# dorian"),
    ("G# phrygian", "G# phrygian"),
    ("G# mixolydian", "G# mixolydian"),
])
def test_ace_routes_dry_hook_metadata_and_waits_for_each_stage(job, monkeypatch, sent_key, expected_key):
    from studio_worker.creative_ai import vocal_to_bgm

    source = wave(job.ssd_root / "Beats" / "dry hook.wav", frames=48_000)
    calls = []

    def child(ctx, stage, model_id, payload, on_progress):
        assert ctx is job
        assert payload["input"] == str(source)
        assert (payload["bpm"], payload["keyscale"], payload["prompt"], payload["lyrics"]) == (
            142, expected_key, "Dark trap", "[Chorus]\nЛети"
        )
        assert f"Key: {expected_key}." in vocal_to_bgm._caption(payload)
        calls.append((stage, model_id))
        on_progress(0.75)
        if stage == "ace_vae_decode":
            wave(Path(payload["output"]), frames=44_100, rate=44_100, channels=2)

    monkeypatch.setattr(vocal_to_bgm, "run_mlx_stage", child)
    artifacts = creative_ai.run(request(
        source, operation="vocal_to_bgm", prompt="Dark trap", bpm=142,
        key=sent_key, lyrics="[Chorus]\nЛети",
    ), job)
    assert [stage for stage, _ in calls] == [
        "ace_plan", "ace_text", "ace_vae_encode", "ace_dit", "ace_vae_decode",
    ]
    assert calls[0][1] == "acestep-5Hz-lm-0.6B"
    assert calls[3][1] == "acestep-v15-turbo"
    assert artifacts[0].role == "background_music"
    assert artifacts[0].path.parent == job.work_dir
    assert sf.info(artifacts[0].path).samplerate == 44_100
    progress = [event["progress"] for event in job.events]
    assert progress == sorted(progress) and all(0 <= value < 1 for value in progress)


@pytest.mark.parametrize("seconds,padded", [(0.5, True), (10, False), (18, False), (18.25, True)])
def test_sam_hann_overlap_and_final_padding(job, seconds, padded):
    rate, overlap = 48_000, 96_000
    source = wave(job.ssd_root / "mix.wav", frames=int(seconds * rate), channels=2)
    seen = []

    def predictor(block):
        assert block.shape == (10 * rate, 2)
        seen.append(block)
        amount = np.float32(len(seen) / 10)
        return np.full_like(block, amount), np.full_like(block, 1 - amount)

    files = [job.work_dir / name for name in ("target.wav", "residual.wav")]
    progress = []
    sam_audio.separate_file(source, *files, predictor, lambda: None, lambda *counts: progress.append(counts))
    target, residual = (sf.read(file, dtype="float32", always_2d=True)[0] for file in files)
    assert target.shape == residual.shape == (int(seconds * rate), 2)
    original, _ = sf.read(source, dtype="float32", always_2d=True)
    np.testing.assert_allclose(target + residual, original, atol=1e-7)
    assert np.all(target[0] == np.float32(0.1))
    assert np.all(target[-1] == np.float32(len(seen) / 10))
    assert progress == [(index + 1, len(seen)) for index in range(len(seen))]
    assert padded == bool(np.all(seen[-1][-1] == 0))
    if len(seen) > 1:
        midpoint = 8 * rate + (overlap - 1) // 2
        assert target[midpoint, 0] == pytest.approx(0.15, abs=1e-5)


def test_sam_overloading_estimates_reconstruct_normalized_stereo_without_clipping(job):
    import soxr

    rate = 48_000
    phase = np.arange(rate, dtype=np.float32) * np.float32(2 * np.pi * 160 / rate)
    original = np.column_stack((0.82 * np.sin(phase), 0.94 * np.cos(phase))).astype(np.float32)
    source = job.ssd_root / "hot-input.wav"
    sf.write(source, original, rate, subtype="FLOAT")
    target_path, residual_path = [job.work_dir / name for name in ("target.wav", "residual.wav")]
    def predictor(block):
        return -1.5 * block, np.zeros_like(block)

    sam_audio.separate_file(source, target_path, residual_path, predictor, lambda: None, lambda *_: None)
    target, residual = [sf.read(p, dtype="float32", always_2d=True)[0] for p in (target_path, residual_path)]
    np.testing.assert_allclose(target + residual, original, atol=1e-7)
    for stem in (target, residual):
        assert np.max(np.abs(stem)) < 1
        assert np.max(np.abs(soxr.resample(stem, rate, 4 * rate))) < 1


def test_sam_remove_prompts_returns_both_wavs_and_picks_residual(job, monkeypatch):
    source = wave(job.ssd_root / "mix.wav")
    stages = []

    def child(ctx, stage, model_id, payload, notify):
        stages.append((stage, model_id, payload["description"]))
        if stage == "sam_separate":
            for key in ("target", "residual"):
                wave(Path(payload[key]))
        notify(0.8)

    monkeypatch.setattr(sam_audio, "run_mlx_stage", child)
    artifacts = creative_ai.run(request(source, operation="sam_audio", prompt="убери щелчок метронома"), job)
    assert stages == [
        ("sam_text", "sam-t5-base", "metronome click"),
        ("sam_separate", "sam-audio-small-fp16", "metronome click"),
    ]
    assert [(item.role, item.path.name) for item in artifacts] == [
        ("separated_audio", "residual.wav"), ("target_audio", "target.wav"),
    ]
    safe_request = request(source, operation="sam_audio", prompt="808 bass")
    safe_request.commercial_safe_only = True
    with pytest.raises(creative_ai.CreativeError) as raised:
        creative_ai.run(safe_request, job)
    assert raised.value.code == "license_tier_blocked"


def test_sam_drops_partial_output_on_memory_budget_exceeded(job, monkeypatch):
    source = wave(job.ssd_root / "mix.wav")

    def child(ctx, stage, model_id, payload, notify):
        if stage == "sam_separate":
            wave(Path(payload["target"]))
            raise creative_ai.CreativeError("memory_budget_exceeded", "memory budget exceeded")

    monkeypatch.setattr(sam_audio, "run_mlx_stage", child)
    with pytest.raises(creative_ai.CreativeError) as raised:
        creative_ai.run(request(source, operation="sam_audio", prompt="808"), job)
    assert raised.value.code == "memory_budget_exceeded"
    assert list(job.work_dir.iterdir()) == []


def test_streaming_resample_keeps_exact_length_and_channels(job):
    from studio_worker.creative_ai.audio import resample_file

    source = wave(job.ssd_root / "source.wav", frames=70_001, rate=44_100, channels=2)
    output = job.work_dir / "resampled.wav"
    resample_file(source, output, 48_000, lambda: None)
    info = sf.info(output)
    assert (info.samplerate, info.channels, info.frames) == (48_000, 2, round(70_001 * 48_000 / 44_100))


def test_audio_cpp_missing_binary_or_model_is_fallback(job):
    source = wave(job.ssd_root / "source.wav")
    for installed in (False, True):
        if installed:
            binary = job.ssd_root / "bin" / "audio-cli"
            binary.parent.mkdir()
            binary.touch(mode=0o755)
        with pytest.raises(creative_ai.CreativeError) as raised:
            bridge.audio_cpp_bridge(job, operation="restore", model_id="apollo", input_path=source,
                                   output_path=job.work_dir / "restored.wav")
        assert raised.value.code == "unsupported_backend"
    assert not job.stages
    assert [event["code"] for event in job.events] == ["unsupported_backend", "unsupported_backend"]


@pytest.mark.parametrize(("script", "stale_weights", "message"), [
    pytest.param("#!/bin/sh\nexit 7\n", False, "status 7", id="exit-7"),
    pytest.param('#!/bin/sh\nulimit -c 0\nkill -ABRT "$$"\n', False, "status -6", id="sigabrt"),
    pytest.param("#!/bin/sh\nexit 0\n", False, "Invalid float WAV", id="missing-output"),
    pytest.param("#!/bin/sh\nexit 0\n", True, "SHA-256 mismatch", id="stale-gguf"),
    pytest.param("not executable code", False, "could not start", id="bad-executable"),
    pytest.param("#!/missing/audio-cli-interpreter\n", False, "could not start", id="missing-interpreter"),
])
def test_audio_cpp_failed_render_warns_once_and_leaves_no_output(job, monkeypatch, script, stale_weights, message):
    source = wave(job.ssd_root / "source.wav", rate=44_100)
    binary = job.ssd_root / "bin" / "audio-cli"
    binary.parent.mkdir()
    binary.write_text(script)
    binary.chmod(0o755)
    model = job.ssd_root / "models" / "gguf" / "apollo"
    model.mkdir(parents=True)
    gguf = b"GGUF" + b"\x03\x00\x00\x00"
    (model / "model.gguf").write_bytes(gguf + b"stale" if stale_weights else gguf)
    catalog = bridge.read_catalog()
    catalog["models"]["apollo"]["weights"] = {"apollo.gguf": hashlib.sha256(gguf).hexdigest()}
    monkeypatch.setattr(bridge, "read_catalog", lambda: catalog)
    monkeypatch.setattr(memory, "pressure", lambda: 1)

    with pytest.raises(creative_ai.CreativeError, match=message) as raised:
        bridge.audio_cpp_bridge(job, operation="restore", model_id="apollo", input_path=source,
                                output_path=job.work_dir / "restored.wav")

    assert raised.value.code == "native_fallback"
    warnings = [event for event in job.events if event["event"] == "warning"]
    assert len(warnings) == 1 and warnings[0]["code"] == "native_fallback"
    assert message in warnings[0]["message"]
    assert not list(job.work_dir.iterdir())


def test_audio_cpp_passes_argv_and_translates_trace_in_registered_stage(job, monkeypatch):
    source = wave(job.ssd_root / "Beats" / "source with spaces.wav", rate=44_100)
    binary = job.ssd_root / "bin" / "audio-cli"
    binary.parent.mkdir()
    binary.touch(mode=0o755)
    model = job.ssd_root / "models" / "gguf" / "apollo"
    model.mkdir(parents=True)
    gguf = b"GGUF" + b"\x03\x00\x00\x00"
    (model / "model.gguf").write_bytes(gguf)
    catalog = bridge.read_catalog()
    catalog["models"]["apollo"]["weights"] = {"apollo.gguf": hashlib.sha256(gguf).hexdigest()}
    monkeypatch.setattr(bridge, "read_catalog", lambda: catalog)
    output = job.work_dir / "restored with spaces.wav"

    def run_child(argv, *, cwd, env, ctx, on_line, native_logs):
        assert job.active and ctx is job
        assert native_logs
        assert cwd.is_relative_to(job.work_dir)
        assert argv[:13] == [
            str(binary), "--task", "s2s", "--family", "apollo", "--model", str(model),
            "--backend", "metal", "--audio", str(source), "--out", argv[12],
        ]
        assert argv[13:15] == ["--out-format", "float32"]
        assert Path(argv[12]).is_relative_to(job.work_dir) and Path(argv[12]) != output
        assert env["STUDIOHUB_SSD_ROOT"] == str(job.ssd_root)
        on_line("[TRACE ts=13:12:13.000] runtime.load.phase load")
        on_line("[TRACE ts=13:12:14.000] apollo.weights.upload_progress 0.712")
        on_line("[TRACE ts=13:12:14.100] apollo.weights.upload_progress 0.2")
        on_line("[TRACE ts=13:12:15.000] runtime.load.phase loaded")
        wave(Path(argv[12]), rate=44_100)

    monkeypatch.setattr(bridge, "run_child", run_child)
    assert bridge.audio_cpp_bridge(job, operation="restore", model_id="apollo", input_path=source,
                                   output_path=output) == output
    assert output.is_file()
    assert job.stages == [("vocal_rescue.audio_cpp", "apollo", "audio-cpp-apollo-metal")]
    assert len(job.events) >= 4
    assert [item["progress"] for item in job.events] == sorted(item["progress"] for item in job.events)
    assert all(item["event"] == "progress" and item["progress"] < 1 for item in job.events)


def test_symlink_work_path_is_rejected(job, tmp_path):
    source = wave(job.ssd_root / "source.wav")
    escape = tmp_path / "outside"
    escape.mkdir()
    job.work_dir = job.work_dir / "escape"
    job.work_dir.symlink_to(escape, target_is_directory=True)
    with pytest.raises(creative_ai.CreativeError) as raised:
        creative_ai.run(request(source, operation="sam_audio", prompt="808"), job)
    assert raised.value.code == "ssd_unavailable"


def test_universr_native_bridge_preserves_frame_grid_after_istft(job, monkeypatch):
    source = job.work_dir / "source.wav"
    sf.write(source, np.zeros(240_000, np.float32), 24_000, subtype="FLOAT")
    binary = job.ssd_root / "bin" / "audio-cli"
    binary.parent.mkdir()
    binary.touch(mode=0o755)
    directory = job.ssd_root / "models" / "gguf" / "universr"
    directory.mkdir(parents=True)
    gguf = b"GGUF" + b"\x03\x00\x00\x00"
    (directory / "model.gguf").write_bytes(gguf)
    catalog = bridge.read_catalog()
    catalog["models"]["universr"]["weights"] = {"universr.gguf": hashlib.sha256(gguf).hexdigest()}
    monkeypatch.setattr(bridge, "read_catalog", lambda: catalog)
    samples = np.linspace(-0.2, 0.2, 479_744, dtype="<f4")

    def native(argv, **_):
        cli_output = Path(argv[argv.index("--out") + 1])
        # Match the CLI's float WAV format, including its 18-byte fmt chunk.
        fmt = struct.pack("<4sIHHIIHHH", b"fmt ", 18, 3, 1, 48_000, 48_000 * 4, 4, 32, 0)
        fact = struct.pack("<4sII", b"fact", 4, len(samples))
        data = struct.pack("<4sI", b"data", samples.nbytes)
        size = 4 + len(fmt) + len(fact) + len(data) + samples.nbytes
        cli_output.write_bytes(struct.pack("<4sI4s", b"RIFF", size, b"WAVE") + fmt + fact + data + samples.tobytes())

    monkeypatch.setattr(bridge, "run_child", native)
    rendered = bridge.audio_cpp_bridge(job, operation="super_resolution", model_id="universr",
                                       input_path=source, output_path=job.work_dir / "enhanced.wav")
    audio, rate = sf.read(rendered, dtype="float32")
    assert rate == 48_000 and len(audio) == 480_000
    np.testing.assert_array_equal(audio[:len(samples)], samples)
    np.testing.assert_array_equal(audio[len(samples):], np.zeros(256, dtype=np.float32))


def test_catalog_records_revisions_and_weight_licenses():
    path = Path(__file__).resolve().parents[1] / "presets" / "models_creative.json"
    catalog = json.loads(path.read_text())
    assert catalog["schema_version"] == 1
    assert catalog["models"]["sam-audio-small-fp16"]["license_tier"] == "personal_research_only"
    assert set(catalog["audio_cpp"]["families"]) == {"soulx_singer", "seed_vc", "apollo", "universr", "mossformer2"}
    for entry in catalog["models"].values():
        assert entry["license"] and entry["license_source"]
        assert len(entry["revision"]) == 40
        assert all(len(checksum) == 64 for checksum in entry["weights"].values())


def test_supervising_creative_stage_clears_resident_accelerators_at_soft_limit(job, monkeypatch):
    from studio_worker.creative_ai.runtime import child_environment, run_child

    gc_calls, mlx_clear, mps_clear = Mock(), Mock(), Mock()
    monkeypatch.setitem(sys.modules, "mlx.core", SimpleNamespace(clear_cache=mlx_clear))
    monkeypatch.setitem(sys.modules, "torch.mps", SimpleNamespace(is_available=lambda: True, empty_cache=mps_clear))
    monkeypatch.setattr(memory.gc, "collect", gc_calls)
    monkeypatch.setattr(memory, "physical_bytes", lambda: memory.MODEL_MEMORY_TARGET)
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    run_child([sys.executable, "-c", "pass"], cwd=job.work_dir, env=child_environment(job.ssd_root),
              ctx=job, on_line=lambda _: None)
    gc_calls.assert_called()
    mlx_clear.assert_called()
    mps_clear.assert_called()
