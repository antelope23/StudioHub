"""Suno Rescue job validation, stage sequencing and atomic publication."""

import tempfile
from pathlib import Path

from ..audio import SAMPLE_RATE as ROFORMER_RATE, combine
from ..storage import SSD
from .audio import STUDIO_RATE, reject_sustained_notes, transcode
from .catalog import APOLLO, DEEFFECT, DEREVERB, KARAOKE, MOSSFORMER, UNIVERSR, VOCAL_REFERENCE, Catalog
from .macos import supervise
from .runtime import BackendError, run_stage_process, validate_mps_watermark


SPECTRAL = "suno-spectral-rescue"
DRY_LEAD = "dry-lead-extract"
SPEECH = "dry-rap-speech-rescue"
MODES = {
    SPECTRAL: "Suno Spectral Rescue",
    DRY_LEAD: "Dry Lead Extract",
    SPEECH: "Dry Rap Speech Rescue",
}


def _boolean(request, name, default=False):
    value = request.get(name, default)
    if type(value) is not bool:
        raise ValueError(f"{name} must be a boolean.")
    return value


def _destination(ssd, requested, source, mode):
    if requested is not None:
        path = ssd.path(requested)
        if path.exists() and (not path.is_dir() or any(path.iterdir())):
            raise ValueError(f"Output directory must be empty: {path}")
        return path
    track = source.stem.encode("utf-8")[:180].decode("utf-8", errors="ignore")
    name = f"{track} [{MODES[mode]}]"
    directory = ssd.path("outputs")
    path = directory / name
    index = 2
    while path.exists() or path.is_symlink():
        path = directory / f"{name} ({index})"
        index += 1
    return ssd.path(path)


class Render:
    def __init__(self, catalog, scratch, supervisor, emit, stages, input_sr):
        self.catalog = catalog
        self.scratch = scratch
        self.supervisor = supervisor
        self.emit = emit
        self.stages = stages
        self.input_sr = input_sr
        self.position = 0
        self.peak = 0

    def predict(self, model_id, source):
        self.supervisor.check()
        entry = self.catalog.models[model_id]
        progress = {
            "event": "progress", "stage": model_id, "model": model_id, "model_name": entry["name"],
            "completed_models": self.position, "total_models": self.stages,
        }
        def overall(fraction):
            return 0.05 + 0.90 * (self.position + fraction) / self.stages

        self.emit({**progress, "progress": overall(0)})
        weights, config = self.catalog.materialize(model_id, self.emit)
        output = self.scratch / f"{model_id}.wav"
        spec = {
            "id": model_id, "backend": entry["backend"], "architecture": entry.get("architecture"),
            "native_stem": entry.get("native_stem"), "sample_rate": entry["sample_rate"],
            "chunk_seconds": entry.get("chunk_seconds", 10), "overlap_seconds": entry.get("overlap_seconds", 2),
            "weights": str(weights), "config": str(config), "input": str(source), "output": str(output),
        }
        if model_id == UNIVERSR:
            spec["input_sr"] = self.input_sr
        highest = 0

        def on_chunk(completed, total, eta):
            nonlocal highest
            fraction = completed / total
            if fraction <= highest:
                return
            highest = fraction
            self.emit({**progress, "progress": overall(fraction), "backend": spec["backend"],
                       "completed_chunks": completed, "total_chunks": total, "eta_sec": eta})

        try:
            peak = run_stage_process(spec, self.scratch, self.supervisor, on_chunk)
        except BackendError as exc:
            if spec["backend"] != "mlx-roformer":
                raise
            self.emit({"event": "warning", "code": "roformer_fallback", "model": model_id, "message": str(exc)})
            output.unlink(missing_ok=True)
            spec["backend"] = "pymss-cpu"
            peak = run_stage_process(spec, self.scratch, self.supervisor, on_chunk)
        self.peak = max(peak, self.peak)
        self.position += 1
        return output


def _render(ssd, supervisor, catalog, request, mode, source, destination, emit):
    source_is_vocals = _boolean(request, "source_is_vocals")
    deeffect = _boolean(request, "deeffect")
    use_universr = _boolean(request, "universr", mode == SPECTRAL)
    if (mode == SPECTRAL and not use_universr) or (mode == DRY_LEAD and use_universr):
        raise ValueError("UniverSR is required for Suno Spectral Rescue and unavailable for Dry Lead Extract.")
    if mode == SPEECH and (deeffect or request.get("content") not in catalog.models[MOSSFORMER]["allowed_content"]):
        raise ValueError("Dry Rap / Speech Rescue requires content='speech' or 'dry_rap' and DeEffect off.")
    input_sr = request.get("input_sr", 24_000)
    if type(input_sr) is not int or input_sr not in catalog.models[UNIVERSR]["input_rates"].values():
        raise ValueError("input_sr must be 24000 (De-Sand 12 kHz) or 16000 (Heavy De-Sand 8 kHz).")
    wav_bits = request.get("wav_bits", 32)
    if type(wav_bits) is not int or wav_bits not in (24, 32):
        raise ValueError("wav_bits must be 32 (float) or 24 (PCM).")

    with tempfile.TemporaryDirectory(prefix="suno-rescue-", dir=ssd.path("tmp")) as folder:
        scratch = Path(folder)
        emit({"event": "progress", "stage": "decode", "progress": 0.0})
        mono = mode == SPEECH
        mix = transcode(source, scratch / "source.wav", STUDIO_RATE if mono else ROFORMER_RATE, 1 if mono else 2,
                        check=supervisor.check)
        stage_count = (1 + use_universr if mono else
                       2 + (not source_is_vocals) + deeffect + (2 if mode == SPECTRAL else 0))
        render = Render(catalog, scratch, supervisor, emit, stage_count, input_sr)
        if mono:
            reject_sustained_notes(mix, supervisor.check)
            clean = render.predict(MOSSFORMER, mix)
            if use_universr:
                clean = render.predict(UNIVERSR, clean)
            stems = {"vocals": clean}
        else:
            vocals = mix if source_is_vocals else render.predict(VOCAL_REFERENCE, mix)
            lead = render.predict(KARAOKE, vocals)
            clean = render.predict(DEREVERB, lead)
            if deeffect:
                clean = render.predict(DEEFFECT, clean)
            stems = {}
            if mode == SPECTRAL:
                clean = render.predict(APOLLO, clean)
                at_48k = transcode(clean, scratch / "apollo_48k.wav", STUDIO_RATE, 2, check=supervisor.check)
                clean = render.predict(UNIVERSR, at_48k)
                stems["vocals_backing"] = combine([(vocals, 1), (lead, -1)], scratch / "backing.wav")
                if not source_is_vocals:
                    stems["instrumental"] = combine([(mix, 1), (vocals, -1)], scratch / "instrumental.wav")
            stems["vocals_lead"] = clean

        emit({"event": "progress", "stage": "export", "progress": 0.97})
        publish = scratch / "publish"
        publish.mkdir()
        subtype = "FLOAT" if wav_bits == 32 else "PCM_24"
        for name, path in stems.items():
            transcode(path, publish / f"{name}.wav", STUDIO_RATE, 2 if mode == SPECTRAL else 1,
                      subtype=subtype, check=supervisor.check)
        supervisor.check()
        ssd.path(destination.parent).mkdir(parents=True, exist_ok=True)
        publish.rename(ssd.path(destination))
    return {
        "mode": mode, "output_dir": str(destination), "sample_rate_hz": STUDIO_RATE, "wav_bits": wav_bits,
        "peak_memory_bytes": render.peak, "stems": {name: str(destination / f"{name}.wav") for name in stems},
    }


def run_suno_rescue(request, progress_cb):
    if not isinstance(request, dict) or not isinstance(request.get("input"), str) or not request["input"]:
        raise ValueError("Request must include an input audio path.")
    request_id = request.get("id")
    if request_id is not None and not isinstance(request_id, str):
        raise ValueError("id must be a string.")
    mode = request.get("mode", SPECTRAL)
    if not isinstance(mode, str) or mode not in MODES:
        raise ValueError(f"Unknown Suno Rescue mode: {mode!r}")
    requested = request.get("output_dir")
    if requested is not None and (not isinstance(requested, str) or not requested):
        raise ValueError("output_dir must be an SSD directory path.")
    source = Path(request["input"]).expanduser().resolve(strict=True)
    if not source.is_file():
        raise ValueError(f"Input is not an audio file: {source}")
    validate_mps_watermark()
    ssd = SSD.configure()

    with ssd.inference_lock(), supervise(ssd) as supervisor:
        def emit(event):
            supervisor.check()
            if progress_cb is not None:
                progress_cb({"id": request_id, **event})

        destination = _destination(ssd, requested, source, mode)
        result = _render(ssd, supervisor, Catalog(ssd), request, mode, source, destination, emit)
    if progress_cb is not None:
        progress_cb({"id": request_id, "event": "result", "progress": 1.0, **result})
    return result
