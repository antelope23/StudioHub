"""Internal batch-one subprocess entry point. The parent owns publication."""

import gc
import json
import os
import sys
import time
from pathlib import Path

from ..release3.runtime import CRITICAL_PRESSURE, MODEL_MEMORY_TARGET, is_allocation_failure, pressure, stage_footprint
from .runtime import MEMORY_EXIT, RemakeError


def _checkpoint(physical_target, *, mx=None, metal_target=0):
    next_sample = 0.0

    def check(force=False):
        nonlocal next_sample
        now = time.monotonic()
        if force or now >= next_sample:
            next_sample = now + 0.04
            if pressure() >= CRITICAL_PRESSURE:
                raise RemakeError("memory_budget_exceeded", "macOS reports critical memory pressure.")
            physical = stage_footprint(os.getpid())[0]
            if physical >= physical_target or (mx is not None and mx.get_active_memory() >= metal_target):
                gc.collect()
                if mx is not None:
                    mx.clear_cache()

    return check


def _mlx(limit):
    os.environ.update({
        "MLX_ENABLE_AMP": "0", "MLX_ENABLE_COMPILE": "0", "MLX_SAVE_SAFETENSORS": "0",
        "MLX_USE_FAST_SDP": "1", "MLX_AUDIO_SEPARATOR_ROFORMER_FAST_NORM": "1",
        "MLX_AUDIO_SEPARATOR_ROFORMER_COMPILE_FULLGRAPH": "0", "TORCH_FORCE_WEIGHTS_ONLY_LOAD": "1",
    })
    os.environ.pop("MLX_FIXED_CHUNK_SAMPLES", None)
    import mlx.core as mx

    metal_target = min(limit, MODEL_MEMORY_TARGET, mx.device_info()["max_recommended_working_set_size"])
    mx.set_memory_limit(metal_target)
    mx.set_cache_limit(0)
    mx.reset_peak_memory()
    return mx, _checkpoint(min(limit, MODEL_MEMORY_TARGET), mx=mx, metal_target=metal_target)


def _materialize_mdx_blocks(mx, check):
    from mlx_audio_separator.separator.models.mdxc.tfc_tdf_v3_mlx import TfcTdfStackMLX

    forward = TfcTdfStackMLX.__call__

    def materialized(block, samples):
        prediction = forward(block, samples)
        # Bound the lazy activation graph to one stack. The original weights,
        # layer math and FP32 spectral path stay unchanged.
        mx.eval(prediction)
        check()
        return prediction

    TfcTdfStackMLX.__call__ = materialized


def _separate(mx, payload, check):
    import yaml

    from ..inference import infer_model
    from ..models import read_config

    if payload["architecture"] == "mdx23c" and payload["materialize_mdx_blocks"]:
        _materialize_mdx_blocks(mx, check)
    config = read_config(Path(payload["config"]))
    settings = config.setdefault("inference", {})
    original_limit = settings.get("chunk_size") or config["audio"].get("chunk_size") or 6 * 44_100
    settings["chunk_size"] = min(original_limit, payload["max_frames"])
    settings["batch_size"] = 1
    adjusted = Path.cwd() / "model.yaml"
    adjusted.write_text(yaml.safe_dump(config), encoding="utf-8")
    infer_model(mx, {**payload, "config": str(adjusted), "quality": "balanced", "tta": False, "preview": True},
                lambda *_: check())


def _convert(payload):
    from ..models import convert_checkpoint, read_config

    convert_checkpoint(Path(payload["weights"]), read_config(Path(payload["config"])), payload["architecture"],
                       Path(payload["output"]))


def _harmonix(payload):
    from ..drum_to_midi import allin1_cli

    sys.argv = ["allin1-mlx",
                "--model", "harmonix-fold0", "--mlx-batch-size", "1",
                "--no-multiprocess", "--no-ensemble-parallel", "--no-mlx-in-memory", "--no-mlx-compile",
                "--mlx-weights-dir", payload["weights"], "--out-dir", payload["output"],
                "--stems-dir", payload["stems"], payload["source"]]
    allin1_cli()


def _cpu(stage, payload, check):
    source, output = (Path(payload[key]) for key in ("source", "output"))
    if stage == "decode":
        from ..audio import prepare_audio

        prepare_audio(source, output)
        return
    if stage == "beat_grid":
        from .beat_analysis import analyze

        data = analyze(source, payload["bpm"], payload["beat_offset"], payload["track"])
    elif stage == "swiftf0":
        from .transcription import swiftf0_notes

        data = swiftf0_notes(source, check)
    elif stage == "basic_pitch":
        from .transcription import basic_pitch_notes

        data = basic_pitch_notes(source, Path(payload["weights"]), check)
    else:
        raise ValueError(f"Unknown DAW Remake stage: {stage}")
    output.write_text(json.dumps(data, allow_nan=False), encoding="utf-8")


def main():
    name, request = sys.argv[1:]
    payload = json.loads(Path(request).read_text(encoding="utf-8"))
    limit = int(os.environ["STUDIOHUB_REMAKE_STAGE_BYTES"])
    check = _checkpoint(min(limit, MODEL_MEMORY_TARGET))
    mx = None
    try:
        if name in {"roformer", "drumsep", "convert", "harmonix"}:
            mx, check = _mlx(limit)
            if name == "convert":
                _convert(payload)
            elif name == "harmonix":
                _harmonix(payload)
            else:
                _separate(mx, payload, check)
        else:
            _cpu(name, payload, check)
        check(force=True)
    except Exception as exc:
        if not isinstance(exc, RemakeError) and not is_allocation_failure(exc):
            raise
        print(str(exc), file=sys.stderr)
        return MEMORY_EXIT
    finally:
        if mx is not None:
            gc.collect()
            mx.clear_cache()
    return 0


if __name__ == "__main__":
    sys.exit(main())
