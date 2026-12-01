"""Inference-only ST-ITO AFx-Rep encoder with a pinned, commercial-safe checkpoint."""

import hashlib
import json
from math import gcd
from pathlib import Path

import numpy as np
from scipy import signal
import torch
from torch import nn
from torch.nn import functional as F

from ..release3.runtime import physical_bytes
from .budget import MEMORY_BUDGET, MatcherError, check_budget, check_pressure, check_watermark
from .dsp import mid_side
from .schema import SAMPLE_RATE


_MODEL = json.loads(Path(__file__).with_name("afx-rep.manifest.json").read_text(encoding="utf-8"))
MODEL_ID = _MODEL["id"]
MODEL_PATH = Path("models", "mix_matcher", _MODEL["artifact"])
_FFT_SIZE = 2048
_HOP = 1024
_CHUNK = 10 * SAMPLE_RATE
_OVERLAP = 2 * SAMPLE_RATE


class _ConvBlock(nn.Module):
    def __init__(self, incoming, outgoing):
        super().__init__()
        self.conv1 = nn.Conv2d(incoming, outgoing, 3, padding=1, bias=False)
        self.bn1 = nn.BatchNorm2d(outgoing)
        self.conv2 = nn.Conv2d(outgoing, outgoing, 3, padding=1, bias=False)
        self.bn2 = nn.BatchNorm2d(outgoing)

    def forward(self, x):
        x = self.bn1(self.conv1(x)).relu_()
        return self.bn2(self.conv2(x)).relu_()


class _Encoder(nn.Module):
    # ST-ITO's Cnn14 inference architecture, adapted for serial Mid/Side passes and FP32 FFT.
    # See LICENSE-ST-ITO.txt and LICENSE-PANNs.txt.
    def __init__(self):
        super().__init__()
        widths = (1, 64, 128, 256, 512, 1024, 2048)
        for index, (incoming, outgoing) in enumerate(zip(widths, widths[1:]), 1):
            self.add_module(f"conv_block{index}", _ConvBlock(incoming, outgoing))
        self.fc_mid = nn.Linear(2048, 512)
        self.fc_side = nn.Linear(2048, 512)

    def forward(self, feature, side):
        for index in range(1, 7):
            feature = getattr(self, f"conv_block{index}")(feature)
            if index < 6:
                feature = F.avg_pool2d(feature, 2)
        sequence = feature.mean(dim=-1)
        pooled = sequence.mean(dim=-1) + sequence.amax(dim=-1)
        return (self.fc_side if side else self.fc_mid)(pooled)


def _verify_checkpoint(path):
    try:
        with path.open("rb") as file:
            if path.stat().st_size == _MODEL["bytes"]:
                digest = hashlib.file_digest(file, "sha256").hexdigest()
                if digest == _MODEL["sha256"]:
                    return
    except FileNotFoundError as exc:
        raise MatcherError("unsupported_backend", f"Install the pinned AFx-Rep on the SSD at {path}") from exc
    raise MatcherError("license_tier_blocked", "The AFx-Rep checkpoint must match the licensed upstream SHA-256")


class AfxRep:
    def __init__(self, checkpoint, *, device="mps", check_cancelled=lambda: None):
        check_watermark()
        check_pressure()
        self.cancel = check_cancelled
        self.device = torch.device(device)
        checkpoint = Path(checkpoint)
        _verify_checkpoint(checkpoint)
        self.cancel()
        if self.device.type == "mps":
            if not torch.mps.is_available():
                raise MatcherError("unsupported_backend", "PyTorch MPS is unavailable for AFx-Rep")
            # Leave room for the CPU FFT, render buffers and non-allocator driver memory.
            remaining = MEMORY_BUDGET - physical_bytes() - 650_000_000
            if remaining < 400_000_000:
                raise MatcherError("memory_budget_exceeded", "Insufficient memory for AFx-Rep on MPS")
            fraction = min(1.0, remaining / torch.mps.recommended_max_memory())
            torch.mps.set_per_process_memory_fraction(fraction)
        elif self.device.type != "cpu":
            raise MatcherError("unsupported_backend", f"Unsupported AFx-Rep device: {device}")

        with torch.device("meta"):
            self.model = _Encoder()
        # Map the published training archive; page in only the tensors inference uses.
        state = torch.load(checkpoint, map_location="cpu", mmap=True, weights_only=True)["state_dict"]
        self.model.load_state_dict({key: state[f"encoder.{key}"] for key in self.model.state_dict()}, assign=True)
        self.mel = state["encoder.logmel_extractor.melW"].float()
        del state
        self.model.requires_grad_(False).eval().to(device=self.device, dtype=torch.float32)
        self.window = torch.hann_window(_FFT_SIZE, dtype=torch.float32, device="cpu")
        check_budget(self.mps)

    @property
    def mps(self):
        return torch.mps if self.device.type == "mps" else None

    def close(self):
        if self.mps is not None:
            self.mps.synchronize()
        del self.model, self.mel, self.window
        if self.mps is not None:
            self.mps.empty_cache()

    def _component(self, mono, valid_frames, side):
        # CPU STFT avoids MPS Conv1d and complex-kernel constraints. Both inputs and window are FP32.
        with torch.autocast("cpu", enabled=False):
            waveform = torch.from_numpy(np.ascontiguousarray(mono, dtype=np.float32))
            transformed = torch.stft(waveform, _FFT_SIZE, hop_length=_HOP, window=self.window,
                                    center=True, pad_mode="reflect", return_complex=True)
            power = transformed.real.square() + transformed.imag.square()
            mel = power.T @ self.mel
            # Five 2x pooling blocks require at least 32 time frames.
            mel = mel[:max(32, 1 + valid_frames // _HOP)]
            feature = (mel.clamp_min_(1e-10).log10_().mul_(10).clamp_(-80, 40) + 80) / 60 - 1
        with torch.autocast(self.device.type, enabled=False):
            embedding = self.model(feature[None, None].to(self.device), side)
            return F.normalize(embedding, dim=-1).cpu().numpy()[0]

    @torch.inference_mode()
    def __call__(self, audio, sample_rate):
        if sample_rate != SAMPLE_RATE:
            divisor = gcd(SAMPLE_RATE, sample_rate)
            audio = signal.resample_poly(audio, SAMPLE_RATE // divisor, sample_rate // divisor, axis=0)
        ms = mid_side(audio)
        ms /= max(float(np.max(np.abs(audio))), 1e-8)
        total = np.zeros((2, 512), dtype=np.float32)
        for start in range(0, len(ms), _CHUNK - _OVERLAP):
            self.cancel()
            check_pressure()
            chunk = ms[start:start + _CHUNK]
            valid = len(chunk)
            last = start + valid == len(ms)
            size = _CHUNK if len(ms) > _CHUNK else max(valid, 32 * _HOP)
            if size > valid:
                chunk = np.pad(chunk, ((0, size - valid), (0, 0)))
            # Keep batch size one. The two projections use distinct trained heads.
            weight = valid - (_OVERLAP if start else 0)
            for channel in range(2):
                total[channel] += weight * self._component(chunk[:, channel], valid, side=channel == 1)
                check_budget(self.mps)
            if last:
                break
        return total / np.maximum(1e-8, np.linalg.norm(total, axis=1, keepdims=True))


def dasp_eq_sos(bands, rate):
    """Use dasp-pytorch coefficients with causal, double-precision SOS filtering."""
    try:
        from dasp_pytorch.signal import biquad
    except ImportError as exc:
        raise MatcherError("unsupported_backend", "Install dasp-pytorch==0.0.1 in the SSD environment") from exc
    parameters = torch.tensor([[b["gain_db"], b["frequency_hz"], b["q"]] for b in bands],
                              dtype=torch.float64, device="cpu")
    sections = []
    for group, kind in ((parameters[:1], "low_shelf"), (parameters[1:5], "peaking"), (parameters[5:], "high_shelf")):
        numerator, denominator = biquad(*group.T, rate, filter_type=kind)
        sections.append(torch.cat((numerator, denominator), dim=1).numpy())
    return np.concatenate(sections, axis=0)
