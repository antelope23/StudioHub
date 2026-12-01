"""Dispatch V3 jobs and publish their validated artifacts with one rename."""

import json
import os
import shutil
from contextlib import nullcontext
from dataclasses import replace
from importlib import import_module
from pathlib import Path
from uuid import uuid4

from .contracts import V3Error, V3JobContext, V3Request


ROUTES = {
    "vocal_rescue": "suno_rescue", "suno_rescue": "suno_rescue",
    "auto_aligner": "vocal_align", "vocal_align": "vocal_align",
    "voice_lab": "voice_lab", "mix_matcher": "mix_matcher", "creative_ai": "creative_ai",
    "pitch_editor": "release3.pitch_editor", "daw_remake": "daw_remake",
}


def _parse(request):
    identifier = request.get("id")
    if not isinstance(identifier, str) or not identifier.strip():
        raise V3Error("invalid_request", "A V3 request needs a nonempty string id.")
    module = request.get("module")
    if not isinstance(module, str) or module not in ROUTES:
        raise V3Error("invalid_request", f"Unknown V3 module: {module!r}.")
    options = request.get("options")
    commercial = request.get("commercial_safe_only", False)
    if not isinstance(options, dict) or type(commercial) is not bool:
        raise V3Error("invalid_request", "V3 options must be an object and commercial_safe_only must be a boolean.")
    raw_input = request.get("input")
    if not isinstance(raw_input, str) or not Path(raw_input).is_absolute():
        raise V3Error("invalid_request", "V3 input must be an absolute audio path.")
    try:
        source = Path(raw_input).resolve(strict=True)
        if not source.is_file():
            raise FileNotFoundError(source)
    except (OSError, ValueError, RuntimeError) as exc:
        raise V3Error("invalid_request", f"Input audio cannot be opened: {raw_input}.") from exc
    return V3Request(identifier, module, source, options, commercial)


def _stage_creative_input(request, ctx):
    if request.module != "creative_ai" or request.input.is_relative_to(ctx.ssd_root):
        return request
    # Creative model subprocesses only open audio inside the guarded SSD tree.
    cached = ctx.work_dir / f"creative-input{request.input.suffix}"
    with request.input.open("rb") as source, cached.open("xb") as target:
        for block in iter(lambda: source.read(1_048_576), b""):
            ctx.check_cancelled()
            target.write(block)
    return replace(request, input=cached)


def _invalid_constant(value):
    raise ValueError(f"Unexpected JSON constant: {value}.")


def _publish(ctx, artifacts, destination):
    from ..creative_ai.audio import audio_info, resample_file
    from ..creative_ai.runtime import valid_wav

    if not artifacts:
        raise V3Error("stage_failed", "The V3 job returned no artifacts.")
    pending = ctx.ssd.path(ctx.work_dir / ".publish")
    pending.mkdir()
    result = []
    for artifact in artifacts:
        ctx.check_cancelled()
        raw_path = Path(artifact.path)
        if not raw_path.is_absolute():
            raise V3Error("stage_failed", "A V3 artifact must be a file inside the job directory.")
        try:
            source = ctx.ssd.path(raw_path)
        except ValueError as exc:
            raise V3Error("stage_failed", str(exc)) from exc
        if not source.is_relative_to(ctx.work_dir) or not source.is_file():
            raise V3Error("stage_failed", "A V3 artifact must be a file inside the job directory.")
        if not isinstance(artifact.role, str) or not artifact.role.strip():
            raise V3Error("stage_failed", "A V3 artifact is missing its role.")
        target = pending / source.name
        if target.exists():
            raise V3Error("stage_failed", f"Duplicate V3 artifact filename: {source.name}.")
        if artifact.media_type == "audio/wav" and source.suffix.lower() == ".wav":
            background_music = ctx.request.module == "creative_ai" and artifact.role == "background_music"
            if background_music and audio_info(source).samplerate == 44_100:
                valid_wav(source, sample_rate=44_100, channels=2, check_cancelled=ctx.check_cancelled)
                resample_file(source, target, 48_000, ctx.check_cancelled)
                source = target
            valid_wav(source, sample_rate=48_000, channels=2 if background_music else None,
                      check_cancelled=ctx.check_cancelled)
        elif artifact.media_type == "application/json" and source.suffix.lower() == ".json":
            try:
                json.loads(source.read_text(encoding="utf-8"), parse_constant=_invalid_constant)
            except ValueError as exc:
                raise V3Error("stage_failed", f"Invalid JSON artifact: {source.name}.") from exc
        else:
            raise V3Error("stage_failed", f"Unsupported V3 artifact type: {artifact.media_type!r}.")
        if source != target:
            os.link(source, target)
        result.append({"role": artifact.role, "path": str(destination / target.name), "media_type": artifact.media_type})
    ctx.check_cancelled()
    pending.rename(ctx.ssd.path(destination))
    try:
        ctx.check_cancelled()
    except V3Error:
        _remove(ctx.ssd, destination)
        raise
    return {"output_dir": str(destination), "artifacts": result}


def _remove(ssd, directory):
    try:
        directory = ssd.path(directory)
    except (OSError, ValueError):
        return
    shutil.rmtree(directory, ignore_errors=True)


def run_job(raw_request, ssd, emit, check_cancelled, *, supervise_disk=False, on_remake_result=None):
    request = _parse(raw_request)
    check_cancelled()
    if request.module == "daw_remake":
        # The manifest and the MIDI/WAV kit need to be published in one rename.
        from ..daw_remake import result_payload, run_remake

        def publish(path):
            on_remake_result(result_payload(path))

        manifest = run_remake(request.input, options=request.options, ssd=ssd, emit=emit,
                              check_cancelled=check_cancelled, supervise_disk=supervise_disk,
                              on_publish=publish if on_remake_result is not None else None)
        return result_payload(manifest) if on_remake_result is None else None
    with ssd.temporary_workspace():
        return _run_job(request, ssd, emit, check_cancelled, supervise_disk=supervise_disk)


def _run_job(request, ssd, emit, check_cancelled, *, supervise_disk):
    try:
        jobs, outputs = (ssd.path(relative) for relative in ("tmp/v3", "outputs/v3"))
        for directory in (jobs, outputs):
            directory.mkdir(parents=True, exist_ok=True)
    except (OSError, ValueError) as exc:
        raise V3Error("ssd_unavailable", str(exc)) from exc

    job_uuid = str(uuid4())
    work = ssd.path(jobs / job_uuid)
    destination = ssd.path(outputs / job_uuid)
    if supervise_disk:
        from ..suno_rescue.macos import supervise

        supervisor = supervise(ssd)
    else:
        supervisor = nullcontext()

    with supervisor as disk:
        def checkpoint():
            if disk is not None:
                try:
                    disk.check()
                except (OSError, ValueError, RuntimeError) as exc:
                    raise V3Error("ssd_unavailable", str(exc)) from exc
            check_cancelled()

        work.mkdir(mode=0o700)
        ctx = V3JobContext(request, ssd, work, emit, checkpoint, supervisor=disk)
        try:
            request = _stage_creative_input(request, ctx)
            runner = import_module(f"..{ROUTES[request.module]}", __package__).run
            return _publish(ctx, runner(request, ctx), destination)
        finally:
            _remove(ssd, work)
