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


def run_job(request, ssd, emit):
    if not isinstance(request, dict) or not isinstance(request.get("input"), str) or not request["input"]:
        raise ValueError("Request must include an input audio path.")
    source = Path(request["input"]).expanduser().resolve(strict=True)
    if not source.is_file():
        raise ValueError(f"Input is not an audio file: {source}")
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
            destination.parent.mkdir(parents=True, exist_ok=True)
            output.rename(ssd.path(destination))
    return {
        "output_dir": str(destination), "quality": quality.mode,
        "stems": {stem: str(destination / file.name) for stem, file in stems.items()},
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
