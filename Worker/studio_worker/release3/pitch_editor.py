"""HQ Neural Bounce with the Pitch Editor's exact target F0 timeline."""

import math
from dataclasses import replace
from pathlib import Path

import numpy as np
import soundfile as sf

from ..voice_lab.audio import SAMPLE_RATE, normalize, pre_filter, read_mono, write_wav
from ..voice_lab.models import read_json
from ..voice_lab.pipeline import RenderStages, _options
from ..voice_lab.pitch import F0_RATE, mask_f0, sample_f0
from ..voice_lab.stages import Runtime
from ..voice_lab.warp import render_warp, validate_warp_map
from .contracts import V3Artifact, V3Error


def _json(ctx, value, option, code="invalid_request"):
    if not isinstance(value, (str, Path)) or not Path(value).is_absolute():
        raise V3Error(code, f"{option} must be an absolute SSD JSON path.")
    try:
        return read_json(ctx.ssd.path(value))
    except (OSError, ValueError) as exc:
        raise V3Error(code, f"Cannot read {option}: {exc}") from exc


def _finite(value):
    try:
        return type(value) in (int, float) and math.isfinite(value)
    except OverflowError:
        return False


def _curve(data, duration):
    if not isinstance(data, list) or not data:
        raise V3Error("invalid_request", "pitch_curve must contain at least one point.")
    previous = -1.0
    for point in data:
        if not isinstance(point, dict) or set(point) != {"src_sec", "semitones"}:
            raise V3Error("invalid_request", "A pitch point needs src_sec and semitones.")
        t, shift = point["src_sec"], point["semitones"]
        if not _finite(t) or not _finite(shift) or not 0 <= t <= duration or t <= previous:
            raise V3Error("invalid_request", "Pitch times must increase within the source audio.")
        previous = t
    if data[0]["src_sec"] != 0:
        raise V3Error("invalid_request", "pitch_curve must start at zero.")
    return ([point["src_sec"] for point in data], [point["semitones"] for point in data])


def _pitch(ctx, options, source_duration, frames):
    curve_path = options.get("pitch_curve")
    curve = _curve(_json(ctx, curve_path, "pitch_curve"), source_duration)
    f0_path = options.get("modified_f0", Path(curve_path).with_name("modified-f0.json"))
    data = _json(ctx, f0_path, "modified_f0")
    keys = ("timestamps", "pitch_hz", "confidence")
    if not isinstance(data, dict) or any(not isinstance(data.get(key), list) for key in keys):
        raise V3Error("invalid_request", "modified_f0 needs timestamps, pitch_hz and confidence arrays.")
    times, frequency, confidence = (data[key] for key in keys)
    if (not times or len(times) != len(frequency) or len(times) != len(confidence)
            or any(not _finite(t) or not 0 <= t <= source_duration for t in times)
            or any(a >= b for a, b in zip(times, times[1:]))
            or any(not _finite(f) or not 0 <= f < SAMPLE_RATE / 2 for f in frequency)
            or any(not _finite(c) or not 0 <= c <= 1 for c in confidence)):
        raise V3Error("invalid_request", "The edited F0 timeline must be finite and ordered within the source WAV.")
    target = mask_f0(frequency, confidence)
    if not target.any():
        raise V3Error("invalid_request", "The edited F0 timeline contains no confident voiced notes.")
    grid = np.arange((frames + SAMPLE_RATE // F0_RATE - 1) // (SAMPLE_RATE // F0_RATE)) / F0_RATE
    original = np.zeros_like(target)
    voiced = target > 0
    log_source = np.log2(target[voiced].astype(np.float64)) - np.interp(times, *curve)[voiced] / 12
    if not np.all((log_source >= 0) & (log_source < math.log2(SAMPLE_RATE / 2))):
        raise V3Error("invalid_request", "The pitch trajectory is incompatible with the edited F0 samples.")
    original[voiced] = np.exp2(log_source)
    return sample_f0(target, times, grid), sample_f0(original, times, grid)


def _warp(ctx, path, info, frames):
    warp = _json(ctx, path, "warp_map", "invalid_warp_map")
    try:
        # Validate the source-time map on the original WAV grid first. A rounded
        # 48 kHz resample can be a fraction of one sample shorter at the endpoint.
        validate_warp_map(warp, info.frames, info.samplerate)
        duration = frames / SAMPLE_RATE
        mapped = [dict(anchor, src_sec=min(anchor["src_sec"], duration)) for anchor in warp]
        validate_warp_map(mapped, frames)
        return mapped
    except (ValueError, OverflowError) as exc:
        raise V3Error("invalid_warp_map", str(exc)) from exc


def run(request, ctx):
    options = request.options
    if "pitch_curve" not in options:
        raise V3Error("invalid_request", "HQ Neural Bounce requires pitch_curve and modified_f0 JSON.")
    source = read_mono(request.input)
    info = sf.info(request.input)
    if info.format not in {"WAV", "WAVEX", "RF64"}:
        raise V3Error("invalid_request", "HQ Neural Bounce requires a mono or stereo WAV source.")
    ctx.emit({"event": "progress", "stage": "prepare", "progress": 0.02})
    target, original = _pitch(ctx, options, info.duration, len(source))
    warp = _warp(ctx, options["warp_map"], info, len(source)) if "warp_map" in options else None

    runtime = Runtime(ctx, request.commercial_safe_only)
    model = _options(replace(request, options={"model_id": "soulx-singer-svc", "reference": str(request.input)}), runtime)
    voice, = model.voices
    work = ctx.work_dir / "neural-bounce"
    work.mkdir()
    stages = RenderStages(runtime, model, work)
    filtered = pre_filter(source)
    reference, f0, _ = stages._prepare_reference(filtered, original, voice.model.sample_rate_hz, work / "reference")
    ctx.emit({"event": "progress", "stage": "neural_render", "progress": 0.12})
    samples = stages.convert(voice, normalize(filtered), target, {"reference": reference, "reference_f0": f0},
                             work, random_seed=model.seed, adapted=None)
    if warp is not None:
        ctx.emit({"event": "progress", "stage": "warp", "progress": 0.9})
        samples = render_warp(samples, warp, 0, work, runtime)
    output = write_wav(work / "pitch_bounce.wav", samples)
    ctx.check_cancelled()
    return [V3Artifact("pitch_bounce", output, "audio/wav")]
