"""FP32 inference port for the Applio RefineGAN RVC decoder geometry.

Based on the MIT-licensed RefineGAN generator by AI Hispano. See README.md
for the upstream and its license notice.
"""

import math

import mlx.core as mx
import mlx.nn as nn
import numpy as np


def _fold_weights(state):
    weights = {}
    for name, tensor in state.items():
        if name.endswith((".weight", ".bias")):
            weights[name] = tensor.detach().float().cpu().numpy()
            continue
        for tail, scale_tail in ((".weight_v", ".weight_g"),
                                 (".parametrizations.weight.original1", ".parametrizations.weight.original0")):
            if name.endswith(tail):
                layer = name.removesuffix(tail)
                direction = tensor.detach().float().cpu().numpy()
                scale = state[layer + scale_tail].detach().float().cpu().numpy()
                norm = np.linalg.norm(direction.reshape(direction.shape[0], -1), axis=1)
                shape = (len(norm),) + (1,) * (direction.ndim - 1)
                weights[f"{layer}.weight"] = direction * (scale.reshape(shape) / np.maximum(norm.reshape(shape), 1e-12))
                break
    return {name: mx.array(weight.transpose(0, 2, 1) if weight.ndim == 3 else weight, dtype=mx.float32)
            for name, weight in weights.items()}


def _upsample(x, factor):
    # Match PyTorch linear interpolation with align_corners=False.
    src = (mx.arange(x.shape[1] * factor, dtype=mx.float32) + .5) / factor - .5
    src = mx.clip(src, 0, x.shape[1] - 1)
    left = src.astype(mx.int32)
    right = mx.minimum(left + 1, x.shape[1] - 1)
    fraction = (src - left)[None, :, None]
    a, b = mx.take(x, left, axis=1), mx.take(x, right, axis=1)
    return a + fraction * (b - a)


def _sinc_kernel(factor):
    rolloff, beta, width = .9475937167399596, 14.769656459379492, 64
    radius = math.ceil(width * factor / rolloff)
    ticks = np.arange(-radius, radius + 1, dtype=np.float32) * (rolloff / factor)
    phase = np.clip(ticks / width, -1, 1)
    kaiser = np.i0(beta * np.sqrt(1 - phase * phase)) / np.i0(beta)
    kernel = np.sinc(ticks) * kaiser * (rolloff / factor)
    return mx.array(kernel, dtype=mx.float32).reshape(1, len(ticks), 1), radius


class RefineGAN:
    def __init__(self, state, rates, sample_rate):
        self.weights = _fold_weights(state)
        self.rates = tuple(rates)
        self.hop = math.prod(rates)
        self.sample_rate = sample_rate
        self.sinc = {rate: _sinc_kernel(rate) for rate in set(rates)}

    def _conv(self, name, x, dilation=1):
        w = self.weights[f"{name}.weight"]
        bias = self.weights.get(f"{name}.bias")
        y = mx.conv1d(x, w, padding=dilation * (w.shape[1] - 1) // 2, dilation=dilation)
        return y if bias is None else y + bias

    def _excitation(self, f0):
        pitch = _upsample(f0.astype(mx.float32)[..., None], self.hop)
        merge = self.weights["m_source.merge.0.weight"]
        harmonics = mx.arange(1, merge.shape[1] + 1, dtype=mx.float32)[None, None, :]
        phases = mx.cumsum((pitch * harmonics / self.sample_rate) % 1, axis=1) % 1
        phase_offsets = mx.random.uniform(shape=(1, 1, merge.shape[1] - 1))
        phases = phases + mx.concatenate((mx.zeros((1, 1, 1)), phase_offsets), axis=-1)
        voiced = (pitch > 0).astype(mx.float32)
        noise = mx.random.normal(phases.shape) * (voiced * .003 + (1 - voiced) * (.1 / 3))
        harmonic = mx.sin(phases * (2 * math.pi)) * voiced * .1 + noise
        return mx.tanh(harmonic @ merge.T)

    def _activate(self, y):
        return nn.leaky_relu(y, negative_slope=.2)

    def _noise(self, name, x):
        return self._activate(x + mx.random.normal(x.shape) * self.weights[f"{name}.weight"])

    def _parallel(self, name, x):
        common = self._conv(f"{name}.input_conv", x)
        mixed = mx.zeros_like(common)
        for i in range(3):
            branch = f"{name}.blocks.{i}"
            y = self._noise(f"{branch}.0", common)
            for j, dilation in enumerate((1, 3, 5)):
                residual = self._conv(f"{branch}.1.convs1.{j}", self._activate(y), dilation)
                y = y + self._conv(f"{branch}.1.convs2.{j}", self._activate(residual))
            mixed = mixed + self._noise(f"{branch}.2", y)
            mx.eval(mixed)
        return mixed / 3

    def __call__(self, latent, f0, g):
        excitation = self._conv("pre_conv", self._excitation(f0))
        skips = []
        for i, factor in enumerate(reversed(self.rates)):
            excitation = self._activate(excitation)
            skips.append(excitation)
            kernel, radius = self.sinc[factor]
            channels = excitation.shape[-1]
            downsample = mx.conv1d(excitation, mx.broadcast_to(kernel, (channels, kernel.shape[1], 1)),
                                   stride=factor, padding=radius, groups=channels)
            excitation = self._conv(f"downsample_blocks.{i}", downsample)
            mx.eval(excitation)

        mel = self._conv("mel_conv", latent.transpose(0, 2, 1).astype(mx.float32))
        if g is not None:
            mel = mel + self._conv("cond", g)
        x = mx.concatenate((mel, excitation), axis=-1)
        for index, (factor, skip) in enumerate(zip(self.rates, reversed(skips), strict=True)):
            expanded = _upsample(self._activate(x), factor)
            x = self._parallel(f"upsample_conv_blocks.{index}", mx.concatenate((expanded, skip), axis=-1))
        return mx.tanh(self._conv("conv_post", self._activate(x)))
