"""Render an optional StudioHubPresetJSON v1 on the mix export."""

import json
import math
import re
from pathlib import Path

import numpy as np
import soundfile as sf

from .audio import SAMPLE_RATE, mono_safe, write_wav
from .models import VoiceLabError, check_license, read_json, verify_sha256


def _model_slot(preset, runtime):
    saturation = preset.get("saturation")
    if not isinstance(saturation, dict) or type(saturation.get("enabled")) is not bool:
        raise VoiceLabError("invalid_preset", "A v1 preset requires a valid saturation section.")
    mode = saturation.get("mode")
    if not saturation["enabled"] or mode == "soft_clip":
        return None
    model_id = saturation.get("model_id")
    if mode not in ("nam_a2", "rtneural_s4d") or not isinstance(model_id, str) or not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", model_id):
        raise VoiceLabError("invalid_preset", "Invalid offline saturation model slot.")
    base = runtime.volume.path(Path("models/vocal_strip_rt") / model_id)
    try:
        manifest = read_json(runtime.volume.path(base / "manifest.json"))
        check_license(manifest, runtime.commercial_safe_only)
        if (manifest.get("id"), manifest.get("mode"), manifest.get("sample_rate_hz")) != (model_id, mode, SAMPLE_RATE):
            raise ValueError("Saturation model manifest does not match mode and sample rate.")
        weights = runtime.volume.path(base / manifest["artifact"])
        if weights.parent != base:
            raise ValueError("Saturation weights must be in the model directory.")
        verify_sha256(weights, manifest["sha256"])
    except (OSError, KeyError, ValueError, TypeError) as error:
        if isinstance(error, VoiceLabError):
            raise
        raise VoiceLabError("invalid_preset", str(error)) from error
    return model_id, weights


def render_preset(samples, path, directory, runtime):
    try:
        preset = read_json(path)
        if not isinstance(preset, dict) or type(preset.get("schema_version")) is not int or preset["schema_version"] != 1:
            raise ValueError("post_preset must use StudioHubPresetJSON v1.")
    except (OSError, ValueError) as error:
        raise VoiceLabError("invalid_preset", str(error)) from error
    slot = _model_slot(preset, runtime)
    executable = runtime.optional_executable("bin/studio-preset-render-cli")
    if executable is None:
        raise VoiceLabError("unsupported_backend", "post_preset requires the SSD studio-preset-render-cli.")

    source = write_wav(directory / "preset-input.wav", samples)
    destination = directory / "preset-render.wav"
    copied = directory / "post-preset.json"
    copied.write_text(json.dumps(preset, allow_nan=False), encoding="utf-8")
    command = [executable, "--input", source, "--preset", copied, "--output", destination]
    if slot is None:
        status = runtime.command(command, directory, quiet_stdout=True)
    else:
        model_id, weights = slot
        duration = math.ceil(len(samples) / SAMPLE_RATE)
        profiles = runtime.profiles(model_id, "post_preset", seconds=duration, sample_rate=SAMPLE_RATE, backends=("native",))
        profile = next(profiles, None)
        if profile is None or profile.files.get("executable") != executable.resolve() or profile.files.get("weights") != weights:
            raise VoiceLabError("unsupported_backend", "No matching measured offline saturation profile.")
        status = runtime.ctx.run_stage("voice_lab.post_preset", model_id, profile.id, lambda: runtime.command(
            command, directory, quiet_stdout=True, model_stage=True, budget=profile.budget))
    if status:
        code = "invalid_preset" if status == 2 else "stage_failed"
        raise VoiceLabError(code, f"studio-preset-render-cli exited with code {status}.")

    channels = 1 if samples.ndim == 1 else samples.shape[1]
    frames = sf.info(runtime.volume.path(destination)).frames
    runtime.check_wav(destination, SAMPLE_RATE, frames, channels=channels)
    if frames < len(samples):
        raise VoiceLabError("stage_failed", "Preset render truncated the mix.")
    output, _ = sf.read(destination, dtype="float32")
    if not np.isfinite(output).all():
        raise VoiceLabError("stage_failed", "Preset render contains nonfinite audio.")
    return mono_safe(output) if channels == 2 else output
