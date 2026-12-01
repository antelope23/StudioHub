import fcntl
import io
import json
import threading
from pathlib import Path
from types import SimpleNamespace
from uuid import UUID

import numpy as np
import pytest
import soundfile as sf

from studio_worker import worker
from studio_worker.storage import SSD


@pytest.fixture
def take(tmp_path):
    source = tmp_path / "recorded lead.wav"
    sf.write(source, np.linspace(-.25, .25, 2304, dtype=np.float32), 48_000, subtype="FLOAT")
    return SSD(tmp_path), source


def request(source, module, options=None, **fields):
    return {"id": "client/chosen id", "action": "v3", "module": module, "input": str(source),
            "options": options or {}, **fields}


def serve(ssd, *messages):
    output = io.StringIO()
    worker.serve([json.dumps(message) for message in messages], output, ssd)
    return [json.loads(line) for line in output.getvalue().splitlines()]


@pytest.mark.parametrize("module", ["vocal_align", "auto_aligner"])
def test_alignment_publishes_on_uuid_path_with_echoed_envelope(take, module):
    ssd, source = take
    events = serve(ssd, request(source, module, {"reference": str(source), "tightness": 0}))
    assert all((e["id"], e["action"], e["module"]) == ("client/chosen id", "v3", module) for e in events)
    assert [event["event"] for event in events if event["event"] in {"result", "error"}] == ["result"]
    progress = [event for event in events if event["event"] == "progress"]
    assert all(event["stage"].startswith(f"{module}.") for event in progress)
    assert [e["progress"] for e in progress] == sorted(e["progress"] for e in progress)
    result = events[-1]
    destination = Path(result["output_dir"])
    assert destination.parent == ssd.root / "outputs/v3"
    assert str(UUID(destination.name)) == destination.name
    wav, mapping = result["artifacts"]
    assert [wav["role"], mapping["role"]] == ["aligned_vocal", "warp_map"]
    assert all(Path(item["path"]).parent == destination for item in result["artifacts"])
    assert sf.info(wav["path"]).frames == 2304
    assert sf.info(wav["path"]).subtype == "FLOAT"
    assert not list((ssd.root / "tmp/v3").iterdir())


def test_matcher_decodes_a_compressed_remake_reference_on_the_ssd(take, monkeypatch):
    from studio_worker.mix_matcher import job
    from studio_worker.mix_matcher.budget import MatcherError

    ssd, source = take
    reference = source.with_suffix(".flac")
    sf.write(reference, np.linspace(-.1, .1, 2304, dtype=np.float32), 48_000)

    def inspect_reference(dry, decoded, _, **kwargs):
        assert dry == source.resolve() and kwargs["scope"] == "mix"
        assert Path(decoded).is_relative_to(ssd.root / "tmp/v3")
        assert (sf.info(decoded).format, sf.info(decoded).samplerate, sf.info(decoded).channels) == ("WAV", 48_000, 1)
        np.testing.assert_allclose(sf.read(decoded)[0], sf.read(reference)[0])
        raise MatcherError("fixture", "Decoded reference received")

    monkeypatch.setattr(job, "match_wavs", inspect_reference)
    result, = serve(ssd, request(source, "mix_matcher", {"scope": "mix", "reference": str(reference)}))
    assert result["code"] == "fixture"
    assert not list((ssd.root / "tmp/v3").iterdir())


@pytest.mark.parametrize("module", ["suno_rescue", "vocal_rescue", "voice_lab", "mix_matcher", "creative_ai", "pitch_editor"])
def test_each_route_reports_its_validation_error(take, module):
    ssd, source = take
    options = {"mode": "unrecognized"} if module in {"suno_rescue", "vocal_rescue"} else {}
    error, = serve(ssd, request(source, module, options))
    assert (error["event"], error["code"], error["module"], error["action"]) == ("error", "invalid_request", module, "v3")


def test_malformed_artifact_rolls_back_other_artifacts(take, monkeypatch):
    from studio_worker import voice_lab

    ssd, source = take

    def pending(_request, ctx):
        good = ctx.work_dir / "valid.wav"
        good.write_bytes(source.read_bytes())
        unusable = ctx.work_dir / "broken.json"
        unusable.write_text("{broken")
        return [SimpleNamespace(role="voice_mix", path=good, media_type="audio/wav"),
                SimpleNamespace(role="voice_layout", path=unusable, media_type="application/json")]

    monkeypatch.setattr(voice_lab, "run", pending)
    assert serve(ssd, request(source, "voice_lab"))[-1]["code"] == "stage_failed"
    assert not list((ssd.root / "outputs/v3").iterdir())
    assert not list((ssd.root / "tmp/v3").iterdir())


def test_v3_keeps_temp_cleanup_locked_outside_model_stages(take, monkeypatch):
    from studio_worker import voice_lab

    ssd, source = take
    lock_path = ssd.root / ".studiohub-temp.lock"

    def render(_request, ctx):
        with lock_path.open("ab") as cleanup, pytest.raises(BlockingIOError):
            fcntl.flock(cleanup, fcntl.LOCK_EX | fcntl.LOCK_NB)
        artifact = ctx.work_dir / "output.json"
        artifact.write_text("{}")
        return [SimpleNamespace(role="test", path=artifact, media_type="application/json")]

    monkeypatch.setattr(voice_lab, "run", render)
    assert serve(ssd, request(source, "voice_lab"))[-1]["event"] == "result"
    with lock_path.open("ab") as cleanup:
        fcntl.flock(cleanup, fcntl.LOCK_EX | fcntl.LOCK_NB)


def test_stage_rechecks_license_and_locks_out_legacy_inference(take, monkeypatch):
    from studio_worker import creative_ai

    ssd, source = take

    def attempted(request, ctx):
        def model():
            for path in (".studiohub-inference.lock", "tmp/studiohub-model.lock"):
                with (ssd.root / path).open("ab") as lock, pytest.raises(BlockingIOError):
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            assert len(ctx.stage_lock_fds) == 2
            raise RuntimeError("finished stage inspection")

        ctx.run_stage("sam_separate", "sam-audio-small-fp16", "sam-audio-small-mlx-fp16-10s", model)

    monkeypatch.setattr(creative_ai, "run", attempted)
    allowed, = serve(ssd, request(source, "creative_ai"))
    assert (allowed["code"], allowed["message"]) == ("stage_failed", "finished stage inspection")
    denied, = serve(ssd, request(source, "creative_ai", commercial_safe_only=True))
    assert denied["code"] == "license_tier_blocked"


def test_cancelled_stage_releases_wait_for_legacy_job(take, monkeypatch):
    from studio_worker import creative_ai
    from studio_worker.release3.runtime import Cancellation

    ssd, source = take
    waiting = threading.Event()
    cancellation = Cancellation()

    def attempted(_request, ctx):
        waiting.set()
        ctx.run_stage("sam_separate", "sam-audio-small-fp16", "sam-audio-small-mlx-fp16-10s",
                      lambda: pytest.fail("A stage ran while the legacy job held the lock."))

    monkeypatch.setattr(creative_ai, "run", attempted)
    output = io.StringIO()
    requests = [json.dumps(request(source, "creative_ai"))]
    with ssd.inference_lock():
        server = threading.Thread(target=worker.serve, args=(requests, output, ssd, cancellation))
        server.start()
        assert waiting.wait(timeout=3)
        cancellation.terminate(None, None)
        server.join(timeout=3)
        assert not server.is_alive(), "Cancelled Worker stayed blocked on a legacy stage."
    assert [json.loads(line)["code"] for line in output.getvalue().splitlines()] == ["cancelled"]
    assert not list((ssd.root / "outputs/v3").iterdir())


def test_stage_allows_model_loading_below_the_physical_ceiling(take, monkeypatch):
    from studio_worker import creative_ai
    from studio_worker.release3.contracts import V3Artifact
    from studio_worker.release3 import runtime

    ssd, source = take
    monkeypatch.setattr(runtime, "pressure", lambda: 2)
    monkeypatch.setattr(runtime, "physical_bytes", lambda: 6_800_000_000)

    def attempted(_request, ctx):
        def loaded():
            path = ctx.work_dir / "stage.json"
            path.write_text("{}")
            return (V3Artifact("model_result", path, "application/json"),)

        return ctx.run_stage("sam_separate", "sam-audio-small-fp16", "sam-audio-small-mlx-fp16-10s", loaded)

    monkeypatch.setattr(creative_ai, "run", attempted)
    result, = serve(ssd, request(source, "creative_ai"))
    assert result["event"] == "result", result
    assert Path(result["artifacts"][0]["path"]).is_file()


def test_watchdog_requires_continuous_samples_above_the_ceiling(monkeypatch):
    from studio_worker.release3.contracts import V3Error
    from studio_worker.release3 import runtime

    now = 10.0
    current = 8_500_000_001
    monkeypatch.setattr(runtime, "pressure", lambda: 2)
    monkeypatch.setattr(runtime, "monotonic", lambda: now)
    monkeypatch.setattr(runtime, "physical_bytes", lambda: current)
    monkeypatch.setattr(runtime.gc, "collect", lambda: None)
    guard = runtime.StageMemory(V3Error)
    guard.check()
    now += .20
    guard.check()

    current = 8_500_000_000
    now += .20
    guard.check()
    current += 1
    now += .20
    guard.check()
    now += 1.00
    guard.check()
    now += .16
    guard.check()
    now += .16
    with pytest.raises(V3Error, match="8,500,000,000-byte physical memory ceiling") as error:
        guard.check()
    assert error.value.code == "memory_budget_exceeded"


@pytest.mark.parametrize("source_rate", [44_100, 48_000])
def test_rescue_preserves_delivery_grid_across_native_preferred_stages(take, monkeypatch, source_rate):
    from studio_worker.suno_rescue import pipeline

    ssd, source = take
    frames = 10 * source_rate + 721
    samples = np.random.default_rng(36).normal(0, .02, frames).astype(np.float32)
    sf.write(source, samples, source_rate, subtype="FLOAT")
    called = []

    def bridge(_ctx, *, model_id, input_path, output_path, **_):
        audio, rate = sf.read(input_path, dtype="float32")
        called.append((model_id, rate, len(audio)))
        sf.write(output_path, np.repeat(audio, 48_000 // rate), 48_000, subtype="FLOAT")

    monkeypatch.setattr(pipeline, "audio_cpp_bridge", bridge)
    monkeypatch.setattr(pipeline.Catalog, "materialize", lambda *_a, **_k: pytest.fail("Used Python weights before Metal."))
    options = {"mode": "dry_rap", "input_sr": 16_000, "universr": True}
    events = serve(ssd, request(source, "suno_rescue", options, commercial_safe_only=True))
    assert events[-1]["event"] == "result", events
    rescued, = events[-1]["artifacts"]
    assert rescued["role"] == "rescued_vocal"
    info = sf.info(rescued["path"])
    assert (info.samplerate, info.frames, info.channels, info.subtype) == (
        48_000, round(frames * 48_000 / source_rate), 1, "FLOAT",
    )
    assert called == [("mossformer2", 48_000, 480_000)] * 2 + [("universr", 16_000, 160_000)] * 2


def test_hq_bounce_feeds_staged_pitch_to_voice_lab_then_warps_output(take, monkeypatch):
    from studio_worker.voice_lab.pipeline import RenderStages
    from studio_worker.voice_lab.stages import Runtime

    ssd, source = take
    pitch = ssd.root / "pitch-curve.json"
    f0 = ssd.root / "edited-f0.json"
    warp = ssd.root / "warp-map.json"
    pitch.write_text(json.dumps([{"src_sec": 0, "semitones": 5}]))
    f0.write_text(json.dumps({"timestamps": [0, .02, .04], "pitch_hz": [200, 220, 240], "confidence": [.9, 1, .9]}))
    warp.write_text(json.dumps([{"src_sec": 0, "dst_sec": 0, "kind": "vowel"},
                                {"src_sec": 2304 / 48000, "dst_sec": .055, "kind": "vowel"}]))

    def synthesize(_self, voice, samples, condition, references, *_args, **_kw):
        assert voice.model.id == "soulx-singer-svc"
        assert condition[[0, 2, 4]].tolist() == [200, 220, 240]
        np.testing.assert_allclose(np.load(references["reference_f0"])[[0, 2, 4]], np.array([200, 220, 240]) / 2**(5/12))
        return samples

    monkeypatch.setattr(RenderStages, "convert", synthesize)
    monkeypatch.setattr(Runtime, "optional_executable", lambda *_: None)
    options = {"pitch_curve": str(pitch), "modified_f0": str(f0), "warp_map": str(warp)}
    terminal = serve(ssd, request(source, "pitch_editor", options))[-1]
    assert terminal["event"] == "result", terminal
    bounced, = terminal["artifacts"]
    assert bounced["role"] == "pitch_bounce"
    assert sf.info(bounced["path"]).frames == 2640


def test_invalid_v3_input_keeps_envelope_and_next_legacy_request_still_works(take):
    ssd, source = take
    bad, good = serve(ssd, request(source, "mix_matcher", commercial_safe_only="true"),
                      {"id": "legacy", "action": "inspect", "input": str(source)})
    assert (bad["action"], bad["module"], bad["event"], bad["code"]) == ("v3", "mix_matcher", "error", "invalid_request")
    assert good["id"] == "legacy" and good["event"] == "result" and "action" not in good
