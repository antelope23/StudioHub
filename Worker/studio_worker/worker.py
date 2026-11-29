"""Read one separation request per stdin line and emit NDJSON events on stdout."""

import json
import os
import signal
import subprocess
import sys
import tempfile
from contextlib import suppress
from pathlib import Path
from uuid import uuid4

from .audio import combine, prepare_audio
from .inference import Quality
from .models import ModelCatalog
from .restoration import probe_source
from .storage import SSD


WORKER_ROOT = Path(__file__).resolve().parents[1]


def run_child(command, directory, payload=None):
    env = {**os.environ, "PYTHONPATH": str(WORKER_ROOT)}
    with subprocess.Popen(
        command, cwd=directory, env=env, text=True, start_new_session=True,
        stdin=subprocess.PIPE if payload is not None else subprocess.DEVNULL,
        stdout=sys.stderr, stderr=sys.stderr,
    ) as process:
        try:
            process.communicate(payload)
        except BaseException:
            with suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                with suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)
                process.wait()
            raise
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, command)


def run_model(catalog, model_id, source, directory, stems, quality):
    local = catalog.materialize(catalog.resolve(model_id))
    job = {
        "id": local.model.id, "backend": local.model.backend, "architecture": local.model.architecture,
        "weights": str(local.inference_weights), "config": str(local.config),
        "input": str(source), "output": str(directory), "stems": stems,
        "quality": quality.mode, "tta": quality.tta,
    }
    try:
        run_child([sys.executable, "-B", "-m", "studio_worker.inference"], directory, json.dumps(job))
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


def _stage(catalog, models, source, scratch, output, stems, quality, label, progress, emit):
    runs = []
    for number, model in enumerate(models, start=1):
        emit({"event": "progress", "stage": label, "model": model,
              "completed_models": number - 1, "total_models": len(models), "progress": progress})
        directory = scratch / f"{label}-{number}"
        directory.mkdir()
        runs.append(run_model(catalog, model, source, directory, stems, quality))
    return {
        stem: combine([(run[stem], 1 / len(runs)) for run in runs], output / f"{stem}.wav")
        for stem in stems
    }


def _restore(catalog, mix, scratch, output, quality, delimit, invert_clean, emit):
    def predict(model, source, stem, progress):
        emit({"event": "progress", "stage": "restoration", "model": model, "progress": progress})
        directory = scratch / model
        directory.mkdir()
        return run_model(catalog, model, source, directory, (stem,), quality)[stem]

    restored = predict("apollo-lew-universal", mix, "restored", 0.025)
    if delimit:
        restored = predict("delimit-becruily", restored, "delimit", 0.06)
    restored_mix = output / "restored_mix.wav"
    if invert_clean:
        instrumental = predict("hyperace-v2-inst", restored, "instrument", 0.09)
        inverted = combine([(restored, 1.0), (instrumental, -1.0)], scratch / "inverted_vocals.wav")
        cleaned = predict("invert-clean", inverted, "vocals", 0.12)
        combine([(instrumental, 1.0), (cleaned, 1.0)], restored_mix)
    else:
        restored.rename(restored_mix)
    return restored_mix


def run_job(request, ssd, emit):
    if not isinstance(request, dict) or not isinstance(request.get("input"), str) or not request["input"]:
        raise ValueError("Request must include an input audio path.")
    source = Path(request["input"]).expanduser().resolve(strict=True)
    if not source.is_file():
        raise ValueError(f"Input is not an audio file: {source}")
    action = request.get("action", "separate")
    if action == "inspect":
        return {"source": probe_source(source).as_dict()}
    if action != "separate":
        raise ValueError("action must be inspect or separate.")
    restore = _boolean(request, "restore")
    delimit = _boolean(request, "delimit")
    invert_clean = _boolean(request, "invert_clean", default=True)
    drum_to_midi = _boolean(request, "drum_to_midi")
    drumsep = _boolean(request, "drumsep") or drum_to_midi
    try:
        source_info = probe_source(source)
    except (RuntimeError, ValueError) as exc:
        if restore:
            raise
        emit({"event": "warning", "code": "source_probe_failed", "message": str(exc)})
        source_info = None
    if source_info is not None:
        emit({"event": "source", **source_info.as_dict()})
        if restore and not source_info.restoration_available:
            code = "lossless_source" if source_info.lossless else "restoration_unavailable"
            message = ("Lossless source detected. MP3 restoration was skipped to preserve the source."
                       if source_info.lossless else "MP3 restoration requires a known bitrate of 192 kbps or lower.")
            emit({"event": "warning", "code": code, "message": message})
            restore = False

    quality = Quality.from_request(request.get("quality", "balanced"), request.get("tta", False))
    balanced = quality.mode == "balanced"
    sw = "bs-roformer-sw-fp16" if balanced else "bs-roformer-sw-fp32"
    vocal_models = _models(request, "vocal_models", (sw,) if balanced else (sw, "hyperace-v2-voc"))
    drum_models = _models(request, "drum_models", (sw,) if balanced else (sw, "scnet-xl-ihf"))
    job_id = uuid4().hex
    requested_output = request.get("output_dir", f"outputs/{job_id}")
    if not isinstance(requested_output, str) or not requested_output:
        raise ValueError("output_dir must be an SSD directory path.")
    destination = ssd.path(requested_output)
    drum_stems = {}
    midi = None
    bpm = None

    with ssd.inference_lock():
        if destination.exists() and (not destination.is_dir() or any(destination.iterdir())):
            raise ValueError(f"Output directory must be empty: {destination}")
        catalog = ModelCatalog(ssd)
        with tempfile.TemporaryDirectory(prefix=f"{job_id}-", dir=ssd.path("tmp")) as work:
            scratch = Path(work)
            output = scratch / "stems"
            output.mkdir()
            mix = scratch / "mix.wav"
            emit({"event": "progress", "stage": "decode", "progress": 0.0})
            prepare_audio(source, mix)
            if restore:
                mix = _restore(catalog, mix, scratch, output, quality, delimit, invert_clean, emit)
            stems = _stage(catalog, vocal_models, mix, scratch, output, ("vocals",), quality, "vocals", 0.15, emit)
            vocal_free = combine([(mix, 1.0), (stems["vocals"], -1.0)], output / "vocal_free.wav")
            stems.update(_stage(
                catalog, drum_models, vocal_free, scratch, output, ("drums",), quality, "drums", 0.4, emit,
            ))
            drum_free = combine([(vocal_free, 1.0), (stems["drums"], -1.0)], output / "drum_free.wav")
            remaining = ("bass", "guitar", "piano")
            stems.update(_stage(
                catalog, (sw,), drum_free, scratch, output, remaining, quality, "remaining", 0.65, emit,
            ))
            stems["other"] = combine(
                [(drum_free, 1.0), *((stems[stem], -1.0) for stem in remaining)], output / "other.wav",
            )
            stems.update(vocal_free=vocal_free, drum_free=drum_free)
            if drumsep:
                emit({"event": "progress", "stage": "drumsep", "progress": 0.82})
                drum_dir = output / "drumsep"
                drum_dir.mkdir()
                drum_stems = run_model(catalog, "drumsep", stems["drums"], drum_dir, None, quality)
                if drum_to_midi:
                    from .drum_to_midi import detect_tempo, write_drum_midi

                    emit({"event": "progress", "stage": "drum_to_midi", "progress": 0.92})
                    bpm = request.get("bpm")
                    if bpm is None:
                        bpm, beat_offset = detect_tempo(mix, stems, ssd, run_child)
                    else:
                        beat_offset = request.get("beat_offset", 0.0)
                    midi = write_drum_midi(drum_stems, bpm, drum_dir, beat_offset=beat_offset)
            destination.parent.mkdir(parents=True, exist_ok=True)
            output.rename(ssd.path(destination))
    return {
        "output_dir": str(destination), "quality": quality.mode,
        "source": source_info.as_dict() if source_info is not None else None,
        "restored_mix": str(destination / "restored_mix.wav") if restore else None,
        "stems": {stem: str(destination / file.name) for stem, file in stems.items()},
        "drum_stems": {stem: str(destination / "drumsep" / path.name) for stem, path in drum_stems.items()},
        "drums_midi": str(destination / "drumsep" / midi.name) if midi else None,
        "bpm": bpm,
    }


def serve(requests, protocol, ssd):
    for line in requests:
        if not line.strip():
            continue
        request_id = None

        def emit(event):
            print(json.dumps({"id": request_id, **event}, allow_nan=False), file=protocol, flush=True)

        try:
            request = json.loads(line)
            if isinstance(request, dict):
                request_id = request.get("id")
                if request_id is not None and not isinstance(request_id, str):
                    request_id = None
                    raise ValueError("id must be a string.")
            result = run_job(request, ssd, emit)
            emit({"event": "result", "progress": 1.0, **result})
        except (OSError, ValueError, RuntimeError, TypeError) as exc:
            emit({"event": "error", "message": str(exc)})


def main():
    with os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1) as protocol:
        # Also redirect writes to FD 1 from native dependencies and child processes.
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

        def terminate(_signal, _frame):
            raise SystemExit(143)

        signal.signal(signal.SIGTERM, terminate)
        try:
            ssd = SSD.configure()
        except (OSError, ValueError) as exc:
            print(json.dumps({"id": None, "event": "error", "message": str(exc)}), file=protocol, flush=True)
            return 1
        serve(sys.stdin, protocol, ssd)
        return 0


if __name__ == "__main__":
    sys.exit(main())
