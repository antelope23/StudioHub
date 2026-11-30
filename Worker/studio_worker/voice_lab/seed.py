"""Staged 44.1 kHz YingMusic and Seed-VC acoustic models and few-shot training."""

import math
from pathlib import Path

import numpy as np

from .audio import read_mono
from .drivers import _save_array, _tensor, unsupported
from .models import VoiceLabError
from .pitch import F0_RATE


def _acoustic_model(job, torch, device):
    import yaml
    from modules.audio import mel_spectrogram
    from modules.commons import build_model, recursive_munch

    files, params = job["files"], job["params"]
    with open(files["config"], encoding="utf-8") as stream:
        config = yaml.safe_load(stream)
    model_config = recursive_munch(config["model_params"])
    audio_config = config["preprocess_params"]
    spectral = audio_config["spect_params"]
    if audio_config["sr"] != 44_100 or not model_config.length_regulator.get("f0_condition"):
        unsupported("This profile requires the F0-conditioned 44.1 kHz model.")

    model_config.dit_type = "DiT"
    model = build_model(model_config, stage="DiT")
    checkpoint = params.get("adapted_checkpoint") or files["weights"]
    state = torch.load(checkpoint, map_location="cpu", weights_only=True, mmap=True)["net"]
    for key, network in model.items():
        weights = {name.removeprefix("module."): value for name, value in state[key].items()}
        network.load_state_dict(weights, strict=True)
        network.float().to(device).eval()
    del state, weights

    hop = spectral["hop_length"]
    fmax = spectral.get("fmax")
    if fmax == "None":
        fmax = None
    # One stage sees at most a padded 15 s chunk and a 10 s prompt.
    model.cfm.estimator.setup_caches(max_batch_size=1, max_seq_length=int(25 * 44_100 / hop) + 16)

    def mel(audio):
        if audio.shape[-1] < spectral["n_fft"]:
            audio = torch.nn.functional.pad(audio, (0, spectral["n_fft"] - audio.shape[-1]))
        return mel_spectrogram(audio.float(), n_fft=spectral["n_fft"], num_mels=spectral["n_mels"],
                               sampling_rate=44_100, hop_size=hop, win_size=spectral["win_length"],
                               fmin=spectral.get("fmin", 0), fmax=fmax, center=False).float()

    return model, model_config, mel, hop


def _samples(torch, device, path):
    return torch.from_numpy(read_mono(path, 44_100))[None].to(device=device, dtype=torch.float32)


def _features(torch, device, array):
    if array.dtype != np.float32 or array.ndim != 3 or array.shape[0] != 1 or not np.isfinite(array).all():
        raise ValueError("Invalid float32 content encoder output.")
    return torch.from_numpy(array).to(device)


def serial_cfg(torch, estimator):
    """Retain upstream classifier-free guidance with one item per model forward."""
    forward = estimator.forward

    def run(x, *args, **kwargs):
        batch = x.shape[0]
        if batch == 1:
            return forward(x, *args, **kwargs)

        def item(value, index):
            if torch.is_tensor(value) and value.ndim and value.shape[0] == batch:
                return value[index:index + 1]
            return value

        predictions = []
        for index in range(batch):
            predictions.append(forward(item(x, index), *(item(arg, index) for arg in args),
                                       **{key: item(value, index) for key, value in kwargs.items()}))
        return torch.cat(predictions, dim=0)

    estimator.forward = run


def acoustic(job, torch, device):
    model, config, mel, hop = _acoustic_model(job, torch, device)
    serial_cfg(torch, model.cfm.estimator)
    params = job["params"]
    target_mel = mel(_samples(torch, device, params["reference"]))
    style = _tensor(torch, params["speaker"], device)
    target_pitch = _tensor(torch, params["reference_f0"], device)[None]
    target_lengths = torch.tensor([target_mel.shape[-1]], device=device)
    ying = job["model_id"] == "yingmusic-svc"
    prompt_condition = None

    def regulate(content, pitch, length):
        if ying:
            result = model.length_regulator(content, ylens=length, n_quantizers=3, f0=pitch,
                                            style=style, return_style_residual=True)
            return result[0], result[-1]
        return model.length_regulator(content, ylens=length, f0=pitch, n_quantizers=3)[0], None

    def synthesize(task):
        nonlocal prompt_condition
        with np.load(task["content"], allow_pickle=False) as content:
            if prompt_condition is None:
                prompt_condition = regulate(_features(torch, device, content["reference"]), target_pitch, target_lengths)
            reference, reference_style = prompt_condition
            length = torch.tensor([task["frames"] // hop], device=device)
            tokens, source_style = regulate(_features(torch, device, content["source"]),
                                            _tensor(torch, task["f0"], device)[None], length)
        conditioning = torch.cat((reference, tokens), dim=1)
        lengths = torch.tensor([conditioning.shape[1]], device=device)
        options = {}
        if ying and config.length_regulator.get("use_style_residual"):
            options["style_r"] = torch.cat((reference_style, source_style), dim=1)
        generated = model.cfm.inference(conditioning, lengths, target_mel, style, None, 32,
                                        inference_cfg_rate=0.7, **options)
        _save_array(task["output"], generated[:, :, target_mel.shape[-1]:])

    return synthesize


def train(job, torch, device):
    from train import Trainer

    model, _, mel, hop = _acoustic_model(job, torch, device)
    # Adapt the acoustic output head. Frozen encoders, vocoder and F0 models have
    # already exited, and Adam state is allocated only for the trainable head.
    for network in model.values():
        network.requires_grad_(False)
    estimator = model.cfm.estimator
    head = estimator.final_layer if estimator.final_layer_type == "wavenet" else estimator.final_mlp
    head.requires_grad_(True)

    class OfflineSeedTrainer(Trainer):
        def __init__(self, task):
            self.model = model
            self.device = device
            self.log_dir = str(Path(task["output"]).parent)
            self.max_steps = job["params"]["steps"]
            self.n_epochs = 1
            self.iters = 0
            self.log_interval = 10
            self.save_interval = self.max_steps + 1
            self.optimizer = torch.optim.Adam(head.parameters(), lr=1e-5)
            self.examples = task["examples"]
            rng = np.random.default_rng(job["params"]["seed"])
            self.train_dataloader = [[torch.tensor(int(index))]
                                     for index in rng.choice(len(self.examples), self.max_steps)]

        def train_one_step(self, batch):
            example = self.examples[int(batch[0].item())]
            audio = _samples(torch, self.device, example["input"])
            with torch.no_grad():
                target = mel(audio)
                length = min(target.shape[-1], example["valid_frames"] // hop)
                lengths = torch.tensor([length], device=self.device)
                style = _tensor(torch, example["speaker"], self.device)
                duration = example["valid_frames"] / 44_100
                pitch = _tensor(torch, example["f0"], self.device)[None, :math.ceil(duration * F0_RATE)]
                with np.load(example["content"], allow_pickle=False) as features:
                    tokens = _features(torch, self.device, features["source"][:, :math.ceil(duration * 50)])
                condition = self.model.length_regulator(tokens, ylens=lengths, n_quantizers=3, f0=pitch)[0]
                prompt = torch.randint(max(1, length // 3), (1,), device=self.device)
            self.optimizer.zero_grad(set_to_none=True)
            loss, _ = self.model.cfm(target[..., :length], lengths, prompt, condition, style)
            if not loss.isfinite().item():
                raise VoiceLabError("stage_failed", "Seed-VC training produced a nonfinite loss.")
            loss.backward()
            torch.nn.utils.clip_grad_norm_(head.parameters(), 10)
            self.optimizer.step()
            self.optimizer.zero_grad(set_to_none=True)
            job["checkpoint"]()
            return loss.detach().item()

    def adapt(task):
        if not task["examples"] or Path(task["output"]).name != "ft_model.pth":
            raise ValueError("Seed-VC training requires prepared examples and ft_model.pth output.")
        trainer = OfflineSeedTrainer(task)
        trainer.train()
        if trainer.iters != trainer.max_steps:
            raise VoiceLabError("stage_failed", "Seed-VC stopped before the requested training step.")

    return adapt
