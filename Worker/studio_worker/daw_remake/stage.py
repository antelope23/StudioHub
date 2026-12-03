"""Internal batch-one subprocess entry point. The parent owns publication."""

import json
import os
import sys
from contextlib import contextmanager
from pathlib import Path

from ..release3.runtime import clear_model_caches, is_allocation_failure
from ..vocal_align.runtime import stage_memory
from .runtime import MEMORY_EXIT, RemakeError


def _mlx():
    os.environ.update({
        "MLX_ENABLE_AMP": "0", "MLX_ENABLE_COMPILE": "0", "MLX_SAVE_SAFETENSORS": "0",
        "MLX_USE_FAST_SDP": "1", "MLX_AUDIO_SEPARATOR_ROFORMER_FAST_NORM": "1",
        "MLX_AUDIO_SEPARATOR_ROFORMER_COMPILE_FULLGRAPH": "0", "TORCH_FORCE_WEIGHTS_ONLY_LOAD": "1",
    })
    os.environ.pop("MLX_FIXED_CHUNK_SAMPLES", None)
    import mlx.core as mx

    mx.set_cache_limit(0)
    return mx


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


@contextmanager
def _bounded_harmonix(mx, check, tile_frames=1024):
    """Bound intermediate FFT and CNN activations inside the isolated Harmonix CLI."""
    import numpy as np
    from allin1_mlx import spectrogram
    from allin1_mlx.models.allinone_mlx import AllInOneBlockMLX, AllInOneEmbeddingsMLX

    def tiles(frames, context, render):
        pieces = []
        for start in range(0, frames, tile_frames):
            stop = min(start + tile_frames, frames)
            left = max(0, start - context)
            right = min(frames, stop + context)
            piece = render(left, right)[:, start - left:stop - left]
            mx.eval(piece)
            check()
            pieces.append(piece)
        return mx.concatenate(pieces, axis=1)

    def spectrogram_tiles(original):
        def transformed(signals, sample_rate, return_mx=False):
            hop, remainder = divmod(sample_rate, spectrogram._SPEC_FPS)
            if not signals or remainder or len(signals[0]) <= hop * tile_frames:
                return original(signals, sample_rate, return_mx=return_mx)
            frames = (len(signals[0]) + hop - 1) // hop
            half_window = spectrogram._SPEC_FRAME_SIZE // 2
            context = (half_window + hop - 1) // hop

            def render(left, right):
                samples = [track[left * hop:right * hop] for track in signals]
                return original(samples, sample_rate, return_mx=True)

            result = tiles(frames, context, render)
            return result if return_mx else np.asarray(result)
        return transformed

    reference = spectrogram._mlx_log_spectrogram_batch
    fast = spectrogram._mlx_log_spectrogram_fast_batch
    embedding = AllInOneEmbeddingsMLX.__call__
    block = AllInOneBlockMLX.__call__

    def embed(layer, samples):
        # Two time convolutions of width three need two real frames on each side.
        return tiles(samples.shape[1], 2, lambda left, right: embedding(layer, samples[:, left:right]))

    def encode(layer, samples, output_attentions=None):
        result = block(layer, samples, output_attentions)
        # Dilated attention must see the complete timeline, including distant downbeats.
        mx.eval(result[0])
        check()
        return result

    try:
        spectrogram._mlx_log_spectrogram_batch = spectrogram_tiles(reference)
        spectrogram._mlx_log_spectrogram_fast_batch = spectrogram_tiles(fast)
        AllInOneEmbeddingsMLX.__call__ = embed
        AllInOneBlockMLX.__call__ = encode
        yield
    finally:
        AllInOneBlockMLX.__call__ = block
        AllInOneEmbeddingsMLX.__call__ = embedding
        spectrogram._mlx_log_spectrogram_fast_batch = fast
        spectrogram._mlx_log_spectrogram_batch = reference


def _harmonix(mx, payload, check):
    from ..drum_to_midi import allin1_cli

    sys.argv = ["allin1-mlx",
                "--model", "harmonix-fold0", "--mlx-batch-size", "1",
                "--no-multiprocess", "--no-ensemble-parallel", "--no-mlx-in-memory", "--no-mlx-compile",
                "--mlx-weights-dir", payload["weights"], "--out-dir", payload["output"],
                "--stems-dir", payload["stems"], payload["source"]]
    with _bounded_harmonix(mx, check):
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
    parent = os.getppid()
    mx = None
    try:
        uses_mlx = name in {"roformer", "drumsep", "convert", "harmonix"}
        if uses_mlx:
            mx = _mlx()
        memory = stage_memory(RemakeError)

        def check(force=False):
            memory.check(force=force, peer_pid=parent)

        check()
        if uses_mlx:
            if name == "convert":
                _convert(payload)
            elif name == "harmonix":
                _harmonix(mx, payload, check)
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
            clear_model_caches(mx=mx)
    return 0


if __name__ == "__main__":
    sys.exit(main())
