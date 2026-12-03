"""Batch-one adapters for the local Suno Rescue checkpoints."""

import gc
import math
import traceback
from pathlib import Path

import numpy as np

from ..inference import stem_name
from ..models import read_config
from .audio import STUDIO_RATE, limit_bandwidth, overlap_add
from .catalog import APOLLO_ORIGINAL
from .runtime import BackendError
from .universr_block import limit_activations


def _state_dict(torch, path):
    state = torch.load(path, map_location="cpu", weights_only=True)
    for key in ("state", "state_dict", "model_state_dict", "model"):
        if key in state:
            return state[key]
    return state


def roformer_network_precision(mx, model):
    # The separator computes STFT before this call, then applies the result
    # as a complex64 mask and does iSTFT with the original fp32 waveform size.
    model.set_dtype(mx.float16)
    forward = model._forward_model

    def predict_mask(spectrum, stem_idx=None):
        return forward(spectrum.astype(mx.float16), stem_idx=stem_idx).astype(mx.float32)

    model._forward_model = predict_mask


def _mlx_roformer(spec, mx, torch, config):
    import mlx.nn as nn
    from mlx.utils import tree_map
    from mlx_audio_separator.separator.models.roformer.bs_roformer import L2Norm
    from mlx_audio_separator.separator.models.roformer.loader import (
        convert_torch_to_mlx_weights, create_bs_roformer_mlx,
    )

    weights = convert_torch_to_mlx_weights(_state_dict(torch, spec["weights"]))
    model = create_bs_roformer_mlx(config)
    model.load_weights(list(weights.items()), strict=True)
    del weights
    # The checkpoint learns x / ||x||₂ * sqrt(width) * weight. The 0.1.20
    # fast L2Norm multiplies RMS-normalized audio by sqrt(width) a second time.
    # MLX RMSNorm already includes this factor and accumulates squares in fp32.
    def trained_norm(layer):
        if not isinstance(layer, L2Norm):
            return layer
        width = layer.weight.shape[0]
        norm = nn.RMSNorm(width, eps=layer.eps ** 2 / width)
        norm.weight = layer.weight
        return norm

    model.update_modules(tree_map(trained_norm, model.leaf_modules(), is_leaf=nn.Module.is_module))
    # Grouped projection computes its own fp16 norm, bypassing these layers.
    model.band_split.use_grouped = False
    roformer_network_precision(mx, model)
    model.eval()
    mx.eval(model.parameters())
    return model


def apollo_attention(mx, forward, module, features, dtype, token_budget=16_000):
    """Limit temporary allocations across Apollo's independent attention sequences."""
    mx.eval(features)
    stride = max(1, token_budget // features.shape[-1])
    tiles = []
    for offset in range(0, features.shape[0], stride):
        tile = forward(module, features[offset:offset + stride], dtype)
        mx.eval(tile)
        tiles.append(tile)
    output = mx.concatenate(tiles, axis=0)
    mx.eval(output)
    return output


def load_model(spec, mx, torch):
    backend = spec["backend"]
    if backend == "universr-cpu":
        try:
            from universr import UniverSR
        except ImportError as exc:
            raise RuntimeError("UniverSR and its dependencies are required in the SSD Python environment.") from exc
        model = UniverSR.from_pretrained(str(Path(spec["weights"]).parent), device="cpu").float().eval()
        limit_activations(torch, model)
        return model
    if backend == "mossformer-mlx":
        try:
            from mlx_audio.sts.models.mossformer2_se import MossFormer2SEModel
        except ImportError as exc:
            raise RuntimeError("mlx-audio with MossFormer2 SE is required in the SSD Python environment.") from exc
        model = MossFormer2SEModel.from_pretrained(str(Path(spec["weights"]).parent))
        model.set_dtype(mx.float32)
        model.eval()
        mx.eval(model.parameters())
        return model

    config = read_config(Path(spec["config"]))
    if backend == "apollo-mlx":
        from pymss_core.modules import apollo_mlx
        from pymss_core.modules.look2hear.apollo import Apollo

        model_args = dict(config["model"])
        model_args.pop("_target_", None)
        if (model_args["sr"] != spec["sample_rate"]
                or config.get("audio", {}).get("sample_rate", model_args["sr"]) != spec["sample_rate"]):
            raise ValueError(f"Unexpected model sample rate for {spec['id']}.")

        allowed_globals = [torch.torch_version.TorchVersion]
        if spec["id"] == APOLLO_ORIGINAL:
            # The pinned upstream archive includes OmegaConf training metadata.
            from collections import defaultdict
            from typing import Any

            from omegaconf import DictConfig, ListConfig
            from omegaconf.base import ContainerMetadata, Metadata
            from omegaconf.nodes import AnyNode

            allowed_globals.extend([DictConfig, ListConfig, ContainerMetadata, Metadata, AnyNode,
                                    defaultdict, Any, dict, list, int])
        with torch.serialization.safe_globals(allowed_globals):
            state = _state_dict(torch, spec["weights"])
        model = Apollo(**model_args)
        model.load_state_dict(state, strict=True)
        del state

        # BSNet packs independent time and frequency sequences on axis zero.
        # The isolated process can tile this kernel without changing the audio chunk.
        forward = apollo_mlx._roformer
        apollo_mlx._roformer = lambda module, features, dtype: apollo_attention(mx, forward, module, features, dtype)
        return model.float().eval()
    if config["audio"]["sample_rate"] != spec["sample_rate"]:
        raise ValueError(f"Unexpected model sample rate for {spec['id']}.")
    if backend == "mlx-roformer":
        try:
            return _mlx_roformer(spec, mx, torch, config)
        except (ImportError, KeyError, RuntimeError, TypeError, ValueError) as exc:
            raise BackendError(f"mlx-audio-separator could not load {spec['id']}: {exc}") from exc
    if backend == "pymss-cpu":
        from pymss import MSSeparator

        return MSSeparator(
            model_type=spec["architecture"], model_path=spec["weights"], config_path=spec["config"],
            device="cpu", use_tta=False,
            inference_params={
                "batch_size": 1, "chunk_size": spec["chunk_seconds"] * spec["sample_rate"],
                "overlap_size": 0, "normalize": False, "standardize": False, "use_amp": False,
            },
        )
    raise ValueError(f"Unknown Suno Rescue backend: {backend}")


def universr_channel(model, channel, input_sr):
    # In the upstream tensor API, input_sr is the actual rate of the supplied audio.
    # Align the 48 kHz length to the default STFT hop before decimation. The upstream
    # iSTFT has no length override and otherwise truncates the last partial hop.
    alignment = math.lcm(512, STUDIO_RATE // input_sr)
    padded = np.pad(channel, (0, (-len(channel)) % alignment))
    low_rate = limit_bandwidth(padded, input_sr)
    enhanced = model.enhance(low_rate, input_sr=input_sr, target_sr=STUDIO_RATE,
                             ode_method="midpoint", ode_steps=4, guidance_scale=1.5, seed=42)
    return enhanced.cpu().numpy().reshape(-1)[:len(channel)]


def per_channel(model, chunk, predict, *, reuse_identical=False):
    """Apply one instance serially to single-channel waveforms."""
    share = reuse_identical and chunk.shape[1] == 2 and np.array_equal(chunk[:, 0], chunk[:, 1])
    channels = chunk.T[:1] if share else chunk.T
    result = np.column_stack([
        predict(model, channel) if channel.any() else channel
        for channel in channels
    ])
    return np.repeat(result, 2, axis=1) if share else result


def _mlx_track(mx, model, chunk):
    try:
        audio = model(mx.array(chunk.T[None, ...], dtype=mx.float32))
        mx.eval(audio)
        track = np.array(audio[0]).T
        if track.shape != chunk.shape or track.dtype != np.float32 or not np.isfinite(track).all():
            raise ValueError(f"invalid fp32 waveform {track.shape}")
        return track
    except (RuntimeError, TypeError, ValueError) as exc:
        raise BackendError(f"mlx-audio-separator failed during RoFormer inference: {exc}") from exc


def _apollo_channel(model, channel, mx, torch):
    from pymss_core.modules.apollo_mlx import mlx_forward_apollo_mx

    audio = mlx_forward_apollo_mx(model, mx.array(channel[None, None, :], dtype=mx.float32), torch.float32)
    mx.eval(audio)
    return np.array(audio[0, 0])


def render_model(spec, model, mx, torch, on_chunk):
    backend = spec["backend"]
    if backend == "pymss-cpu":
        names = model.config.training.instruments
        target = next(name for name in names if stem_name(name) == spec["native_stem"])

    def predict(chunk):
        if not chunk.any():
            return chunk
        if backend == "mlx-roformer":
            result = _mlx_track(mx, model, chunk)
        elif backend == "pymss-cpu":
            result = np.asarray(model.separate(chunk.T, pbar=False, stems=[target])[target])
        elif backend == "apollo-mlx":
            result = per_channel(model, chunk, lambda instance, wave: _apollo_channel(instance, wave, mx, torch))
        elif backend == "universr-cpu":
            result = per_channel(model, chunk, lambda instance, wave: universr_channel(instance, wave, spec["input_sr"]),
                                 reuse_identical=True)
        else:
            result = model.enhance(chunk[:, 0], chunked=False).reshape(-1, 1)
        mx.clear_cache()  # Aggressive cache policy, with the outer Hann overlap as the only windowing layer.
        return result

    overlap_add(spec["input"], spec["output"], spec["chunk_seconds"], spec["overlap_seconds"], predict, on_chunk)


def execute_stage(spec, mx, torch, on_chunk):
    model = None
    try:
        # pymss' Apollo MLX adapter reads parameter version counters.
        with torch.no_grad(), torch.autocast("cpu", enabled=False), torch.autocast("mps", enabled=False):
            model = load_model(spec, mx, torch)
            render_model(spec, model, mx, torch, on_chunk)
    except BaseException as exc:
        # An inference traceback would otherwise keep the stage's tensors alive in its frames.
        seen = set()
        while exc is not None and id(exc) not in seen:
            seen.add(id(exc))
            traceback.clear_frames(exc.__traceback__)
            exc = exc.__cause__ or exc.__context__
        raise
    finally:
        del model
        gc.collect()
        try:
            mx.clear_cache()
        finally:
            torch.mps.empty_cache()
