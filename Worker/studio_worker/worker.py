"""Serve Stem Studio, Vocal & Mix Lab and DAW Remake requests as NDJSON."""

import json
import os
import signal
import subprocess
import sys
import tempfile
import traceback
from contextlib import suppress
from pathlib import Path
from uuid import uuid4

from .audio import combine, prepare_audio
from .inference import Quality
from .models import ModelCatalog
from .post_fx import POST_FX_MODELS, VOCAL_POST_FX_PRESETS, apply_post_fx
from .presets import (
    INSTRUMENTAL_PRESETS, INVERT_CLEAN_PRESETS, PHASE_FIX_PRESETS, PRESETS, average, publish_drum_kit, render_preset,
)
from .restoration import probe_source, restore_mix
from .storage import SSD, inference_lock_fds


WORKER_ROOT = Path(__file__).resolve().parents[1]


def run_child(command, directory, payload=None, on_chunk=None):
    env = {**os.environ, "PYTHONPATH": str(WORKER_ROOT)}
    # The application supervises the entire group, including model children.
    own_group = env.get("STUDIOHUB_SUPERVISED_WORKER") != "1"
    with subprocess.Popen(
        command, cwd=directory, env=env, text=True, start_new_session=own_group,
        stdin=subprocess.PIPE if payload is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE if on_chunk is not None else sys.stderr, stderr=sys.stderr,
        pass_fds=inference_lock_fds(),
    ) as process:
        try:
            if on_chunk is None:
                process.communicate(payload)
            else:
                with process.stdin as request:
                    request.write(payload)
                for line in process.stdout:
                    on_chunk(*json.loads(line))
                process.wait()
        except BaseException:
            send_signal = os.killpg if own_group else os.kill
            with suppress(ProcessLookupError):
                send_signal(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                with suppress(ProcessLookupError):
                    send_signal(process.pid, signal.SIGKILL)
                process.wait()
            raise
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, command)


def run_model(catalog, model_id, source, directory, stems, quality, *, on_download=None, on_chunk=None):
    local = catalog.materialize(catalog.resolve(model_id), on_download)
    job = {
        "id": local.model.id, "backend": local.model.backend, "architecture": local.model.architecture,
        "weights": str(local.inference_weights), "config": str(local.config),
        "input": str(source), "output": str(directory), "stems": stems,
        "quality": quality.mode, "tta": quality.tta, "preview": quality.overlap == 2,
    }
    try:
        run_child([sys.executable, "-B", "-m", "studio_worker.inference"], directory, json.dumps(job), on_chunk)
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(f"{local.model.name} exited with status {exc.returncode}. See stderr.") from exc
    results = {file.stem: file for file in directory.glob("*.wav")}
    if not results or (stems and not set(stems).issubset(results)):
        raise RuntimeError(f"{local.model.name} did not write the requested WAV stems.")
    return results


def _models(request, field, defaults):
    models = request.get(field)
    if models is None:
        return defaults
    if not isinstance(models, list) or not models or any(not isinstance(m, str) or not m for m in models):
        raise ValueError(f"{field} must be a nonempty list of model IDs.")
    return models


def _boolean(request, field, default=False):
    value = request.get(field, default)
    if type(value) is not bool:
        raise ValueError(f"{field} must be a boolean.")
    return value


def _apollo_mode(request, preset):
    if "apollo" in request:
        mode = request["apollo"]
        if mode not in ("off", "auto", "on"):
            raise ValueError("apollo must be off, auto or on.")
        return mode
    # Honor the old boolean before applying the default for named presets.
    if "restore" in request or preset is None:
        return "auto" if _boolean(request, "restore") else "off"
    return "auto"


def _download_reporter(emit, model_id, model_name):
    def report(downloaded, total, speed, eta):
        emit({"event": "download_progress", "model_id": model_id, "model_name": model_name,
              "downloaded_bytes": downloaded, "total_bytes": total, "speed_bps": speed, "eta_sec": eta})
    return report


class Render:
    def __init__(self, catalog, scratch, quality, emit):
        self.catalog = catalog
        self.scratch = scratch
        self.quality = quality
        self.emit = emit

    def predict(self, stage, span, source, models, *, effect=None):
        runs = []
        start, end = span
        width = (end - start) / len(models)
        for index, (model_id, stems) in enumerate(models):
            model = self.catalog.resolve(model_id)
            info = {"stage": stage, "model": model_id, "model_name": model.name,
                    "completed_models": index, "total_models": len(models)}
            if effect is not None:
                info["effect"] = effect
            position = start + index * width
            self.emit({"event": "progress", **info, "progress": position})

            def chunk(completed, total, eta):
                self.emit({"event": "progress", **info, "progress": position + width * (completed / total),
                           "completed_chunks": completed, "total_chunks": total, "eta_sec": eta})

            directory = Path(tempfile.mkdtemp(prefix=f"{effect or stage}-", dir=self.scratch))
            download = _download_reporter(self.emit, model.id, model.name)
            runs.append(run_model(self.catalog, model_id, source, directory, stems, self.quality,
                                  on_download=download, on_chunk=chunk))
        return runs

    def phase_fix(self, stage, span, source, models, destination):
        from .phase_swapper import swap_phase

        start, end = span
        synthesis_start = start + 0.95 * (end - start)
        fullness, reference = self.predict(stage, (start, synthesis_start), source, models)
        (fullness_stem,), (reference_stem,) = (stems for _, stems in models)
        self.emit({"event": "progress", "stage": stage, "effect": "phase_fix", "progress": synthesis_start})
        return swap_phase(fullness[fullness_stem], reference[reference_stem], destination)


def _legacy_stems(request, render, mix, output, sw, keep):
    balanced = render.quality.mode == "balanced"
    vocal_models = _models(request, "vocal_models", (sw,) if balanced else (sw, "hyperace-v2-voc"))
    drum_models = _models(request, "drum_models", (sw,) if balanced else (sw, "scnet-xl-ihf"))
    vocals = average([run["vocals"] for run in render.predict(
        "vocals", (0.15, 0.4), mix, [(model, ("vocals",)) for model in vocal_models],
    )], output / "vocals.wav")
    residuals = output if keep else render.scratch
    vocal_free = combine([(mix, 1), (vocals, -1)], residuals / "vocal_free.wav")
    drums = average([run["drums"] for run in render.predict(
        "drums", (0.4, 0.65), vocal_free, [(model, ("drums",)) for model in drum_models],
    )], output / "drums.wav")
    drum_free = combine([(vocal_free, 1), (drums, -1)], residuals / "drum_free.wav")
    instruments = ("bass", "guitar", "piano")
    remaining, = render.predict("remaining", (0.65, 0.82), drum_free, ((sw, instruments),))
    stems = {"vocals": vocals, "drums": drums}
    stems.update({stem: path.rename(output / path.name) for stem, path in remaining.items()})
    stems["other"] = combine([(drum_free, 1), *((stems[stem], -1) for stem in instruments)], output / "other.wav")
    if keep:
        stems.update(vocal_free=vocal_free, drum_free=drum_free)
    return stems, drums


def _destination(ssd, requested, track, preset):
    if requested is not None:
        path = ssd.path(requested)
        if path.exists() and (not path.is_dir() or any(path.iterdir())):
            raise ValueError(f"Output directory must be empty: {path}")
        return path
    # Keep room for the preset and collision suffix within a 255-byte filename.
    name = track.encode("utf-8")[:180].decode("utf-8", errors="ignore")
    base = f"{name} [{PRESETS[preset] if preset is not None else 'Separation'}]"
    parent = ssd.path("outputs")
    path = parent / base
    suffix = 2
    while path.exists() or path.is_symlink():
        path = parent / f"{base} ({suffix})"
        suffix += 1
    return ssd.path(path)


def run_job(request, ssd, emit, *, check_cancelled=lambda: None, supervise_v3=False, on_remake_result=None):
    if isinstance(request, dict) and request.get("action") == "v3":
        from .release3.router import run_job as run_v3_job

        return run_v3_job(request, ssd, emit, check_cancelled, supervise_disk=supervise_v3,
                          on_remake_result=on_remake_result)
    if not isinstance(request, dict) or not isinstance(request.get("input"), str) or not request["input"]:
        raise ValueError("Request must include an input audio path.")
    track = Path(request["input"]).expanduser()
    source = track.resolve(strict=True)
    if not source.is_file():
        raise ValueError(f"Input is not an audio file: {source}")
    action = request.get("action", "separate")
    if action == "inspect":
        return {"source": probe_source(source).as_dict()}
    if action != "separate":
        raise ValueError("action must be inspect or separate.")
    preset = request.get("preset")
    if preset is not None and (not isinstance(preset, str) or preset not in PRESETS):
        raise ValueError(f"Unknown Stem Studio preset: {preset!r}")
    legacy = preset is None
    midi_only = preset == "drum-to-midi-only"
    pro = preset == "pro-beat-drum-kit-10-stem"
    restore_only = preset == "restore-only"
    phase_fix = _boolean(request, "phase_fix")
    if phase_fix and preset not in PHASE_FIX_PRESETS:
        raise ValueError(f"phase_fix is unavailable for {preset or 'the legacy pipeline'}.")
    post_fx = tuple(effect for effect in POST_FX_MODELS if _boolean(request, effect))
    post_fx_stem = "vocals" if preset in VOCAL_POST_FX_PRESETS else "instrumental"
    if post_fx and post_fx_stem == "instrumental" and (preset not in INSTRUMENTAL_PRESETS or post_fx != ("denoise",)):
        raise ValueError(f"Post-FX settings are unavailable for {preset}. DeReverb and Karaoke require vocals. "
                         "DeNoise requires vocals or an instrumental.")
    keep = _boolean(request, "keep_intermediate_stems")
    include_instrumental = _boolean(request, "include_instrumental")
    source_is_drums = _boolean(request, "source_is_drums")
    apollo_mode = _apollo_mode(request, preset)
    delimit = _boolean(request, "delimit")
    invert_clean = _boolean(request, "invert_clean") and (
        preset in INVERT_CLEAN_PRESETS or (preset == "clean-acapella" and include_instrumental)
    )
    drum_to_midi = midi_only or (_boolean(request, "drum_to_midi") and (legacy or pro))
    drumsep = pro or drum_to_midi or (_boolean(request, "drumsep") and legacy)
    try:
        source_info = probe_source(source)
    except (RuntimeError, ValueError) as exc:
        emit({"event": "warning", "code": "source_probe_failed", "message": str(exc)})
        source_info = None
    apollo = False
    if source_info is not None:
        emit({"event": "source", **source_info.as_dict()})
        if apollo_mode != "off":
            if source_info.lossless:
                emit({"event": "warning", "code": "lossless_source", "message": "Apollo: Skipped for lossless"})
            elif source_info.lossy:
                apollo = apollo_mode == "on" or source_info.restoration_available
            else:
                emit({"event": "warning", "code": "unknown_encoding",
                      "message": "Apollo skipped because the codec’s compression could not be identified."})

    quality = Quality.from_request(request.get("quality", "balanced"), request.get("tta", False))
    if preset == "fast-preview":
        quality = Quality.preview()
    sw = "bs-roformer-sw-fp16" if quality.mode == "balanced" else "bs-roformer-sw-fp32"
    requested_output = request.get("output_dir")
    if "output_dir" in request and (not isinstance(requested_output, str) or not requested_output):
        raise ValueError("output_dir must be an SSD directory path.")
    drum_stems = {}
    midi = None
    bpm = None
    restored_mix = None
    separation_end = 1.0 - 0.12 * len(post_fx)

    def emit_separation(event):
        if event["event"] == "progress":
            event["progress"] *= separation_end
        emit(event)

    with ssd.inference_lock():
        destination = _destination(ssd, requested_output, track.stem, preset)
        catalog = ModelCatalog(ssd)
        with tempfile.TemporaryDirectory(prefix=f"{uuid4().hex}-", dir=ssd.path("tmp")) as work:
            scratch = Path(work)
            render = Render(catalog, scratch, quality, emit_separation)
            output = scratch / "stems"
            output.mkdir()
            mix = scratch / "mix.wav"
            emit_separation({"event": "progress", "stage": "decode", "progress": 0.0})
            prepare_audio(source, mix)
            if restore_only or apollo or delimit:
                publish_restored = restore_only or legacy or keep
                name = "restored.wav" if restore_only else "restored_mix.wav"
                mix = restore_mix(render, mix, (output if publish_restored else scratch) / name,
                                  apollo=apollo, delimit=delimit, end=0.99 if restore_only else 0.15)
                if publish_restored:
                    restored_mix = destination / name
            if restore_only:
                stems, drums = {}, None
            elif legacy:
                stems, drums = _legacy_stems(request, render, mix, output, sw, keep)
            else:
                stems, drums = render_preset(preset, render, mix, output, sw, keep=keep,
                                             include_instrumental=include_instrumental, source_is_drums=source_is_drums,
                                             phase_fix=phase_fix, invert_clean=invert_clean)
            if drumsep:
                start = (0.15 if source_is_drums else 0.56) if midi_only else 0.82
                drum_tracks, = render.predict("drumsep", (start, 0.92 if drum_to_midi else 0.99), drums,
                                               (("drumsep", None),))
                drum_dir = output if midi_only else output / "drumsep"
                drum_dir.mkdir(exist_ok=True)
                if drum_to_midi:
                    from .drum_to_midi import detect_drum_tempo, detect_tempo, write_drum_midi

                    emit_separation({"event": "progress", "stage": "drum_to_midi", "progress": 0.92})
                    bpm = request.get("bpm")
                    beat_offset = request.get("beat_offset", 0.0)
                    if bpm is None and midi_only:
                        bpm, beat_offset = detect_drum_tempo(drums)
                        if bpm is None:
                            bpm = 120.0
                            emit({"event": "warning", "code": "default_midi_tempo",
                                  "message": "No steady beat detected. MIDI uses 120 BPM."})
                    elif bpm is None:
                        catalog.prepare_tempo(_download_reporter(emit, "harmonix-fold0", "Harmonix tempo model"))
                        bpm, beat_offset = detect_tempo(mix, {**stems, "drums": drums}, ssd, run_child)
                    midi = write_drum_midi(drum_tracks, bpm, drum_dir, beat_offset=beat_offset)
                if pro:
                    drum_stems = publish_drum_kit(drum_tracks, drum_dir)
                elif legacy:
                    drum_stems = {stem: path.rename(drum_dir / path.name) for stem, path in drum_tracks.items()}
            if post_fx:
                apply_post_fx(Render(catalog, scratch, quality, emit), post_fx, stems, post_fx_stem,
                              (separation_end, 0.99))
            destination.parent.mkdir(parents=True, exist_ok=True)
            output.rename(ssd.path(destination))
    return {
        "output_dir": str(destination), "quality": quality.mode,
        "source": source_info.as_dict() if source_info is not None else None,
        "restored_mix": str(restored_mix) if restored_mix else None,
        "stems": {stem: str(destination / file.relative_to(output)) for stem, file in stems.items()},
        "drum_stems": {stem: str(destination / file.relative_to(output)) for stem, file in drum_stems.items()},
        "drums_midi": str(destination / midi.relative_to(output)) if midi else None,
        "bpm": bpm,
    }


def serve(requests, protocol, ssd, cancellation=None, *, supervise_v3=False):
    from .release3.runtime import Cancellation

    cancellation = cancellation if cancellation is not None else Cancellation()
    for line in requests:
        if not line.strip():
            continue
        envelope = {"id": None}

        def emit(event):
            print(json.dumps({**event, **envelope}, allow_nan=False), file=protocol, flush=True)

        def finish(result):
            emit({"event": "result", "progress": 1.0, **result})

        try:
            request = json.loads(line)
            if isinstance(request, dict):
                request_id = request.get("id")
                if request.get("action") == "v3":
                    cancellation.active = True
                    module = request.get("module")
                    envelope.update(action="v3", module=module if isinstance(module, str) else None)
                if request_id is not None and not isinstance(request_id, str):
                    raise ValueError("id must be a string.")
                envelope["id"] = request_id
            result = run_job(request, ssd, emit, check_cancelled=cancellation.check, supervise_v3=supervise_v3,
                             on_remake_result=finish)
            if result is not None:
                finish(result)
        except Exception as exc:
            error = {"event": "error", "message": str(exc) or type(exc).__name__}
            if cancellation.active:
                error["code"] = getattr(exc, "code", None) or (
                    "memory_budget_exceeded" if isinstance(exc, MemoryError) else
                    "invalid_request" if isinstance(exc, (ValueError, TypeError)) else "stage_failed"
                )
                if error["code"] == "stage_failed" and not getattr(exc, "code", None):
                    traceback.print_exc(file=sys.stderr)
            elif not isinstance(exc, (OSError, ValueError, RuntimeError, TypeError)):
                raise
            emit(error)
        finally:
            cancellation.active = False
        if cancellation.requested:
            return


def main():
    from .release3.runtime import Cancellation

    with os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1) as protocol:
        # Also redirect writes to FD 1 from native dependencies and child processes.
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

        cancellation = Cancellation()
        signal.signal(signal.SIGTERM, cancellation.terminate)
        try:
            ssd = SSD.configure()
        except (OSError, ValueError) as exc:
            print(json.dumps({"id": None, "event": "error", "message": str(exc)}), file=protocol, flush=True)
            return 1
        serve(sys.stdin, protocol, ssd, cancellation, supervise_v3=True)
        return 143 if cancellation.requested else 0


if __name__ == "__main__":
    sys.exit(main())
