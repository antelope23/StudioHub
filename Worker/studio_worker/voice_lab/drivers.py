"""Small, offline adapters around pinned upstream model APIs."""

import importlib.util
import math
import sys
from contextlib import contextmanager
from pathlib import Path

import numpy as np

from ..release3.runtime import is_allocation_failure
from .audio import ChunkPlan, read_mono, write_wav
from .bootstrap import SOULX
from .models import VoiceLabError
from .pitch import F0_RATE, sample_f0


@contextmanager
def contiguous_adam(torch):
    """Preserve Parameter identity while ensuring MPS Adam inputs are contiguous."""
    from torch.optim.optimizer import register_optimizer_step_pre_hook

    original = torch.optim.Optimizer.add_param_group
    adam = (torch.optim.Adam, torch.optim.AdamW)

    def add_param_group(optimizer, group):
        if isinstance(optimizer, adam):
            parameters = group["params"]
            group["params"] = [parameters] if torch.is_tensor(parameters) else list(parameters)
            with torch.no_grad():
                for entry in group["params"]:
                    parameter = entry[1] if isinstance(entry, tuple) else entry
                    if not parameter.is_contiguous():
                        parameter.data = parameter.data.contiguous()
        return original(optimizer, group)

    def before_step(optimizer, _args, _kwargs):
        if isinstance(optimizer, adam):
            with torch.no_grad():
                for group in optimizer.param_groups:
                    for parameter in group["params"]:
                        if parameter.grad is not None and not parameter.grad.is_contiguous():
                            parameter.grad = parameter.grad.contiguous()
                        for key, value in optimizer.state.get(parameter, {}).items():
                            if torch.is_tensor(value) and not value.is_contiguous():
                                optimizer.state[parameter][key] = value.contiguous()

    torch.optim.Optimizer.add_param_group = add_param_group
    hook = register_optimizer_step_pre_hook(before_step)
    try:
        yield
    finally:
        hook.remove()
        torch.optim.Optimizer.add_param_group = original


def unsupported(message):
    raise VoiceLabError("unsupported_backend", message)


def model_dir(files, names):
    """Resolve a pinned package of companion files used by from_pretrained()."""
    paths = [Path(files[key]) for key in names]
    if any(path.name != names[key] or path.parent != paths[0].parent for key, path in zip(names, paths)):
        unsupported("Profile files do not form the upstream model directory.")
    return str(paths[0].parent)


def _save_array(path, tensor):
    np.save(path, tensor.detach().float().cpu().numpy(), allow_pickle=False)


def write_render(task, audio, *, maximum_adjustment):
    audio = np.asarray(audio, dtype=np.float32).reshape(-1)
    missing = task["frames"] - len(audio)
    if not audio.size or abs(missing) > maximum_adjustment:
        raise VoiceLabError("stage_failed", "The model rendered an unexpected number of samples.")
    if missing > 0:
        audio = np.pad(audio, (0, missing))
    write_wav(task["output"], audio[:task["frames"]], task["output_rate"])


def swiftf0(job, _torch, _device):
    from swift_f0 import SwiftF0, core

    if Path(job["files"]["weights"]).resolve() != Path(core.__file__).with_name("model.onnx").resolve():
        unsupported("The SwiftF0 profile must pin the model bundled with the SSD package.")
    model = SwiftF0(threads=1, spin=False)

    def detect(task):
        result = model.detect(read_mono(task["input"], 16_000), 16_000)
        np.savez(task["output"], f0=np.asarray(result.pitch_hz, dtype=np.float32),
                 confidence=np.asarray(result.confidence, dtype=np.float32), time_sec=result.timestamps)

    return detect


def rmvpe(job, torch, device):
    from rmvpe_infer.inference import RMVPE

    model = RMVPE(job["files"]["weights"], hop_length=160, device=device)
    model.model.float().eval()
    model.mel_extractor.float().eval()

    def detect(task):
        audio = torch.from_numpy(read_mono(task["input"], 16_000)).to(device=device, dtype=torch.float32)[None]
        mel = model.mel_extractor(audio, center=True).float()
        salience = model.mel2hidden(mel).float().cpu()
        f0 = np.asarray(model.decode(salience, thred=0), dtype=np.float32)
        np.savez(task["output"], f0=f0, confidence=salience.amax(dim=-1)[0].numpy(), time_sec=np.arange(len(f0)) / F0_RATE)

    return detect


def universr(job, torch, device):
    from universr import UniverSR
    from ..suno_rescue.universr_block import limit_activations

    directory = model_dir(job["files"], {"weights": "pytorch_model.bin", "config": "config.yaml"})
    model = UniverSR.from_pretrained(directory, device=device).float().eval()
    limit_activations(torch, model)

    def render(task, audio, seconds):
        plan = ChunkPlan(24_000, len(audio), seconds)
        output_plan = ChunkPlan(48_000, task["frames"], seconds)
        torch.manual_seed(task["seed"])

        def blocks():
            for block in plan.chunks:
                job["checkpoint"]()
                samples = plan.get(audio, block)
                # The upstream iSTFT rounds down to the 512-sample output hop.
                samples = np.pad(samples, (0, (-len(samples)) % 256))
                output = model.enhance(torch.from_numpy(samples).float(), input_sr=24_000, target_sr=48_000,
                                       ode_method="midpoint", ode_steps=4, guidance_scale=1.5)
                waveform = output.float().cpu().numpy().reshape(-1)[:output_plan.size]
                del output
                yield waveform

        return output_plan.join(blocks())

    def enhance(task):
        audio = read_mono(task["input"], 24_000)
        for seconds in (10, 6, 4):
            try:
                rendered = render(task, audio, seconds)
            except Exception as error:
                if seconds == 4 or not is_allocation_failure(error):
                    raise
            else:
                write_render(task, rendered, maximum_adjustment=0)
                return
            # The failed render and its traceback have been released.
            job["clear_caches"]()
            print(f"[voice_lab] UniverSR is reducing its {seconds} s inference window.", file=sys.stderr)

    return enhance


def whisper(job, torch, device):
    from transformers import WhisperFeatureExtractor, WhisperModel

    directory = model_dir(job["files"], {"weights": "model.safetensors", "config": "config.json",
                                         "features": "preprocessor_config.json"})
    features = WhisperFeatureExtractor.from_pretrained(directory, local_files_only=True)
    model = WhisperModel.from_pretrained(directory, local_files_only=True, use_safetensors=True)
    encoder = model.encoder.float().eval().to(device)
    del model

    def encode(path):
        source = read_mono(path, 16_000)
        if job["model_id"] == SOULX:
            # SoulX was trained with zero padding *after* log-mel extraction.
            inputs = features(source, sampling_rate=16_000, return_tensors="pt", padding=False, truncation=False)
            mel = inputs.input_features[..., :3000]
            mel = torch.nn.functional.pad(mel, (0, 3000 - mel.shape[-1]))
        else:
            mel = features(source, sampling_rate=16_000, return_tensors="pt").input_features
        features_on_device = mel.to(device=device, dtype=torch.float32)
        result = encoder(features_on_device).last_hidden_state
        return result[:, :math.ceil(len(source) / 320)].float().cpu().numpy()

    reference_path = job["params"].get("reference")
    reference = encode(reference_path) if reference_path else None

    def extract(task):
        arrays = {"source": encode(task["input"])}
        if reference is not None:
            arrays["reference"] = reference
        np.savez(task["output"], **arrays)

    return extract


def campplus(job, torch, device):
    from modules.campplus.DTDNN import CAMPPlus
    from torchaudio.compliance.kaldi import fbank

    model = CAMPPlus(feat_dim=80, embedding_size=192)
    model.load_state_dict(torch.load(job["files"]["weights"], map_location="cpu", weights_only=True))
    model.float().eval().to(device)

    def embed(task):
        samples = read_mono(task["input"], 16_000)
        if "valid_frames" in task:
            samples = samples[:round(task["valid_frames"] * 16_000 / task["output_rate"])]
        audio = torch.from_numpy(samples)[None]
        if audio.shape[-1] < 400:
            audio = torch.nn.functional.pad(audio, (0, 400 - audio.shape[-1]))
        features = fbank(audio.float(), num_mel_bins=80, dither=0, sample_frequency=16_000)
        features = features - features.mean(dim=0, keepdim=True)
        _save_array(task["output"], model(features[None].float().to(device)))

    return embed


def _tensor(torch, path, device):
    array = np.load(path, allow_pickle=False)
    if array.dtype != np.float32 or not np.isfinite(array).all():
        raise ValueError(f"Expected float32 model input: {path}")
    return torch.from_numpy(array).to(device)


def _grid_f0(path, size, frames_per_sec):
    f0 = np.load(path, allow_pickle=False)
    return sample_f0(f0, np.arange(len(f0)) / F0_RATE, np.arange(size) / frames_per_sec)


def _soulx_config(files):
    from soulxsinger.utils.file_utils import load_config

    config = load_config(files["config"])
    if config.audio.sample_rate != 24_000 or config.audio.hop_size != 480:
        unsupported("SoulX-Singer-SVC requires the 24 kHz / 480 sample configuration.")
    return config


def _soulx_weights(torch, path, prefix):
    # Map the combined checkpoint, touching only the weights owned by the current stage.
    state = torch.load(path, map_location="cpu", weights_only=True, mmap=True)["state_dict"]
    return {key.removeprefix(prefix): value for key, value in state.items() if key.startswith(prefix)}


def _soulx_pitch_bins(frequencies, n_bins):
    base = 32.7031956625  # C1; this checkpoint uses 20 cents per learned category.
    coarse = np.rint(1 + 60 * np.log2(np.maximum(frequencies, base) / base))
    return np.where(frequencies > 0, np.clip(coarse, 1, n_bins - 1), 0).astype(np.int64)


def soulx_acoustic(job, torch, device):
    from soulxsinger.models.modules.decoder import CFMDecoder
    from soulxsinger.models.modules.mel_transform import MelSpectrogramEncoder

    files, params = job["files"], job["params"]
    config = _soulx_config(files)
    decoder = CFMDecoder(config.model.flow_matching)
    decoder.load_state_dict(_soulx_weights(torch, files["weights"], "cfm_decoder."))
    decoder = decoder.float().to(device).eval()
    embedding = torch.nn.Embedding(config.model.encoder["f0_bin"], config.model.encoder["f0_dim"])
    embedding.load_state_dict(_soulx_weights(torch, files["weights"], "f0_encoder."))
    embedding = embedding.float().to(device).eval()
    mel_model = MelSpectrogramEncoder(config.audio).float().to(device).eval()
    prompt = read_mono(params["reference"], 24_000)
    prompt_valid_pitch = math.ceil(len(prompt) / config.audio.hop_size)
    prompt = np.pad(prompt, (0, max(0, config.audio.n_fft - len(prompt))))
    prompt_mel = mel_model(torch.from_numpy(prompt)[None].float().to(device)).float()

    def pitch_embedding(path, count, valid=None):
        frequencies = _grid_f0(path, count, 50)
        if valid is not None:
            frequencies[valid:] = 0
        bins = _soulx_pitch_bins(frequencies, embedding.num_embeddings)
        return embedding(torch.from_numpy(bins).to(device))[None]

    def align_features(array, count):
        tensor = torch.from_numpy(array).float().to(device)
        return torch.nn.functional.pad(tensor, (0, 0, 0, max(count - tensor.shape[1], 0)))[:, :count]

    prompt_count = prompt_mel.shape[1]
    prompt_pitch = pitch_embedding(params["reference_f0"], prompt_count, prompt_valid_pitch)

    def synthesize(task):
        count = task["frames"] // config.audio.hop_size
        with np.load(task["content"], allow_pickle=False) as content:
            target = align_features(content["source"], count) + pitch_embedding(task["f0"], count)
            reference = align_features(content["reference"], prompt_count) + prompt_pitch
        mel = decoder.reverse_diffusion(prompt_mel, reference, target, n_timesteps=config.infer.n_steps,
                                        cfg=config.infer.cfg)
        _save_array(task["output"], mel.transpose(1, 2))

    return synthesize


def soulx_vocoder(job, torch, device):
    from soulxsinger.models.modules.vocoder import Vocoder

    model = Vocoder()
    model.load_state_dict(_soulx_weights(torch, job["files"]["weights"], "vocoder."))
    model.float().to(device).eval()

    def generate(task):
        waveform = model(_tensor(torch, task["mel"], device).float())
        write_render(task, waveform.float().cpu().numpy(), maximum_adjustment=960)

    return generate


def bigvgan(job, torch, device):
    from modules.bigvgan.bigvgan import BigVGAN, load_hparams_from_json

    files = job["files"]
    model = BigVGAN(load_hparams_from_json(files["config"]), use_cuda_kernel=False)
    weights = torch.load(files["weights"], map_location="cpu", weights_only=True, mmap=True)["generator"]
    has_weight_norm = "conv_pre.weight_g" in weights
    if not has_weight_norm:
        model.remove_weight_norm()
    model.load_state_dict(weights, strict=True)
    del weights
    if has_weight_norm:
        model.remove_weight_norm()
    model.float().to(device).eval()

    def generate(task):
        waveform = model(_tensor(torch, task["mel"], device).float())
        write_render(task, waveform.float().cpu().numpy(), maximum_adjustment=1024)

    return generate


def load_adapter(job, torch, device):
    path = job["files"]["adapter"]
    specification = importlib.util.spec_from_file_location("_studiohub_voice_profile", path)
    if specification is None or specification.loader is None:
        unsupported("Cannot load the registered stage adapter.")
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    return module.load(job, torch, device)
