"""Suno Rescue job validation, stage sequencing and atomic publication."""

import tempfile
from pathlib import Path

import numpy as np
import soundfile as sf

from ..audio import SAMPLE_RATE as ROFORMER_RATE, combine
from ..creative_ai.runtime import CreativeError
from ..release3.audio_cpp_bridge import NATIVE_FALLBACK, audio_cpp_bridge
from ..release3.contracts import V3Artifact, V3Error
from ..release3.profiles import admit_license
from ..release3.runtime import CRITICAL_PRESSURE, pressure
from ..storage import SSD
from .audio import (
    NATIVE_UNIVERSR_FRAMES, STUDIO_RATE, align_export, export_peak, instrumental_residual, limit_bandwidth,
    overlap_add, reject_sustained_notes, transcode, write_export,
)
from .catalog import APOLLO, APOLLO_ORIGINAL, DEEFFECT, DEREVERB, KARAOKE, MOSSFORMER, UNIVERSR, VOCAL_REFERENCE, Catalog
from .macos import supervise
from .runtime import BackendError, ChunkMemoryError, MemoryBudgetError, run_stage_process, validate_mps_watermark
from .spectral import preserve_vocal_detail


SPECTRAL = "suno-spectral-rescue"
DRY_LEAD = "dry-lead-extract"
SPEECH = "dry-rap-speech-rescue"
MODES = {
    SPECTRAL: "Suno Spectral Rescue",
    DRY_LEAD: "Dry Lead Extract",
    SPEECH: "Dry Rap Speech Rescue",
}
V3_MODES = {"suno": SPECTRAL, "dirty_vocal": DRY_LEAD, "dry_rap": SPEECH}
METAL = {MOSSFORMER: ("enhance", "mossformer2"), UNIVERSR: ("super_resolution", "universr")}
ADAPTIVE_MODELS = {APOLLO, APOLLO_ORIGINAL, UNIVERSR}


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
    def __init__(self, catalog, scratch, supervisor, emit, stages, input_sr, ctx=None):
        self.catalog = catalog
        self.scratch = scratch
        self.supervisor = supervisor
        self.emit = emit
        self.stages = stages
        self.input_sr = input_sr
        self.ctx = ctx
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
        output = self.scratch / f"{model_id}.wav"
        spec = {
            "id": model_id, "backend": entry["backend"], "architecture": entry.get("architecture"),
            "native_stem": entry.get("native_stem"), "sample_rate": entry["sample_rate"],
            "chunk_seconds": entry.get("chunk_seconds", 10), "overlap_seconds": entry.get("overlap_seconds", 2),
            "input": str(source), "output": str(output),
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

        if self.ctx is not None and model_id in METAL:
            spec["backend"] = "audio_cpp"
            native_spec = dict(spec)
            if model_id == UNIVERSR:
                native_spec["chunk_seconds"] = min(spec["chunk_seconds"], NATIVE_UNIVERSR_FRAMES / STUDIO_RATE)
            try:
                self._with_adaptive_chunks(native_spec, output, lambda attempt: self._native(attempt, output, source, on_chunk))
                self.position += 1
                return output
            except (CreativeError, V3Error) as exc:
                if exc.code not in {NATIVE_FALLBACK, "unsupported_backend", "license_tier_blocked", "memory_budget_exceeded"}:
                    raise
                self.supervisor.check()
                if exc.code == "memory_budget_exceeded" and pressure() >= CRITICAL_PRESSURE:
                    raise MemoryBudgetError("macOS reports critical memory pressure.") from exc
                output.unlink(missing_ok=True)
                spec["backend"] = entry["backend"]
                if exc.code != NATIVE_FALLBACK or not isinstance(exc, CreativeError):
                    self.emit({"event": "warning", "code": NATIVE_FALLBACK, "model": model_id, "message": str(exc)})

        def python_stage():
            if self.ctx is None:
                weights, config = self.catalog.materialize(model_id, self.emit)
            else:
                weights, config = self.catalog.materialize(model_id, self.emit,
                                                           local_only=entry["license"] == "LicenseRef-Unpublished")
                spec["v3"] = True
            spec.update(weights=str(weights), config=str(config))
            try:
                return self._with_adaptive_chunks(
                    spec, output, lambda attempt: run_stage_process(attempt, self.scratch, self.supervisor, on_chunk)
                )
            except BackendError as exc:
                if spec["backend"] != "mlx-roformer":
                    raise
                self.emit({"event": "warning", "code": "roformer_fallback", "model": model_id, "message": str(exc)})
                output.unlink(missing_ok=True)
                spec["backend"] = "pymss-cpu"
                return run_stage_process(spec, self.scratch, self.supervisor, on_chunk)

        peak = python_stage() if self.ctx is None else self.ctx.run_stage(
            f"vocal_rescue.{model_id}", model_id, f"suno-{model_id}-fp32-v1", python_stage)
        self.peak = max(peak, self.peak)
        self.position += 1
        return output

    def _with_adaptive_chunks(self, spec, output, run):
        windows = [spec["chunk_seconds"]]
        if spec["id"] in ADAPTIVE_MODELS:
            windows.extend(seconds for seconds in (6, 4) if seconds < windows[0])
        for index, seconds in enumerate(windows):
            retry = index + 1 < len(windows)
            overlap = spec["overlap_seconds"]
            if 2 * overlap > seconds:
                overlap = 2
            attempt = {**spec, "chunk_seconds": seconds, "overlap_seconds": overlap}
            try:
                return run(attempt)
            except (ChunkMemoryError, CreativeError) as exc:
                if not retry or (isinstance(exc, CreativeError) and exc.code != "memory_budget_exceeded"):
                    raise
                self.supervisor.check()
                if pressure() >= CRITICAL_PRESSURE:
                    raise MemoryBudgetError("macOS reports critical memory pressure.") from exc
                output.unlink(missing_ok=True)
                self.emit({"event": "warning", "code": "smaller_chunk", "model": spec["id"],
                           "message": f"{exc} Retrying with a {windows[index + 1]} s window."})

    def _native(self, spec, output, source, on_chunk):
        operation, model = METAL[spec["id"]]
        rate = spec["sample_rate"]
        options = None
        if model == "universr":
            # audio.cpp concatenates its own internal segments with no taper.
            # Give it one complete hop-aligned window; the outer Hann owns all joins.
            options = {"input_sample_rate": self.input_sr, "audio_chunk_duration_sec": 0}

        with tempfile.TemporaryDirectory(prefix=f"metal-{model}-", dir=self.scratch) as folder:
            inputs = Path(folder) / "input.wav"
            rendered = Path(folder) / "rendered.wav"

            def native_block(samples, input_rate):
                sf.write(inputs, samples, input_rate, subtype="FLOAT")
                rendered.unlink(missing_ok=True)
                audio_cpp_bridge(self.ctx, operation=operation, model_id=model, input_path=inputs,
                                 output_path=rendered, request_options=options, on_progress=lambda _: None)
                audio, sample_rate = sf.read(rendered, dtype="float32", always_2d=True)
                if sample_rate != rate or audio.shape[1] != samples.shape[1]:
                    raise V3Error(NATIVE_FALLBACK, f"{model} returned an unexpected audio rate or channel count.")
                return audio

            def predict(block):
                self.ctx.check_cancelled()
                if not block.any():
                    return block
                if model == "universr":
                    low = limit_bandwidth(block, self.input_sr).astype(np.float32, copy=False)
                    left = native_block(low[:, :1], self.input_sr)
                    if block.shape[1] == 1:
                        audio = left
                    else:
                        right = left if np.array_equal(low[:, 0], low[:, 1]) else native_block(low[:, 1:], self.input_sr)
                        audio = np.concatenate((left, right), axis=1)
                else:
                    audio = native_block(block, rate)
                if abs(len(audio) - len(block)) > rate // 100:
                    raise V3Error(NATIVE_FALLBACK, f"{model} returned the wrong duration for a padded chunk.")
                if len(audio) < len(block):
                    audio = np.pad(audio, ((0, len(block) - len(audio)), (0, 0)))
                return audio[:len(block)]

            overlap_add(source, output, spec["chunk_seconds"], spec["overlap_seconds"], predict, on_chunk)


def _render(ssd, supervisor, catalog, request, mode, source, destination, emit, ctx=None):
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

    if ctx is not None and ctx.request.commercial_safe_only:
        models = [MOSSFORMER] if mode == SPEECH else [KARAOKE, DEREVERB]
        if mode != SPEECH and not source_is_vocals:
            models.append(VOCAL_REFERENCE)
        if deeffect:
            models.append(DEEFFECT)
        if mode == SPECTRAL:
            models.append(APOLLO_ORIGINAL)
        if use_universr:
            models.append(UNIVERSR)
        for model in models:
            admit_license(catalog.models[model], True)

    with tempfile.TemporaryDirectory(prefix="suno-rescue-", dir=ssd.path("tmp") if ctx is None else ctx.work_dir) as folder:
        scratch = Path(folder)
        emit({"event": "progress", "stage": "decode", "progress": 0.0})
        mono = mode == SPEECH
        mix = transcode(source, scratch / "source.wav", STUDIO_RATE if mono else ROFORMER_RATE, 1 if mono else 2,
                        check=supervisor.check)
        stage_count = (1 + use_universr if mono else
                       2 + (not source_is_vocals) + deeffect + (2 if mode == SPECTRAL else 0))
        render = Render(catalog, scratch, supervisor, emit, stage_count, input_sr, ctx)
        export_grid = None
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
                apollo = APOLLO if ctx is None else catalog.apollo_for_v3()
                restored = render.predict(apollo, clean)
                at_48k = transcode(restored, scratch / "apollo_48k.wav", STUDIO_RATE, 2, check=supervisor.check)
                enhanced = render.predict(UNIVERSR, at_48k)
                if "input_sr" not in request:
                    enhanced = preserve_vocal_detail(clean, enhanced, scratch / "spectral_lead.wav", supervisor.check)
                clean = enhanced
                stems["vocals_backing"] = combine([(vocals, 1), (lead, -1)], scratch / "backing.wav")
                # Preserve the input master above the separator's 22.05 kHz Nyquist.
                # Decode directly onto the delivery grid, also authoritative for duration.
                master = transcode(source, scratch / "master_48k.wav", STUDIO_RATE, 2, check=supervisor.check)
                export_grid = sf.info(master).frames
                if not source_is_vocals:
                    bus = transcode(vocals, scratch / "bus_48k.wav", STUDIO_RATE, 2, check=supervisor.check)
                    align_export(bus, export_grid)
                    stems["instrumental"] = instrumental_residual(master, bus, scratch / "instrumental.wav",
                                                                  supervisor.check)
            stems["vocals_lead"] = clean

        emit({"event": "progress", "stage": "export", "progress": 0.97})
        publish = scratch / "publish"
        publish.mkdir()
        subtype = "FLOAT" if wav_bits == 32 else "PCM_24"
        channels = 2 if mode == SPECTRAL else 1
        names = {"vocals_lead": "lead_rescued", "vocals_backing": "backing_vocals"} if mode == SPECTRAL else {}
        peak = 0.0
        for role, path in stems.items():
            info = sf.info(path)
            if (info.samplerate, info.channels) != (STUDIO_RATE, channels):
                path = transcode(path, scratch / f"export-{role}.wav", STUDIO_RATE, channels, check=supervisor.check)
                stems[role] = path
            if export_grid is not None:
                align_export(path, export_grid)
            peak = max(peak, export_peak(path, supervisor.check))
        # One constant attenuation maintains stereo imaging and relative stem levels.
        ceiling = 10 ** (-1 / 20) - 2 ** -23
        gain = ceiling / peak if peak > ceiling else 1.0
        files = {role: f"{names.get(role, role)}.wav" for role in stems}
        for role, path in stems.items():
            write_export(path, publish / files[role], gain, subtype, supervisor.check)
        supervisor.check()
        ssd.path(destination.parent).mkdir(parents=True, exist_ok=True)
        publish.rename(ssd.path(destination))
    return {
        "mode": mode, "output_dir": str(destination), "sample_rate_hz": STUDIO_RATE, "wav_bits": wav_bits,
        "peak_memory_bytes": render.peak, "stems": {role: str(destination / filename) for role, filename in files.items()},
    }


class _StageSupervisor:
    def __init__(self, ctx):
        self.ctx = ctx
        self.ssd = ctx.ssd

    def check(self):
        self.ctx.check_cancelled()

    def input_active(self):
        disk = self.ctx.supervisor
        return disk is not None and disk.input_active()


def run(request, ctx):
    options = request.options.copy()
    mode = options.get("mode", "dirty_vocal")
    if not isinstance(mode, str) or (mode not in V3_MODES and mode not in MODES):
        raise V3Error("invalid_request", f"Unknown Suno Rescue mode: {mode!r}.")
    mode = V3_MODES.get(mode, mode)
    if mode == SPEECH:
        options.setdefault("content", "dry_rap")
    if type(options.get("wav_bits", 32)) is not int or options.get("wav_bits", 32) != 32:
        raise V3Error("invalid_request", "V3 Suno Rescue delivers 32-bit float WAVs.")
    supervisor = _StageSupervisor(ctx)
    try:
        result = _render(ctx.ssd, supervisor, Catalog(ctx.ssd), options, mode, request.input,
                         ctx.work_dir / "rescued", ctx.emit, ctx)
    except MemoryBudgetError as exc:
        raise V3Error("memory_budget_exceeded", str(exc)) from exc
    except BackendError as exc:
        raise V3Error("unsupported_backend", str(exc)) from exc
    return [V3Artifact("rescued_vocal" if stem in {"vocals", "vocals_lead"} else stem, Path(path), "audio/wav")
            for stem, path in result["stems"].items()]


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
