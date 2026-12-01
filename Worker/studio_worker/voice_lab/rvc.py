"""48 kHz MLX RVC generation with precomputed content and voiced guidance."""

import gc
import json
import math
from pathlib import Path

import numpy as np
from scipy.ndimage import uniform_filter1d

from .audio import hann_in, read_mono
from .drivers import model_dir, unsupported, write_render
from .models import VoiceLabError
from .pitch import F0_RATE


def _checkpoint_header(path):
    from torch import load
    from torch._subclasses.fake_tensor import FakeTensorMode

    # Inspect the real checkpoint header without materializing or unpickling arbitrary weights.
    with FakeTensorMode():
        checkpoint = load(path, weights_only=True, map_location="cpu", mmap=True)
    config = checkpoint.get("config")
    samples_per_second = config[-1] if isinstance(config, (list, tuple)) and len(config) == 18 else None
    stated = checkpoint.get("sr", samples_per_second)
    if stated not in (48000, "48000", "48k") or samples_per_second not in (None, 48000, "48000", "48k"):
        raise VoiceLabError("invalid_request", "RVC checkpoint header must identify a 48 kHz model.")
    if checkpoint.get("f0", 1) != 1:
        raise VoiceLabError("invalid_request", "RVC voice must use F0 conditioning.")
    return checkpoint


def check_checkpoint(path):
    config = _checkpoint_header(path).get("config")
    return list(config) if isinstance(config, (list, tuple)) else None


def inspect(job, _torch, _device):
    checkpoint = _checkpoint_header(job["files"]["voice"])
    config = checkpoint.get("config")
    weights = checkpoint.get("weight") or checkpoint.get("model")
    if (not isinstance(config, (list, tuple)) or len(config) != 18 or math.prod(config[12]) != 480
            or not isinstance(weights, dict)):
        raise VoiceLabError("invalid_request", "RVC requires an exported 48 kHz / 480 hop voice checkpoint.")
    encoder = weights.get("enc_p.emb_phone.weight")
    if (encoder is None or encoder.shape[-1] != 768
            or checkpoint.get("embedder_model") not in (None, "", "contentvec", "ContentVec")):
        raise VoiceLabError("invalid_request", "RVC drop-in voices require a 768-channel ContentVec encoder.")
    if any(key.startswith("dec.pre_conv.") for key in weights):
        vocoder = "RefineGAN"
    elif any(key.startswith("dec.conv_pre.") for key in weights):
        vocoder = "TITAN"
    else:
        raise VoiceLabError("invalid_request", "RVC could not identify a compatible RefineGAN or TITAN decoder.")

    def write_details(task):
        Path(task["output"]).write_text(json.dumps({"vocoder": vocoder}), encoding="utf-8")

    return write_details


def _contentvec_weights(path, mx):
    if Path(path).suffix != ".bin":
        return mx.load(path)

    import torch

    state = torch.load(path, map_location="cpu", mmap=True, weights_only=True)
    prefix = "encoder.pos_conv_embed.conv."
    keys = [(f"{prefix}weight_g", f"{prefix}weight_v"),
            (f"{prefix}parametrizations.weight.original0", f"{prefix}parametrizations.weight.original1")]
    for magnitude, vector in keys:
        if magnitude in state and vector in state:
            state[f"{prefix}weight"] = torch._weight_norm(state.pop(vector), state.pop(magnitude), 2)
            break
    weights = {}
    for name, value in state.items():
        if name == "masked_spec_embed":
            continue
        if name.startswith(prefix):
            name = name.replace(prefix, "encoder.pos_conv_embed.", 1)
        array = value.detach().float().numpy()
        if array.ndim == 3 and name.startswith(("feature_extractor.", "encoder.pos_conv_embed.")):
            array = array.transpose(0, 2, 1)
        weights[name] = mx.array(np.ascontiguousarray(array))
    return weights


def contentvec(job, _torch, _device):
    import mlx.core as mx
    from rvc_mlx.lib.mlx.hubert import HubertConfig, HubertModel

    weights = _contentvec_weights(job["files"]["weights"], mx)
    projection = weights.get("final_proj.weight")
    model = HubertModel(HubertConfig(classifier_proj_size=768 if projection is None else projection.shape[0]))
    weights.setdefault("final_proj.weight", model.final_proj.weight)
    weights.setdefault("final_proj.bias", model.final_proj.bias)
    model.load_weights([(key, tensor.astype(mx.float32)) for key, tensor in weights.items()], strict=True)
    model.eval()
    mx.eval(model.parameters())

    def embed(task):
        audio = mx.array(read_mono(task["input"], 16_000), dtype=mx.float32)[None]
        # RVC v2 consumes the hidden states before the 256-channel projection.
        np.savez(task["output"], source=np.array(model(audio, output_hidden_states=True).astype(mx.float32)))

    return embed


def spin(job, torch, device):
    from transformers import WavLMModel

    directory = model_dir(job["files"], {"weights": "model.safetensors", "config": "config.json"})
    model = WavLMModel.from_pretrained(directory, local_files_only=True, use_safetensors=True).float().to(device).eval()

    def embed(task):
        audio = read_mono(task["input"], 16_000)
        variance = np.var(audio, dtype=np.float32)
        audio = (audio - np.mean(audio)) / np.sqrt(variance + np.float32(1e-7))
        tensor = torch.from_numpy(audio)[None].to(device=device, dtype=torch.float32)
        np.savez(task["output"], source=model(tensor).last_hidden_state.float().cpu().numpy())

    return embed


def _retrieve(index, features, rate):
    if index is None or not rate:
        return features
    query = np.ascontiguousarray(features[0])
    distance, indices, neighbors = index.search_and_reconstruct(query, min(8, index.ntotal))
    valid = indices >= 0
    weights = np.where(valid, 1 / np.maximum(distance, np.float32(1e-6)) ** 2, 0)
    neighbors = np.where(valid[..., None], neighbors, np.float32(0))
    total = weights.sum(axis=1, keepdims=True)
    average = np.sum(neighbors * weights[..., None], axis=1) / np.maximum(total, np.finfo(np.float32).tiny)
    blended = (1 - rate) * query + rate * average
    return np.where(total > 0, blended, query)[None]


def _match_rms(source, output, mix_rate):
    if mix_rate == 1:
        return output
    window = 48_000 // 4
    source_rms = uniform_filter1d(source * source, window, mode="nearest")
    output_rms = uniform_filter1d(output * output, window, mode="nearest")
    gain = np.sqrt(np.maximum(source_rms, 0) / np.maximum(output_rms, np.float32(1e-8)))
    return output * np.power(np.clip(gain, 0, 4), 1 - mix_rate)


def _voice_weights(path, prefixes):
    import torch

    checkpoint = torch.load(path, map_location="cpu", mmap=True, weights_only=True)
    state = checkpoint.get("weight") or checkpoint.get("model")
    if not isinstance(state, dict):
        raise VoiceLabError("invalid_request", "RVC checkpoint is missing its exported weights.")
    return {name: tensor for name, tensor in state.items() if name.startswith(prefixes)}


def _converted_weights(job, config, prefixes):
    import torch
    import mlx.core as mx
    from rvc_mlx.infer.infer_mlx import remap_keys
    from tools.convert_rvc_model import convert_weights

    directory = Path(job["tasks"][0]["output"]).parent
    stage = job["stage"]
    subset = directory / f"rvc-{stage}.pth"
    torch.save({"weight": _voice_weights(job["params"]["weights"], prefixes), "config": config}, subset)
    target = directory / f"rvc-{stage}.npz"
    convert_weights(str(subset), str(target))
    return remap_keys(mx.load(str(target)))


def _rvc_config(job):
    config = job["rvc_config"]
    if config is None or len(config) != 18 or math.prod(config[12]) != 480:
        unsupported("The MLX synthesizer requires a 48 kHz / 480 hop RVC checkpoint.")
    config[-1] = 48_000
    return config


def _load_mlx(model, weights):
    import mlx.core as mx
    from mlx.utils import tree_flatten

    required = dict(tree_flatten(model.parameters()))
    values = {}
    for key, parameter in required.items():
        if key in weights:
            if weights[key].shape != parameter.shape:
                unsupported(f"The RVC checkpoint has an incompatible shape for {key}.")
            values[id(parameter)] = weights[key].astype(mx.float32)
        elif key.endswith(".n_channels_tensor"):
            values[id(parameter)] = parameter  # WaveNet's generated channel count.
        elif key == "conv_post.bias":
            values[id(parameter)] = mx.zeros_like(parameter)  # Standard NSF exports use bias=False.

    # Upstream MLX modules register each layer in a list and under a named
    # attribute. The converter emits one name for each shared parameter.
    missing = next((key for key, parameter in required.items() if id(parameter) not in values), None)
    if missing is not None:
        unsupported(f"The RVC checkpoint is missing {missing}.")
    model.load_weights([(key, values[id(parameter)]) for key, parameter in required.items()], strict=True)
    model.eval()
    mx.eval(model.parameters())


def acoustic(job, _torch, _device):
    import mlx.core as mx
    import mlx.nn as nn
    from rvc_mlx.lib.mlx.encoders import TextEncoder
    from rvc_mlx.lib.mlx.residuals import ResidualCouplingBlock

    params, config = job["params"], _rvc_config(job)
    weights = _converted_weights(job, config, ("enc_p.", "flow.", "emb_g."))
    dimensions = weights["enc_p.emb_phone.weight"].shape[-1]
    inter_channels, hidden_channels, filter_channels, heads, layers, kernel, dropout = config[2:9]
    speaker_channels = config[16]
    model = nn.Module()
    model.enc_p = TextEncoder(inter_channels, hidden_channels, filter_channels, heads, layers, kernel,
                              dropout, dimensions, f0=True)
    model.flow = ResidualCouplingBlock(inter_channels, hidden_channels, 5, 1, 3, gin_channels=speaker_channels)
    model.emb_g = nn.Embedding(weights["emb_g.weight"].shape[0], speaker_channels)
    _load_mlx(model, weights)
    del weights
    gc.collect()
    style = model.emb_g(mx.array([0]))[:, None, :]

    index = None
    if params["index"] and params["index_rate"]:
        import faiss

        faiss.omp_set_num_threads(1)
        index = faiss.read_index(params["index"])
        if index.d != dimensions or not index.ntotal or index.metric_type != faiss.METRIC_L2:
            raise VoiceLabError("invalid_request", "RVC index does not match the voice encoder.")

    def generate(task):
        with np.load(task["content"], allow_pickle=False) as encoded:
            raw = encoded["source"]
        if raw.ndim != 3 or raw.shape[0] != 1 or raw.shape[-1] != dimensions or raw.dtype != np.float32:
            raise ValueError("The RVC encoder returned an incompatible feature shape.")
        f0 = np.load(task["f0"], allow_pickle=False).astype(np.float32, copy=False)
        content = _retrieve(index, raw, params["index_rate"])
        # HuBERT/WavLM produce ~50 content frames per second. RVC consumes 100.
        def align(features):
            frames = np.repeat(features, 2, axis=1)
            return np.pad(frames, ((0, 0), (0, max(0, len(f0) - frames.shape[1])), (0, 0)),
                          mode="edge")[:, :len(f0)]

        original, retrieved = align(raw), align(content)
        protect = np.where(f0 > 0, 1, params["protect"]).astype(np.float32)[None, :, None]
        features = original + protect * (retrieved - original)
        mel = 1127 * np.log1p(f0 / 700)
        minimum, maximum = 1127 * np.log1p(np.array([50, 1100], dtype=np.float32) / 700)
        pitch = np.rint(1 + 254 * (mel - minimum) / (maximum - minimum)).clip(1, 255).astype(np.int32)
        mean, _, mask = model.enc_p(mx.array(features), mx.array(pitch)[None], mx.array([len(f0)]))
        latent = model.flow((mean * mask).transpose(0, 2, 1), mask.transpose(0, 2, 1), g=style, reverse=True)
        latent = latent.transpose(0, 2, 1) * mask
        np.savez(task["output"], latent=np.array(latent.astype(mx.float32)), style=np.array(style.astype(mx.float32)))

    return generate


def vocoder(job, _torch, _device):
    import mlx.core as mx

    params, config = job["params"], _rvc_config(job)
    if params["vocoder"] == "RefineGAN":
        from .refinegan import RefineGAN

        weights = {name.removeprefix("dec."): weight for name, weight in _voice_weights(params["weights"], "dec.").items()}
        if not any(name.startswith("pre_conv.") for name in weights):
            raise VoiceLabError("invalid_request", "The checkpoint does not contain an Applio RefineGAN decoder.")
        generator = RefineGAN(weights, config[12], 48_000)
    else:
        from rvc_mlx.lib.mlx.generators import HiFiGANNSFGenerator

        weights = {name.removeprefix("dec."): weight
                   for name, weight in _converted_weights(job, config, "dec.").items() if name.startswith("dec.")}
        generator = HiFiGANNSFGenerator(config[2], *config[10:15], config[16], 48_000)
        _load_mlx(generator, weights)
    del weights
    gc.collect()

    def synthesize(task):
        with np.load(task["latent"], allow_pickle=False) as encoded:
            latent = mx.array(encoded["latent"], dtype=mx.float32)
            style = mx.array(encoded["style"], dtype=mx.float32)
        f0 = mx.array(np.load(task["f0"], allow_pickle=False), dtype=mx.float32)[None]
        mx.random.seed(task["seed"])
        # Full-rate decoder activations can exceed the Metal budget even when
        # the same chunk fits in the acoustic model. Blend short decoder windows
        # on the exact latent/F0 grid and release each graph before the next.
        window, overlap = 2 * F0_RATE, F0_RATE // 4
        hop = 48_000 // F0_RATE
        ramp = hann_in(overlap * hop)
        audio = np.empty(f0.shape[-1] * hop, dtype=np.float32)
        for start in range(0, f0.shape[-1], window - overlap):
            end = min(start + window, f0.shape[-1])
            block = np.array(generator(latent[:, :, start:end], f0[:, start:end], g=style).astype(mx.float32)).reshape(-1)
            if block.size != (end - start) * hop:
                raise VoiceLabError("stage_failed", "RVC vocoder returned the wrong sample count.")
            first = start * hop
            blended = len(ramp) if start else 0
            edge = audio[first:first + blended]
            edge += ramp[:blended] * (block[:blended] - edge)
            audio[first + blended:end * hop] = block[blended:]
            mx.clear_cache()
            job["checkpoint"]()
            if end == f0.shape[-1]:
                break
        audio = _match_rms(read_mono(task["input"]), audio, params["rms_mix_rate"])
        write_render(task, audio, maximum_adjustment=0)

    return synthesize
