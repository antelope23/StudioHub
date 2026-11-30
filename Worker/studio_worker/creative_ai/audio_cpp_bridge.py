"""SPEC_V3 single-output audio.cpp Metal adapter shared by the V3 modules."""

from __future__ import annotations

import os
import re
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING

import numpy as np
import soundfile as sf

from .assets import _verify
from .audio import audio_info
from .runtime import (CreativeError, Progress, child_environment, install_artifacts, open_job,
                      read_catalog, run_child, ssd_path, valid_wav)

if TYPE_CHECKING:
    from ..release3.contracts import V3JobContext

_TRACE = re.compile(r"^\[(?:TRACE|TIMING) ts=[^\]]+\] (\S+) (.*)$")


def _fallback(ctx, message):
    ctx.emit(dict(event="warning", code="unsupported_backend", message=message))
    raise CreativeError("unsupported_backend", message)


def _trace_fraction(line):
    match = _TRACE.match(line)
    if match is None:
        return None
    key, value = match.groups()
    if key == "runtime.load.phase":
        return {"inspect": 0.03, "load": 0.06, "loaded": 0.38}.get(value)
    if key.endswith(".weights.upload_progress"):
        try:
            fraction = float(value)
        except ValueError:
            return None
        if 0.0 <= fraction <= 1.0:
            return 0.06 + fraction * 0.30
    if key == "session.wall_ms":
        return 0.9
    return None


def _restore_frame_grid(path, source, sample_rate, hop):
    expected = round(source.frames * sample_rate / source.samplerate)
    with sf.SoundFile(path, mode="r+") as output:
        missing = expected - output.frames
        if output.channels != 1 or not 0 <= missing < hop:
            raise CreativeError("stage_failed", f"Unexpected native output length: {output.frames}/{expected} frames.")
        if missing:
            # The native iSTFT drops its final partial hop. Internal chunk starts
            # are hop-aligned so only the final edge needs padding.
            output.seek(output.frames)
            output.write(np.zeros(missing, dtype=np.float32))


def audio_cpp_bridge(ctx: V3JobContext, *, operation: str, model_id: str, input_path: Path, output_path: Path,
                     reference_path: Path | None = None, request_options=None, on_progress=None) -> Path:
    """Render inside the V3 work directory, raising unsupported_backend to allow fallback.

    For VC/SVC, stage the voice reference at ``ctx.work_dir / 'reference.wav'``.
    The context owns profile admission and the commercial-safe license filter.
    """
    models = read_catalog()["models"]
    model = models.get(model_id) if isinstance(model_id, str) else None
    if model is None or model["backend"] != "metal" or operation not in model["operations"]:
        _fallback(ctx, f"No audio.cpp profile for {operation}/{model_id}.")
    ctx.check_cancelled()
    ssd, work, source = open_job(ctx, input_path)
    binary = ssd_path(ssd, "bin/audio-cli")
    if not binary.is_file() or not os.access(binary, os.X_OK):
        _fallback(ctx, "audio.cpp is unavailable. Run Scripts/setup_audio_cpp.sh to install it on the SSD.")

    directory = ssd_path(ssd, f"models/gguf/{model_id}")
    (remote_file, digest), = model["weights"].items()
    gguf = ssd_path(ssd, directory / "model.gguf")
    if not gguf.is_file():
        gguf = ssd_path(ssd, directory / Path(remote_file).name)
    if not gguf.is_file():
        _fallback(ctx, f"The {model_id} GGUF is unavailable in {directory}.")
    with gguf.open("rb") as file:
        if file.read(4) != b"GGUF":
            _fallback(ctx, f"Invalid GGUF for {model_id} in {directory}.")
    for file in directory.iterdir():
        ssd_path(ssd, file)

    output_path = Path(output_path)
    output = ssd_path(ssd, output_path)
    if (not output_path.is_absolute() or not output.is_relative_to(work) or output == work
            or not output.parent.is_dir() or output.suffix.lower() != ".wav" or output.exists()):
        raise CreativeError("invalid_request", "audio.cpp output must be a new WAV inside the V3 work directory.")

    stage = f"{model['module']}.audio_cpp"
    task = model.get("operation_tasks", {}).get(operation, model["task"])
    options = dict(option.split("=", 1) for option in model.get("request_options", ()))
    options.update(request_options or {})
    extra = [item for key, value in options.items() for item in ("--request-option", f"{key}={value}")]
    if model.get("requires_reference"):
        reference = ssd_path(ssd, reference_path if reference_path is not None else work / "reference.wav")
        if not reference.is_relative_to(work) or not reference.is_file():
            _fallback(ctx, f"The {model_id} profile needs a staged reference.wav.")
        extra.extend(("--voice-ref", str(reference)))

    progress = Progress(ctx)
    report = on_progress if on_progress is not None else lambda fraction: progress.emit(stage, fraction, model=model_id)

    with tempfile.TemporaryDirectory(dir=work, prefix="audio-cpp-") as scratch:
        cwd = Path(scratch)
        partial = cwd / output.name

        def body():
            ctx.check_cancelled()
            status = gguf.stat()
            fingerprint = (gguf, digest, status.st_dev, status.st_ino, status.st_size, status.st_mtime_ns)
            verified = getattr(ctx, "verified_assets", None)
            if verified is None or fingerprint not in verified:
                _verify(ssd_path(ssd, gguf), digest)
                if verified is not None:
                    verified.add(fingerprint)
            source_info = audio_info(source)
            if source_info.format not in {"WAV", "WAVEX", "RF64"}:
                _fallback(ctx, "The audio.cpp profile needs a WAV input.")
            rates = model.get("input_rates_hz")
            if rates and source_info.samplerate not in rates:
                _fallback(ctx, f"The {model_id} audio.cpp profile needs one of these input rates: {rates} Hz.")
            if model.get("requires_reference"):
                audio_info(reference)
            argv = [str(binary), "--task", task, "--family", model["family"], "--model", str(directory),
                    "--backend", "metal", "--audio", str(source), "--out", str(partial), "--out-format", "float32",
                    "--log", "--load-progress", "1", *extra]
            report(0.0)

            def on_line(line):
                print(line, file=sys.stderr)
                fraction = _trace_fraction(line)
                if fraction is not None:
                    report(fraction)

            run_child(argv, cwd=cwd, env=child_environment(ssd.root), ctx=ctx, on_line=on_line)
            out_rate = model.get("sample_rate_hz")
            valid_wav(ssd_path(ssd, partial), sample_rate=out_rate, check_cancelled=ctx.check_cancelled)
            if hop := model.get("output_hop_frames"):
                _restore_frame_grid(partial, source_info, out_rate, hop)
            report(0.98)

        ctx.run_stage(stage, model_id, model["profile_id"], body)
        output, = install_artifacts(ctx, ssd, output.parent, (partial,))
    return output
