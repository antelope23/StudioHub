"""SSD WAV entry point and adapter for the Release 3 Worker context."""

from contextlib import suppress
from dataclasses import dataclass
import gc
from importlib.util import find_spec
import json
import math
import os
import signal
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4

import numpy as np
import soundfile as sf

from ..release3.contracts import V3Artifact
from ..storage import SSD
from ..vocal_align.runtime import stage_memory
from .budget import MatcherError, check_watermark
from .dsp import integrated_lufs, render_preset, true_peak_dbtp
from .features import subbass_db
from .matcher import DEFAULT_CEILING_DBTP, FitResult, fit_mastering, fit_vocal
from .schema import SAMPLE_RATE, dumps_preset
from .segments import read_excerpt


@dataclass(frozen=True)
class FileMatch:
    """Optimizer output and the final preset and measurements after renderer calibration."""

    fit: FitResult
    preset: dict
    preset_path: Path
    preview_path: Path | None
    source_start_seconds: float
    reference_start_seconds: float
    reference_verified: bool
    rendered_lufs: float
    rendered_true_peak: float
    rendered_subbass_db: float | None


def _vocal_or_mix(scope, source, reference, ssd, checkpoint, device, stage_runner, **fit_options):
    if scope == "vocal":
        return fit_vocal(source, reference, **fit_options)

    for module, requirement in (("torch", "PyTorch 2.15"), ("dasp_pytorch", "dasp-pytorch==0.0.1")):
        if find_spec(module) is None:
            raise MatcherError("unsupported_backend", f"Install {requirement} in the SSD environment")

    from .afx import MODEL_ID, MODEL_PATH

    model_path = ssd.path(MODEL_PATH if checkpoint is None else checkpoint)

    def fit():
        from .afx import AfxRep, dasp_eq_sos

        afx = AfxRep(model_path, device=device, check_cancelled=fit_options["check_cancelled"])
        try:
            return fit_mastering(source, reference, afx=afx, eq_builder=dasp_eq_sos, **fit_options)
        finally:
            afx.close()
            gc.collect()

    if stage_runner is not None:
        return stage_runner("mix_matcher.fit", MODEL_ID, f"mix-matcher-afx-rep-{device}-fp32-v1", fit)

    with ssd.model_stage_lock(fit_options["check_cancelled"]):
        return fit()


def _native_render(cli, source_path, preset_path, rendered_path, check_cancelled):
    command = [cli, "--input", source_path, "--preset", preset_path, "--output", rendered_path]
    memory = stage_memory(MatcherError)
    with TemporaryDirectory(prefix="renderer-", dir=preset_path.parent) as directory:
        with (Path(directory) / "stderr.log").open("w+b") as log:
            with subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=log) as process:
                try:
                    while True:
                        check_cancelled()
                        memory.check(peer_pid=process.pid)
                        try:
                            code = process.wait(timeout=0.2)
                            break
                        except subprocess.TimeoutExpired:
                            continue
                except BaseException:
                    with suppress(ProcessLookupError):
                        process.terminate()
                        process.send_signal(signal.SIGCONT)
                    try:
                        process.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        process.kill()
                    raise
            if code != 0:
                log.seek(0)
                message = log.read(1024).decode("utf-8", errors="replace").strip()
                raise MatcherError("stage_failed", message or f"studio-preset-render-cli exited with {code}")


def _checked_render(source, fit, cli, root, emit, check_cancelled, *, trim_preview=False):
    preset_path = root / f'{fit.preset["id"]}.json'
    rendered_path = root / f'{fit.preset["id"]}-preview.wav'
    scope = fit.preset["scope"]
    ceiling = fit.mastering_controls["limiter.ceiling_dbtp"] if scope == "mix" else DEFAULT_CEILING_DBTP
    max_frames = len(source) + (30 * SAMPLE_RATE if scope == "vocal" else 0)
    preset = fit.preset
    if cli is not None:
        input_path = root.parent / "excerpt.wav"
        sf.write(input_path, source, SAMPLE_RATE, subtype="FLOAT")
    else:
        emit({"event": "warning", "code": "reference_renderer_unavailable",
              "message": "Python DSP preview used. Install studio-preset-render-cli for AU verification."})

    def render():
        check_cancelled()
        preset_path.write_text(dumps_preset(preset, filename=preset_path), encoding="utf-8")
        if cli is None:
            return render_preset(source, preset, include_tail=True)
        rendered_path.unlink(missing_ok=True)
        _native_render(cli, input_path, preset_path, rendered_path, check_cancelled)
        with sf.SoundFile(rendered_path) as output:
            if (output.format not in ("WAV", "WAVEX", "RF64") or output.subtype != "FLOAT"
                    or output.samplerate != SAMPLE_RATE or output.channels != source.shape[1]
                    or not len(source) <= output.frames <= max_frames):
                raise MatcherError("stage_failed", "Invalid WAV from studio-preset-render-cli")
            return output.read(dtype="float32", always_2d=True)

    def measure(samples):
        if not np.isfinite(samples).all():
            raise MatcherError("stage_failed", "Preset renderer returned nonfinite samples")
        measured = integrated_lufs(samples[:len(source)])
        full_peak = true_peak_dbtp(samples)
        if not np.isfinite(measured) or not np.isfinite(full_peak):
            raise MatcherError("stage_failed", "Preset render is below the BS.1770 loudness gate")
        checked_peak = full_peak
        if trim_preview and len(samples) > len(source):
            samples = samples[:len(source)].copy()
            # Cutting an active reverb or delay at the excerpt boundary can leave a step to silence.
            fade_frames = min(len(samples), round(0.002 * SAMPLE_RATE))
            fade = 0.5 * (1 + np.cos(np.linspace(0, np.pi, fade_frames)))
            samples[-fade_frames:] *= fade[:, None]
            checked_peak = max(full_peak, true_peak_dbtp(samples))
        return samples, measured, full_peak, checked_peak

    rendered, measured, peak, checked_peak = measure(render())
    correction = min(preset["target_lufs"] - measured, ceiling - checked_peak)
    if abs(correction) > 0.01:
        adjusted_gain = float(np.clip(preset["output_gain_db"] + correction, -24, 24))
        if adjusted_gain != preset["output_gain_db"]:
            preset = dict(preset, output_gain_db=adjusted_gain)
            rendered, measured, peak, checked_peak = measure(render())
    if checked_peak > ceiling + 0.01:
        raise MatcherError("stage_failed", "Preset render exceeds the true-peak ceiling at minimum output gain")
    if abs(measured - preset["target_lufs"]) > 0.75:
        emit({"event": "warning", "code": "target_lufs_unreachable",
              "message": f"Target {preset['target_lufs']:.2f} LUFS, verified {measured:.2f} LUFS at allowed gain"})
    sub = subbass_db(rendered[:len(source)], SAMPLE_RATE) if scope == "mix" else None
    return preset, rendered, preset_path, rendered_path, measured, peak, sub


def match_wavs(source_path, reference_path, output_dir, *, scope, ssd_root=None, preview=False, include_tail=False,
               target_lufs=None, analysis_seconds=20, source_start_seconds=None, reference_start_seconds=None,
               steps=None, preset_id="reference-fit", name=None, checkpoint=None, device="mps",
               require_reference_renderer=False, check_cancelled=lambda: None, emit=lambda event: None,
               stage_runner=None):
    """Fit WAV excerpts and stage a v1 preset and optional 48 kHz float preview on SSD."""
    check_watermark()
    memory = stage_memory(MatcherError)
    memory.check()
    if scope not in ("vocal", "mix") or type(preview) is not bool or type(include_tail) is not bool:
        raise MatcherError("invalid_request", "Expected vocal or mix scope and boolean preview and include_tail flags")
    if type(analysis_seconds) not in (int, float) or not 15 <= analysis_seconds <= 30:
        raise MatcherError("invalid_request", "Analysis window must be 15–30 seconds")
    ssd_root = ssd_root if ssd_root is not None else os.environ.get("STUDIOHUB_SSD_ROOT")
    if not ssd_root:
        raise MatcherError("ssd_unavailable", "STUDIOHUB_SSD_ROOT must point to the external SSD")
    try:
        ssd = SSD(ssd_root)
        output_dir = ssd.path(output_dir)
        cli = ssd.path("bin/studio-preset-render-cli")
    except (OSError, ValueError) as exc:
        raise MatcherError("ssd_unavailable", str(exc)) from exc
    if not cli.is_file() or not os.access(cli, os.X_OK):
        if require_reference_renderer:
            raise MatcherError("unsupported_backend", "Install studio-preset-render-cli for Release 3 preset verification")
        cli = None
    if output_dir.exists() or not output_dir.parent.is_dir():
        raise MatcherError("invalid_request", "Provide a new output directory under an existing SSD folder")

    emit({"event": "progress", "stage": "mix_matcher.excerpt", "progress": 0.0})
    source, source_start = read_excerpt(source_path, analysis_seconds, source_start_seconds, check_cancelled)
    reference, reference_start = read_excerpt(reference_path, analysis_seconds, reference_start_seconds, check_cancelled)

    def progress(fraction, completed, total):
        emit({"event": "progress", "stage": "mix_matcher.fit", "progress": 0.05 + 0.88 * fraction,
              "completed_chunks": completed, "total_chunks": total})

    try:
        fit = _vocal_or_mix(scope, source, reference, ssd, checkpoint, device, stage_runner,
                            steps=(160 if scope == "vocal" else 120) if steps is None else steps,
                            analysis_seconds=analysis_seconds, target_lufs=target_lufs, preset_id=preset_id,
                            name=f"{scope.capitalize()} Reference Fit" if name is None else name,
                            check_cancelled=check_cancelled, progress=progress)
    except MemoryError as exc:
        raise MatcherError("memory_budget_exceeded", "Matcher exhausted its memory budget") from exc
    except RuntimeError as exc:
        if "out of memory" in str(exc).lower():
            raise MatcherError("memory_budget_exceeded", "Matcher exhausted its memory budget") from exc
        raise

    emit({"event": "progress", "stage": "mix_matcher.verify", "progress": 0.95})
    with TemporaryDirectory(prefix=".mix-matcher-", dir=output_dir.parent) as staging:
        artifacts = Path(staging) / "verified"
        artifacts.mkdir()
        trim_preview = preview and scope == "vocal" and not include_tail
        preset, rendered, preset_path, rendered_path, lufs, peak, sub = _checked_render(
            source, fit, cli, artifacts, emit, check_cancelled, trim_preview=trim_preview,
        )
        if preview and (cli is None or trim_preview):
            sf.write(rendered_path, rendered, SAMPLE_RATE, subtype="FLOAT")
        if not preview:
            rendered_path.unlink(missing_ok=True)
        check_cancelled()
        memory.check(force=True)
        if output_dir.exists():
            raise MatcherError("invalid_request", "Matcher output directory already exists")
        artifacts.rename(ssd.path(output_dir))
    return FileMatch(fit, preset, output_dir / preset_path.name, output_dir / rendered_path.name if preview else None,
                     source_start, reference_start, cli is not None, lufs, peak, sub)


def run(request, ctx):
    """Release 3 adapter. The Worker owns final publication and terminal events."""
    options = request.options
    reference = options.get("reference")
    if type(reference) is not str or not Path(reference).is_absolute() or not Path(request.input).is_absolute():
        raise MatcherError("invalid_request", "mix_matcher requires absolute input and reference audio paths")
    try:
        info = sf.info(reference)
    except (OSError, sf.LibsndfileError):
        info = None
    if info is None or info.format not in ("WAV", "WAVEX", "RF64"):
        from ..suno_rescue.audio import transcode

        channels = 1 if info is not None and info.channels == 1 else 2
        try:
            reference = transcode(reference, ctx.work_dir / "reference.wav", SAMPLE_RATE, channels,
                                  check=ctx.check_cancelled)
        except (OSError, ValueError, sf.LibsndfileError) as exc:
            raise MatcherError("invalid_request", f"Cannot decode the reference audio: {reference}") from exc
    result = match_wavs(request.input, reference, Path(ctx.work_dir) / "mix_matcher", scope=options.get("scope"),
                        ssd_root=ctx.ssd_root, target_lufs=options.get("target_lufs"), preview=options.get("preview", False),
                        include_tail=options.get("include_tail", False), preset_id=f"reference-fit-{uuid4().hex}",
                        require_reference_renderer=True, check_cancelled=ctx.check_cancelled,
                        emit=ctx.emit, stage_runner=ctx.run_stage)
    artifacts = [V3Artifact("preset", result.preset_path, "application/json")]
    report = result.preset_path.with_name("fit-report.json")
    measurements = {
        "source_lufs": result.fit.source_lufs,
        "reference_lufs": result.fit.reference_lufs,
        "target_lufs": result.preset["target_lufs"],
        "rendered_lufs": result.rendered_lufs,
        "rendered_true_peak_dbtp": result.rendered_true_peak,
        "rendered_subbass_db": result.rendered_subbass_db,
    }
    report.write_text(json.dumps({
        "scope": result.preset["scope"],
        "mastering_controls": result.fit.mastering_controls,
        "measurements": {
            key: float(value) if value is not None and math.isfinite(value) else None
            for key, value in measurements.items()
        },
    }, indent=2, sort_keys=True, allow_nan=False) + "\n", encoding="utf-8")
    artifacts.append(V3Artifact("fit_report", report, "application/json"))
    if result.preview_path is not None:
        artifacts.append(V3Artifact("mix_preview", result.preview_path, "audio/wav"))
    return artifacts
