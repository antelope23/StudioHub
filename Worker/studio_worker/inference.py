"""One model per process. Both backends infer a single window at a time."""

import gc
import json
import math
import os
import re
import sys
import time
from contextlib import ExitStack, nullcontext
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import soundfile as sf

from .audio import SAMPLE_RATE, float_wav
from .models import read_config


@dataclass(frozen=True)
class Quality:
    mode: str
    precision: str
    overlap: int
    tta: bool

    @classmethod
    def preview(cls):
        return cls("balanced", "float16", 2, False)

    @classmethod
    def from_request(cls, mode="balanced", tta=False):
        if mode not in ("balanced", "ultra"):
            raise ValueError("quality must be balanced or ultra.")
        if type(tta) is not bool:
            raise ValueError("tta must be a boolean.")
        if tta and mode != "ultra":
            raise ValueError("TTA is available in Ultra mode.")
        if mode == "balanced":
            return cls(mode, "float16", 4, False)
        return cls(mode, "float32", 8, tta)


def stem_name(name):
    return re.sub(r"[^a-z0-9]+", "_", name.casefold()).strip("_")


def _window_prediction(infer, chunk, stems, tta, clear_cache):
    values = {}
    passes = ((False, False), (True, False), (False, True)) if tta else ((False, False),)
    for swap, negate in passes:
        transformed = chunk[:, ::-1].copy() if swap else chunk
        result = infer(-transformed if negate else transformed)
        for stem in stems:
            value = np.asarray(result[stem], dtype=np.float32)
            if value.shape != chunk.shape or not np.isfinite(value).all():
                raise ValueError(f"Invalid samples returned for {stem}: {value.shape}")
            if swap:
                value = value[:, ::-1]
            weight = (-1 if negate else 1) / len(passes)
            if stem in values:
                values[stem] += value * weight
            else:
                values[stem] = value * weight
        del result
        clear_cache()
    return values


def separate_windows(source, directory, stems, chunk_size, quality, infer, clear_cache, on_chunk=None):
    """Overlap-add on a rolling buffer so track length never determines model RAM."""
    hop = max(1, chunk_size // quality.overlap)
    window = np.hamming(chunk_size).astype(np.float32)
    overlap = np.zeros((len(stems), chunk_size, 2), dtype=np.float32)
    counts = np.zeros(chunk_size, dtype=np.float32)
    with ExitStack() as stack:
        mix = stack.enter_context(sf.SoundFile(source))
        outputs = [stack.enter_context(float_wav(directory / f"{stem}.wav")) for stem in stems]
        chunks = 1 + math.ceil(max(0, mix.frames - chunk_size) / hop)
        started = time.monotonic()
        completed = 0
        start = 0
        while start < mix.frames:
            mix.seek(start)
            block = mix.read(chunk_size, dtype="float32", always_2d=True)
            count = len(block)
            chunk = np.pad(block, ((0, chunk_size - count), (0, 0))) if count < chunk_size else block
            prediction = _window_prediction(infer, chunk, stems, quality.tta, clear_cache)
            for index, stem in enumerate(stems):
                overlap[index, :count] += prediction[stem][:count] * window[:count, None]
            counts[:count] += window[:count]
            last = start + count == mix.frames
            ready = count if last else hop
            for index, output in enumerate(outputs):
                output.write(overlap[index, :ready] / counts[:ready, None])
            completed += 1
            if on_chunk is not None:
                elapsed = time.monotonic() - started
                on_chunk(completed, chunks, elapsed / completed * (chunks - completed))
            if last:
                break
            overlap[:, :-hop] = overlap[:, hop:]
            overlap[:, -hop:] = 0
            counts[:-hop] = counts[hop:]
            counts[-hop:] = 0
            start += hop


def _mlx_predictor(mx, spec, config, stems, quality):
    from mlx_audio_separator.separator.models.mdxc.loader import load_mdxc_model
    from mlx_audio_separator.separator.models.roformer.loader import (
        convert_torch_to_mlx_weights,
        create_bs_roformer_mlx,
    )

    architecture = spec["architecture"]
    config["is_roformer"] = architecture.endswith("roformer")
    if spec["id"] == "bs-roformer-sw-fp16":
        # The published FP16 tensors use the training layout. Translate names
        # with the pinned separator's converter before validating every weight.
        model = create_bs_roformer_mlx(config)
        weights = convert_torch_to_mlx_weights(mx.load(spec["weights"]))
        model.load_weights(list(weights.items()), strict=True)
        del weights
    else:
        model, _ = load_mdxc_model(spec["weights"], config)

    if architecture == "mel_band_roformer":
        model.match_input_audio_length = True
    # MDX23C's spectral network produces non-finite masks in FP16, including
    # with normal-level drum input. Its configured windows still run batch-one.
    dtype = mx.float16 if quality.precision == "float16" and architecture != "mdx23c" else mx.float32
    model.set_dtype(dtype)
    if dtype == mx.float16:
        # Keep the waveform and spectral transforms in FP32. The tensor
        # projections and nonlinear network operate at the requested precision.
        forward = model._forward_model
        model._forward_model = lambda stft, stem_idx=None: forward(stft.astype(dtype), stem_idx=stem_idx)

    training = config["training"]
    instruments = tuple(stem_name(name) for name in training["instruments"])
    target = training.get("target_instrument")
    target_index = None
    if not target and len(stems) == 1 and hasattr(model, "set_target_stem"):
        target_index = instruments.index(stems[0])
        model.set_target_stem(target_index)
    if target:
        predicted = (stem_name(target),)
    elif target_index is not None:
        predicted = stems
    else:
        predicted = instruments
    model.eval()

    def forward_chunk(chunk):
        output = model(mx.array(chunk.T[None, ...], dtype=mx.float32))
        mx.eval(output)
        audio = np.asarray(output[0], dtype=np.float32)
        if audio.ndim == 2:
            audio = audio[None, :, :]
        if audio.shape != (len(predicted), chunk.shape[1], len(chunk)):
            raise ValueError(f"Unexpected shape from {spec['id']}: {audio.shape}")
        tracks = {stem: audio[index].T for index, stem in enumerate(predicted)}
        if target and len(instruments) == 2:
            secondary = next(stem for stem in instruments if stem != predicted[0])
            if secondary in stems:
                tracks[secondary] = chunk - tracks[predicted[0]]
        return tracks

    if config["audio"].get("num_channels") != 1 and config["model"].get("stereo") is not False:
        return forward_chunk

    def mono_predictor(chunk):
        left = forward_chunk(chunk[:, :1])
        right = forward_chunk(chunk[:, 1:])
        return {stem: np.column_stack((left[stem], right[stem])) for stem in stems}

    return mono_predictor


def _pymss_predictor(spec, config, stems, quality, chunk_size):
    from pymss import MSSeparator

    scope = nullcontext()
    if spec["architecture"] == "apollo":
        import torch

        scope = torch.serialization.safe_globals([torch.torch_version.TorchVersion])
    with scope:
        separator = MSSeparator(
            model_type=spec["architecture"], model_path=spec["weights"], config_path=spec["config"],
            device="mlx", use_tta=False,
            inference_params={
                "batch_size": 1, "chunk_size": chunk_size, "overlap_size": 0,
                "mps_model_compute_dtype": quality.precision,
                "use_amp": False, "normalize": False,
            },
        )
    if quality.precision == "float16" and getattr(separator.model, "mps_model_backend", None) != "mlx_full":
        raise RuntimeError(f"{spec['id']} could not start MLX FP16 inference.")
    original_names = {stem_name(name): name for name in config["training"]["instruments"]}
    selected = [original_names[stem] for stem in stems]

    def predict(chunk):
        tracks = separator.separate(chunk.T, pbar=False, stems=selected)
        return {stem_name(stem): track for stem, track in tracks.items()}

    return predict


def infer_model(mx, spec, on_chunk=None):
    quality = Quality.preview() if spec.get("preview") else Quality.from_request(spec["quality"], spec["tta"])
    config = read_config(Path(spec["config"]))
    audio = config["audio"]
    if audio["sample_rate"] != SAMPLE_RATE:
        raise ValueError(f"{spec['id']} must use a {SAMPLE_RATE} Hz model configuration.")
    instruments = tuple(stem_name(stem) for stem in config["training"]["instruments"])
    stems = tuple(spec["stems"]) if spec["stems"] else instruments
    if not stems or not all(stems) or len(set(stems)) != len(stems) or set(stems) - set(instruments):
        raise ValueError(f"{spec['id']} cannot provide stems {stems}; available: {instruments}")
    settings = config.get("inference", {})
    default_size = 6 * SAMPLE_RATE
    chunk_size = int(settings.get("chunk_size") or audio.get("chunk_size") or default_size)
    # Limit attention memory for long-context RoFormer models on the 16 GB target.
    # MDX23C is normally smaller and uses its exact configured STFT shape.
    if spec["architecture"] != "mdx23c":
        chunk_size = min(chunk_size, default_size)
    if not 32 <= chunk_size <= 8 * SAMPLE_RATE:
        raise ValueError(f"Unsupported inference window for {spec['id']}: {chunk_size}")
    if spec["backend"] == "mlx":
        predict = _mlx_predictor(mx, spec, config, stems, quality)
    else:
        predict = _pymss_predictor(spec, config, stems, quality, chunk_size)
    separate_windows(
        Path(spec["input"]), Path(spec["output"]), stems, chunk_size, quality, predict, mx.clear_cache, on_chunk,
    )


def main():
    os.environ.update({
        "MLX_ENABLE_AMP": "0", "MLX_ENABLE_COMPILE": "0",
        "MLX_SAVE_SAFETENSORS": "0", "TORCH_FORCE_WEIGHTS_ONLY_LOAD": "1",
        # The fused norm accumulates in FP32 even with FP16 input.
        "MLX_AUDIO_SEPARATOR_ROFORMER_FAST_NORM": "1",
    })
    os.environ.pop("MLX_FIXED_CHUNK_SAMPLES", None)
    import mlx.core as mx

    # Aggressive allocation-cache policy for both libraries, including TTA.
    mx.set_cache_limit(0)
    with os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1) as protocol:
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

        def on_chunk(completed, total, eta):
            print(json.dumps([completed, total, eta], allow_nan=False), file=protocol, flush=True)

        try:
            infer_model(mx, json.load(sys.stdin), on_chunk)
        finally:
            gc.collect()
            mx.clear_cache()


if __name__ == "__main__":
    main()
