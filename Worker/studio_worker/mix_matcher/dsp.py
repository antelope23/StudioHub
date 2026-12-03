"""Offline v1 signal path and mastering-only dynamics, in (frames, channels) layout."""

from math import ceil, cos, exp, log, pi, sin, sqrt, tan

import numpy as np
from numba import njit
from scipy import ndimage, signal

from .schema import SAMPLE_RATE, validate_preset


BUTTERWORTH_Q = 2 ** -0.5
MIN_MIX_PEAK_HZ = 120.0
SUBBASS_LIMIT_DB = 3.0
_SUBBASS_GRID = np.geomspace(20, 100, 161)
_SUBBASS_OCTAVES = np.diff(np.log2(_SUBBASS_GRID))


def _eq_section(kind, frequency, gain, q, rate):
    # Audio EQ Cookbook, using the Q parameterization shared with dasp-pytorch.
    angle = 2 * pi * frequency / rate
    a, c, alpha = 10 ** (gain / 40), cos(angle), sin(angle) / (2 * q)
    if kind == "peaking":
        row = (1 + alpha * a, -2 * c, 1 - alpha * a, 1 + alpha / a, -2 * c, 1 - alpha / a)
    else:
        sign = 1 if kind == "high_shelf" else -1
        edge = (a - 1) * c * sign
        b, d, damp = a + 1 + edge, a + 1 - edge, 2 * sqrt(a) * alpha
        b1 = -2 * a * (sign * (a - 1) + (a + 1) * c)
        a1 = 2 * (sign * (a - 1) - (a + 1) * c)
        row = (a * (b + damp), b1, a * (b - damp), d + damp, a1, d - damp)
    return np.divide(row, row[3])


def eq_sos(bands, rate):
    return np.array([
        _eq_section(band["type"], band["frequency_hz"], band["gain_db"], band["q"], rate)
        for band in bands
    ])


def _response_db(sos, frequencies, rate):
    z = np.exp(-2j * pi * np.asarray(frequencies) / rate)
    b0, b1, b2, _, a1, a2 = sos.T[:, :, None]
    response = (b0 + z * (b1 + z * b2)) / (1 + z * (a1 + z * a2))
    return 20 * np.log10(np.maximum(np.abs(response), 1e-12)).sum(axis=0)


def eq_response_db(bands, frequencies, sample_rate=SAMPLE_RATE):
    return _response_db(eq_sos(bands, sample_rate), frequencies, sample_rate)


def protect_subbass(bands, sample_rate=SAMPLE_RATE):
    """Keep a broad shelf and bound the aggregate EQ gain and slope from 20 to 100 Hz."""
    protected = [dict(band) for band in bands]
    shelf = protected[0]
    shelf["frequency_hz"] = float(np.clip(shelf["frequency_hz"], 40, 100))
    shelf["q"] = min(shelf["q"], BUTTERWORTH_Q)
    shelf["gain_db"] = float(np.clip(shelf["gain_db"], -SUBBASS_LIMIT_DB, SUBBASS_LIMIT_DB))
    for band in protected[1:]:
        band["frequency_hz"] = max(band["frequency_hz"], MIN_MIX_PEAK_HZ)
        if band["frequency_hz"] <= 220:
            band["q"] = min(band["q"], 0.85)

    def within_bounds():
        curve = eq_response_db(protected, _SUBBASS_GRID, sample_rate)
        return np.max(np.abs(curve)) <= 2.999 and np.max(np.abs(np.diff(curve) / _SUBBASS_OCTAVES)) <= 3.999

    if not within_bounds():
        # Project the whole cascade. Bounding each shelf alone misses overlapping skirts.
        original = [band["gain_db"] for band in protected]
        low, high = 0.0, 1.0
        for _ in range(12):
            fraction = (low + high) / 2
            for band, gain in zip(protected, original):
                band["gain_db"] = gain * fraction
            if within_bounds():
                low = fraction
            else:
                high = fraction
        for band, gain in zip(protected, original):
            band["gain_db"] = gain * low
    return protected


def _filter(audio, sos):
    # Double-precision recursion keeps low-frequency biquad poles well conditioned.
    return signal.sosfilt(np.atleast_2d(sos), audio, axis=0).astype(np.float32)


def _butter(rate, frequency, kind):
    return signal.butter(2, frequency, btype=kind, fs=rate, output="sos")


def _split(audio, low, high):
    return _filter(audio, np.repeat(low, 2, axis=0)), _filter(audio, np.repeat(high, 2, axis=0))


def split_lr4(audio, rate, low_hz, high_hz):
    """Three LR4 bands with the untouched low branch phase-aligned at high_hz."""
    low, upper = _split(audio, _butter(rate, low_hz, "lowpass"), _butter(rate, low_hz, "highpass"))
    upper_lp, upper_hp = _butter(rate, high_hz, "lowpass"), _butter(rate, high_hz, "highpass")
    mid, high = _split(upper, upper_lp, upper_hp)
    # LP4 + HP4 at this crossover is a second-order allpass.
    allpass = upper_lp[0].copy()
    allpass[:3] = allpass[3:][::-1]
    return _filter(low, allpass), mid, high


def mid_side(audio):
    if audio.shape[1] == 1:
        return np.concatenate((audio, np.zeros_like(audio)), axis=1)
    return np.stack(((audio[:, 0] + audio[:, 1]) * 0.5, (audio[:, 0] - audio[:, 1]) * 0.5), axis=1)


def db_gain(db):
    return 10 ** (db / 20)


def _step(milliseconds, rate):
    return -np.expm1(-1000 / (milliseconds * rate))


@njit(cache=False, nogil=True)
def _follow(values, attack, release, slow_release, state=0.0):
    result = np.empty_like(values)
    for frame in range(len(values)):
        value = values[frame]
        recovery = release + (slow_release - release) * min(state / 8, 1.0)
        state += (value - state) * (attack if value > state else recovery)
        result[frame] = state
    return result


def _knee(level, width):
    over = np.maximum(level, 0)
    if width > 0:
        transition = np.clip(level + width * 0.5, 0, width)
        over = np.maximum(level - width * 0.5, 0) + transition**2 / (2 * width)
    return over


def _gain_reduction(audio, rate, settings, allow_expansion=False):
    peak = np.max(np.abs(audio), axis=1) if audio.shape[1] == 1 else np.maximum(np.abs(audio[:, 0]), np.abs(audio[:, 1]))
    ratio = settings["ratio"]
    level = 20 * np.log10(np.maximum(peak, 1e-8)) - settings["threshold_dbfs"]
    if allow_expansion and ratio < 1:
        reduction = _knee(-level, settings.get("knee_db", 0)) * (1 / ratio - 1)
    else:
        reduction = _knee(level, settings.get("knee_db", 0)) * (1 - 1 / ratio)
    if "max_reduction_db" in settings:
        reduction = np.minimum(reduction, settings["max_reduction_db"])
    attack, release = settings["attack_ms"], settings["release_ms"]
    slow = settings.get("slow_release_ms", release)
    return _follow(reduction, _step(attack, rate), _step(release, rate), _step(slow, rate))


def _compress(audio, rate, settings, allow_expansion=False):
    if settings["ratio"] == 1:
        return audio * db_gain(settings["makeup_db"])
    reduction = _gain_reduction(audio, rate, settings, allow_expansion)
    return audio * db_gain(settings["makeup_db"] - reduction)[:, None]


def _reduce_band(audio, band_audio, rate, settings):
    reduction = _gain_reduction(band_audio, rate, settings)
    return audio + band_audio * (db_gain(-reduction) - 1)[:, None]


def _saturate(audio, settings):
    wet, drive = settings["wet"], db_gain(settings["drive_db"])
    return audio * (1 - wet) + np.tanh(audio * drive) * (wet / drive)


def _image(audio, rate, settings):
    if audio.shape[1] == 1:
        return audio
    ms = mid_side(audio)
    mid = ms[:, 0]
    side = _filter(ms[:, 1], _butter(rate, settings["side_hpf_hz"], "highpass")) * settings["width"]
    return np.stack((mid + side, mid - side), axis=1)


@njit(cache=False, nogil=True)
def _fdn(audio, lengths, feedback, damping, predelay):
    state = np.zeros((4, max(lengths)), dtype=np.float32)
    heads = np.zeros(4, dtype=np.int64)
    low = np.zeros(4, dtype=np.float32)
    out = np.zeros_like(audio)
    for frame in range(predelay, len(audio)):
        for line in range(4):
            sample = state[line, heads[line]]
            low[line] += damping * (sample - low[line])
        a, b, c, d = low[0], low[1], low[2], low[3]
        left = audio[frame - predelay, 0]
        right = audio[frame - predelay, 1] if audio.shape[1] == 2 else left
        # Orthogonal, normalized Hadamard feedback, with independent stereo taps.
        state[0, heads[0]] = 0.5 * ((a + b + c + d) * feedback[0] + left)
        state[1, heads[1]] = 0.5 * ((a - b + c - d) * feedback[1] + right)
        state[2, heads[2]] = 0.5 * ((a + b - c - d) * feedback[2] - left)
        state[3, heads[3]] = 0.5 * ((a - b - c + d) * feedback[3] - right)
        for line in range(4):
            heads[line] += 1
            if heads[line] == lengths[line]:
                heads[line] = 0
        out[frame, 0] = 0.5 * (a + b - c + d)
        if audio.shape[1] == 2:
            out[frame, 1] = 0.5 * (a - b + c + d)
    return out


def _reverb(audio, rate, settings):
    lengths = np.rint(rate * np.array([0.0297, 0.0371, 0.0411, 0.0437])).astype(np.int64)
    feedback = 10 ** (-3 * lengths / (rate * settings["decay_s"]))
    damping = -np.expm1(-2 * pi * settings["damping_hz"] / rate)
    wet = _fdn(audio, lengths, feedback, damping, round(settings["pre_delay_ms"] * rate / 1000))
    fraction = settings["wet"]
    return audio * (1 - fraction) + wet * fraction


@njit(cache=False, nogil=True)
def _ping_pong(audio, delay, feedback, hp, lp):
    out = np.zeros_like(audio)
    ring = np.zeros((delay, audio.shape[1]), dtype=np.float32)
    high_memory = np.zeros(audio.shape[1], dtype=np.float32)
    low_memory = np.zeros(audio.shape[1], dtype=np.float32)
    head = 0
    for frame in range(len(audio)):
        for channel in range(audio.shape[1]):
            out[frame, channel] = ring[head, channel]
        for channel in range(audio.shape[1]):
            other = audio.shape[1] - 1 - channel
            sample = audio[frame, channel] + out[frame, other] * feedback
            high_memory[channel] += hp * (sample - high_memory[channel])
            treble = sample - high_memory[channel]
            low_memory[channel] += lp * (treble - low_memory[channel])
            ring[head, channel] = low_memory[channel]
        head = (head + 1) % delay
    return out


def _delay(audio, rate, settings):
    hp = -np.expm1(-2 * pi * settings["low_cut_hz"] / rate)
    lp = -np.expm1(-2 * pi * settings["high_cut_hz"] / rate)
    frames = max(1, round(settings["time_ms"] * rate / 1000))
    wet = _ping_pong(audio, frames, settings["feedback"], hp, lp)
    fraction = settings["wet"]
    return audio * (1 - fraction) + wet * fraction


def _tail_seconds(preset):
    tail = 0.0
    reverb, delay = preset["reverb"], preset["delay"]
    if reverb["enabled"] and reverb["wet"] > 0:
        tail += reverb["pre_delay_ms"] / 1000 + reverb["decay_s"] + 0.044
    if delay["enabled"] and delay["wet"] > 0:
        feedback = delay["feedback"]
        echoes = 1 + ceil(log(0.001) / log(feedback)) if feedback else 1
        tail += echoes * delay["time_ms"] / 1000
    return tail


def _render(audio, rate, preset, *, eq_builder=eq_sos, limiter=None):
    eq, dynamic, deesser, multiband, saturation, opto, transient, imager, reverb, delay = (
        preset[key] for key in ("eq", "dynamic_eq", "deesser", "multiband_compressor", "saturation",
                                "opto_compressor", "transient_shaper", "ms_imager", "reverb", "delay")
    )
    output = audio * db_gain(preset["input_gain_db"])
    if eq["enabled"]:
        output = _filter(output, eq_builder(eq["bands"], rate))
    if dynamic["enabled"]:
        w = 2 * pi * dynamic["frequency_hz"] / rate
        a = sin(w) / (2 * dynamic["q"])
        band = _filter(output, np.array([a, 0, -a, 1 + a, -2 * cos(w), 1 - a]) / (1 + a))
        output = _reduce_band(output, band, rate, dynamic)
    if deesser["enabled"]:
        for stage in deesser["stages"]:
            band = _filter(output, _butter(rate, (stage["band_low_hz"], stage["band_high_hz"]), "bandpass"))
            output = _reduce_band(output, band, rate, stage)
    if multiband["enabled"]:
        bands = split_lr4(output, rate, *multiband["crossover_hz"])
        output = sum(_compress(band, rate, settings, limiter is not None)
                     for band, settings in zip(bands, multiband["bands"]))
    if saturation["enabled"] and saturation["wet"] > 0:
        if saturation["mode"] != "soft_clip":
            raise ValueError("modelled saturation requires studio-preset-render-cli")
        output = _saturate(output, saturation)
    if opto["enabled"]:
        output = _compress(output, rate, opto)
    if transient["enabled"]:
        raise ValueError("transient shaper requires studio-preset-render-cli")
    if imager["enabled"]:
        output = _image(output, rate, imager)
    if reverb["enabled"] and reverb["wet"] > 0:
        output = _reverb(output, rate, reverb)
    if delay["enabled"] and delay["wet"] > 0:
        output = _delay(output, rate, delay)
    output *= db_gain(preset["output_gain_db"])
    if limiter is not None:
        output = limit_true_peak(output, rate, **limiter)
    return output


def render_preset(audio, preset, sample_rate=SAMPLE_RATE, *, include_tail=False):
    """Render the v1 effects used by the matcher, with optional natural tail."""
    validate_preset(preset, sample_rate=sample_rate)
    audio = np.asarray(audio, dtype=np.float32)
    if audio.ndim == 1:
        audio = audio[:, None]
    if audio.ndim != 2 or audio.shape[1] not in (1, 2) or not len(audio) or not np.isfinite(audio).all():
        raise ValueError("expected nonempty finite mono or stereo audio")
    if include_tail:
        audio = np.pad(audio, ((0, ceil(_tail_seconds(preset) * sample_rate)), (0, 0)))
    return _render(audio, sample_rate, preset)


def _k_weighting(rate):
    shelf = tan(pi * 1681.974450955533 / rate)
    band = tan(pi * 38.13547087602444 / rate)
    s2, sd = shelf * shelf, shelf / 0.7071752369554196
    r2, rd = band * band, band / 0.5003270373238773
    a, b = db_gain(3.999843853973347), db_gain(3.999843853973347 * 0.4996667741545416)
    shelf_den, rlb_den = 1 + sd + s2, 1 + rd + r2
    return np.array([
        [(a + b * sd + s2) / shelf_den, 2 * (s2 - a) / shelf_den, (a - b * sd + s2) / shelf_den,
         1, 2 * (s2 - 1) / shelf_den, (1 - sd + s2) / shelf_den],
        [1, -2, 1, 1, 2 * (r2 - 1) / rlb_den, (1 - rd + r2) / rlb_den],
    ])


def integrated_lufs(audio, sample_rate=SAMPLE_RATE):
    """BS.1770-4 K weighting with 400 ms blocks and absolute/relative gating."""
    audio = np.asarray(audio, dtype=np.float32)
    if audio.ndim == 1:
        audio = audio[:, None]
    step = round(sample_rate / 10)
    if len(audio) < 4 * step:
        return -np.inf
    weighted = _filter(audio, _k_weighting(sample_rate))
    size = len(weighted) // step * step
    blocks = weighted[:size].reshape(-1, step * audio.shape[1])
    power = np.einsum("ij,ij->i", blocks, blocks) / step
    windows = np.lib.stride_tricks.sliding_window_view(power, 4).mean(axis=1)
    absolute = windows[windows >= 10 ** ((-70 + 0.691) / 10)]
    if not len(absolute):
        return -np.inf
    return float(-0.691 + 10 * np.log10(absolute[absolute >= absolute.mean() * 0.1].mean()))


# The BS.1770-4 Annex 2 interpolator used by StudioDSPCore, as four 12-tap phases.
_TP_HALF = np.array([
    [28, 180, -322, 544, -974, 2250, 15928, -1676, 780, -436, 244, -136],
    [-478, 480, -848, 1460, -2728, 7620, 12776, -3282, 1664, -954, 480, -310],
], dtype=np.float32) / 16384
_TP_FIR = np.concatenate((_TP_HALF, _TP_HALF[::-1, ::-1]))
_TP_BOUND = np.abs(_TP_FIR).sum(axis=1).max()


@njit(cache=False, nogil=True)
def _true_peak_frames(audio, phases):
    frames, channels = audio.shape
    peaks = np.zeros(frames, dtype=np.float32)
    taps = phases.shape[1]
    for end in range(frames + taps - 1):
        aligned = max(0, min(frames - 1, end - 5))
        for channel in range(channels):
            if end < frames:
                peaks[end] = max(peaks[end], abs(audio[end, channel]))
            for phase in range(phases.shape[0]):
                value = np.float32(0)
                for tap in range(max(0, end - frames + 1), min(taps, end + 1)):
                    value += audio[end - tap, channel] * phases[phase, tap]
                peaks[aligned] = max(peaks[aligned], abs(value))
    return peaks


def true_peak_dbtp(audio):
    audio = np.asarray(audio, dtype=np.float32)
    if audio.ndim == 1:
        audio = audio[:, None]
    peak = _true_peak_frames(audio, _TP_FIR).max()
    return float(20 * np.log10(peak)) if peak > 0 else -np.inf


@njit(cache=False, nogil=True)
def _limiter_recovery(needed, release):
    gain = 1.0
    for frame in range(len(needed)):
        gain = min(needed[frame], gain + (1 - gain) * release)
        needed[frame] = gain


def limit_true_peak(audio, rate, ceiling_dbtp, lookahead_ms, release_ms, drive_db=0):
    """Stereo-linked lookahead limiting with a post-gain 4x true-peak safety pass."""
    driven = audio * db_gain(drive_db) if drive_db else audio
    ceiling = db_gain(ceiling_dbtp)
    if np.max(np.abs(driven)) * _TP_BOUND <= ceiling:
        return driven
    peaks = _true_peak_frames(driven, _TP_FIR)
    if peaks.max() <= ceiling:
        return driven
    lookahead = max(1, round(rate * lookahead_ms / 1000))
    peak_window = ndimage.maximum_filter1d(peaks, lookahead + 1, origin=-((lookahead + 1) // 2),
                                           mode="constant", cval=0)
    gain = np.minimum(1, ceiling / np.maximum(peak_window, 1e-8))
    _limiter_recovery(gain, _step(release_ms, rate))
    output = driven * gain[:, None]
    measured = _true_peak_frames(output, _TP_FIR).max()
    if measured > ceiling:
        output *= ceiling / measured * (1 - 1e-6)
    return output
