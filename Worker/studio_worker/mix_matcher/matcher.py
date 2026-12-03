"""Constrained inference-time optimisation of explicit DSP parameters."""

from copy import deepcopy
from dataclasses import dataclass
from math import exp, isfinite, log

import numpy as np

from .budget import MatcherError, check_watermark, watch_fit
from .dsp import BUTTERWORTH_Q, _render, db_gain, eq_response_db, eq_sos, integrated_lufs, protect_subbass, true_peak_dbtp
from .features import StyleLoss
from .schema import SAMPLE_RATE, neutral_preset, validate_preset
from .segments import array_excerpt, rate_ok


DEFAULT_CEILING_DBTP = -1.0


@dataclass(frozen=True)
class FitResult:
    preset: dict
    steps: int
    before_loss: float
    after_loss: float
    source_lufs: float
    reference_lufs: float
    rendered_lufs: float
    rendered_true_peak: float
    source_subbass_db: float | None
    reference_subbass_db: float | None
    rendered_subbass_db: float | None
    mastering_controls: dict | None = None


@dataclass(frozen=True)
class _Knob:
    path: tuple
    low: float
    high: float
    logarithmic: bool = False

    def _field(self, settings):
        for component in self.path[:-1]:
            settings = settings[component]
        return settings, self.path[-1]

    def value(self, settings):
        section, key = self._field(settings)
        return float(section[key])

    def read(self, settings):
        value = float(np.clip(self.value(settings), self.low, self.high))
        if self.logarithmic:
            return log(value / self.low) / log(self.high / self.low)
        return (value - self.low) / (self.high - self.low)

    def write(self, settings, position):
        section, key = self._field(settings)
        if position <= 0:
            section[key] = self.low
        elif position >= 1:
            section[key] = self.high
        elif self.logarithmic:
            section[key] = self.low * exp(float(position) * log(self.high / self.low))
        else:
            section[key] = self.low + float(position) * (self.high - self.low)


def _settings(scope, preset_id, name, target_lufs):
    settings = neutral_preset(scope, preset_id, name)
    settings["target_lufs"] = target_lufs
    for section in (settings["dynamic_eq"], *settings["deesser"]["stages"],
                    *settings["multiband_compressor"]["bands"], settings["opto_compressor"]):
        section["ratio"] = 1.0
    for name in ("saturation", "reverb", "delay"):
        settings[name]["wet"] = 0.0
    if scope == "mix":
        settings["limiter"] = {"ceiling_dbtp": DEFAULT_CEILING_DBTP, "lookahead_ms": 3.0,
                               "release_ms": 100.0, "drive_db": 0.0}
    return settings


def _eq_knobs(rate, mix):
    centers = ((40, 100), (120, 500), (300, 1450), (800, 3200), (1900, 7900), (5300, 16_000))
    knobs = []
    for index, (low, high) in enumerate(centers):
        path = ("eq", "bands", index)
        gain = 3 if index == 0 and mix else 10 if mix else 12
        q = BUTTERWORTH_Q if index in (0, 5) else 0.85 if index == 1 and mix else 2.4
        knobs.extend((_Knob((*path, "frequency_hz"), low, min(high, rate * 0.47), True),
                      _Knob((*path, "gain_db"), -gain, gain),
                      _Knob((*path, "q"), 0.42, q, True)))
    return knobs


def _knobs(scope, rate):
    def section(path, *entries):
        return [_Knob((*path, field), low, high, bool(logarithmic)) for field, low, high, *logarithmic in entries]

    mix = scope == "mix"
    saturation = section(("saturation",), ("drive_db", 0, 16 if mix else 20), ("wet", 0, 0.7 if mix else 0.85))
    knobs = _eq_knobs(rate, mix)
    if mix:
        # 18 EQ + 2 saturation + (2 crossover + 18 dynamics) + 1 gain + 1 width + 4 limiter = 46.
        knobs.extend(saturation)
        knobs.extend(section(("multiband_compressor", "crossover_hz"), (0, 105, 400, True), (1, 1300, 6200, True)))
        for index in range(3):
            knobs.extend(section(("multiband_compressor", "bands", index),
                                 ("threshold_dbfs", -40, -6), ("ratio", 0.65, 4, True), ("knee_db", 0, 16),
                                 ("attack_ms", 2, 85, True), ("release_ms", 25, 350, True), ("makeup_db", -4, 4)))
        knobs.extend(section((), ("output_gain_db", -24, 24)))
        knobs.extend(section(("ms_imager",), ("width", 0.45, 1.65)))
        knobs.extend(section(("limiter",), ("ceiling_dbtp", -3, -0.8), ("lookahead_ms", 1, 8, True),
                             ("release_ms", 35, 275, True), ("drive_db", 0, 6)))
        return knobs

    knobs.extend(section((), ("input_gain_db", -9, 9), ("output_gain_db", -24, 24)))
    for path in (("dynamic_eq",), ("deesser", "stages", 0), ("deesser", "stages", 1)):
        knobs.extend(section(path, ("threshold_dbfs", -55, -12), ("ratio", 1, 5, True),
                             ("max_reduction_db", 1, 10), ("attack_ms", 0.7, 20, True), ("release_ms", 25, 240, True)))
    knobs.extend(section(("dynamic_eq",), ("q", 0.7, 2.5)))
    knobs.extend(saturation)
    knobs.extend(section(("opto_compressor",), ("threshold_dbfs", -36, -10), ("ratio", 1, 5, True),
                         ("knee_db", 2, 14), ("attack_ms", 2, 50, True), ("release_ms", 35, 240, True),
                         ("slow_release_ms", 260, 1400, True), ("makeup_db", 0, 6)))
    knobs.extend(section(("reverb",), ("pre_delay_ms", 0, 90), ("decay_s", 0.23, 3.6, True),
                         ("damping_hz", 2000, min(12_000, rate * 0.47), True), ("wet", 0, 0.38)))
    knobs.extend(section(("delay",), ("time_ms", 60, 650, True), ("feedback", 0, 0.65),
                         ("low_cut_hz", 70, 420, True), ("high_cut_hz", 1900, min(11_000, rate * 0.47), True),
                         ("wet", 0, 0.36)))
    return knobs


def _encode(settings, knobs):
    return np.array([knob.read(settings) for knob in knobs])


def _enable_effects(settings, rate):
    eq = settings["eq"]
    if settings["scope"] == "mix":
        eq["bands"] = protect_subbass(eq["bands"], rate)
    eq["enabled"] = any(abs(band["gain_db"]) > 1e-5 for band in eq["bands"])
    dynamic = settings["dynamic_eq"]
    dynamic["enabled"] = abs(dynamic["ratio"] - 1) > 1e-5
    deesser = settings["deesser"]
    deesser["enabled"] = any(abs(band["ratio"] - 1) > 1e-5 for band in deesser["stages"])
    for key in ("saturation", "reverb", "delay"):
        settings[key]["enabled"] = settings[key]["wet"] > 1e-5
    for key in ("multiband_compressor", "opto_compressor"):
        section = settings[key]
        section["enabled"] = any(abs(band["ratio"] - 1) > 1e-5 or abs(band["makeup_db"]) > 1e-5
                                 for band in section.get("bands", (section,)))
    settings["ms_imager"]["enabled"] = abs(settings["ms_imager"]["width"] - 1) > 1e-5
    return settings


def _decode(vector, neutral, knobs, rate):
    settings = deepcopy(neutral)
    for knob, position in zip(knobs, vector):
        knob.write(settings, position)
    return _enable_effects(settings, rate)


# Original studio starting points for dry rap, dense lead, open melodic lead and roomy doubles.
# The means and covariances are computed in the same normalized coordinates as the optimizer.
_VOCAL_PROFILES = (
    ((-2.5, -1.6, -0.6, 0.5, 1.7, 1.0), -23, 2.4, 8, 4.0, 0.23, 0.045, 0.55, 0.025, 94),
    ((-1.5, -0.9, -1.1, 0.9, 2.2, 1.4), -25, 3.1, 5, 6.0, 0.32, 0.085, 0.90, 0.045, 138),
    ((-1.7, -1.0, 0.1, 0.3, 0.8, 2.4), -21, 2.0, 14, 3.0, 0.16, 0.145, 1.45, 0.075, 256),
    ((-2.2, -2.0, -0.4, 0.4, 0.5, 1.9), -20, 1.7, 18, 2.5, 0.14, 0.215, 2.10, 0.125, 340),
)


def _vocal_prior(neutral, knobs):
    vectors = []
    for eq, threshold, ratio, attack, drive, color, room, decay, echo, delay in _VOCAL_PROFILES:
        profile = deepcopy(neutral)
        for band, gain in zip(profile["eq"]["bands"], eq):
            band["gain_db"] = gain
        profile["opto_compressor"].update(threshold_dbfs=threshold, ratio=ratio, attack_ms=attack, makeup_db=1.2)
        profile["dynamic_eq"].update(threshold_dbfs=-31, ratio=1.5, max_reduction_db=3.0)
        for stage, threshold in zip(profile["deesser"]["stages"], (-35, -37)):
            stage.update(threshold_dbfs=threshold, ratio=2.2, max_reduction_db=4.0)
        profile["saturation"].update(drive_db=drive, wet=color)
        profile["reverb"].update(wet=room, decay_s=decay)
        profile["delay"].update(wet=echo, time_ms=delay)
        vectors.append(_encode(profile, knobs))
    vectors = np.array(vectors)
    covariance = np.cov(vectors, rowvar=False) + np.eye(len(knobs)) * 0.17**2
    return vectors.mean(axis=0), np.linalg.inv(covariance)


def _seed_eq(neutral, loss):
    index = len(loss.transforms) - 1
    frequencies = loss.transforms[index].centers
    weights = loss.weights[index][0]
    usable = weights > 0
    if not np.any(usable):
        return neutral
    bands = neutral["eq"]["bands"]
    columns = np.stack([eq_response_db([dict(band, gain_db=1)], frequencies, loss.rate) for band in bands], axis=1)
    columns -= np.average(columns, axis=0, weights=weights)
    linear = columns[usable] * np.sqrt(weights[usable, None])
    target = -loss.spectral_error(loss.source.spectra[index], index)[0, usable] * np.sqrt(weights[usable])
    gains = np.linalg.solve(linear.T @ linear + np.eye(len(bands)) * 0.012, linear.T @ target)
    tuned = deepcopy(neutral)
    for band, gain in zip(tuned["eq"]["bands"], gains):
        band["gain_db"] = float(gain)
    return tuned


def _search(evaluate, seeds, knobs, steps, compare_afx, seed):
    rng = np.random.default_rng(seed)
    vector = min(seeds, key=lambda candidate: evaluate(candidate, False))
    score = evaluate(vector, False)
    previous_best = spectral_best = vector
    refine_steps = min(14, steps // 6) if compare_afx else 0
    switch = steps - refine_steps
    order = rng.permutation(len(knobs))
    groups = {}
    for index, knob in enumerate(knobs):
        groups.setdefault(knob.path[0], []).append(index)
    groups = tuple(groups.values())
    for step in range(steps):
        perceptual = step >= switch
        if step == switch and perceptual:
            spectral_best = vector
            vector = min((vector, *seeds), key=lambda candidate: evaluate(candidate, True))
            score = evaluate(vector, True)
        scale = 0.18 * (0.18 ** (step / steps))
        if step % 4 == 3:
            indices = groups[(step // 4) % len(groups)]
        else:
            indices = [order[(step - step // 4) % len(order)]]
        variation = rng.choice((-1.0, 1.0), size=len(indices)) * scale
        trial = vector.copy()
        trial[indices] += variation
        reflect = (trial[indices] < 0) | (trial[indices] > 1)
        trial[indices] -= 2 * reflect * variation
        trial = np.clip(trial, 0, 1)
        candidate_score = evaluate(trial, perceptual)
        if candidate_score < score:
            previous_best = vector
            vector, score = trial, candidate_score
    return vector, previous_best, spectral_best


def _project_master(settings, source, rate, loss, eq_builder):
    preset = deepcopy(settings)
    limiter = preset.pop("limiter")
    ceiling_dbtp = limiter["ceiling_dbtp"]
    # The v1 dynamics range is compression-only. Preserve the closest allowed ratio.
    for band in preset["multiband_compressor"]["bands"]:
        band["ratio"] = max(1.0, band["ratio"])
    preset["output_gain_db"] = 0.0
    _enable_effects(preset, rate)
    projected = _render(source, rate, preset, eq_builder=eq_builder)
    peak_gain = ceiling_dbtp - true_peak_dbtp(projected)
    if peak_gain < -24:
        return None
    gain = min(loss.target_lufs - integrated_lufs(projected, rate), peak_gain)
    preset["output_gain_db"] = float(np.clip(gain, -24, 24))
    return preset, projected * db_gain(preset["output_gain_db"])


def _measure_afx(embed, audio, rate):
    actual = np.asarray(embed(audio, rate), dtype=np.float32)
    if actual.shape != (2, 512) or not np.isfinite(actual).all():
        raise MatcherError("stage_failed", "AFx-Rep must return finite 512-dimensional Mid and Side embeddings")
    return actual


def _fit(source, reference, rate, scope, *, steps, target_lufs, analysis_seconds, preset_id, name,
         seed, afx, eq_builder, check_cancelled, progress):
    check_watermark()
    if not rate_ok(rate):
        raise MatcherError("invalid_request", "Expected sample rate from 24 to 192 kHz")
    if type(steps) is not int or not 100 <= steps <= 300:
        raise MatcherError("invalid_request", "Optimization requires 100–300 steps")
    if type(analysis_seconds) not in (int, float) or not 15 <= analysis_seconds <= 30:
        raise MatcherError("invalid_request", "Analysis window must be 15–30 seconds")
    if target_lufs is not None and (type(target_lufs) not in (int, float) or not -70 <= target_lufs <= 0):
        raise MatcherError("invalid_request", "target_lufs must be from −70 to 0")
    source = array_excerpt(source, rate, analysis_seconds, check_cancelled)
    reference = array_excerpt(reference, rate, analysis_seconds, check_cancelled)
    mix = scope == "mix"
    minimum = rate * (15 if mix else 0.4)
    if min(len(source), len(reference)) < minimum:
        minimum_seconds = 15 if mix else 0.4
        raise MatcherError("invalid_request", f"Each {scope} excerpt must contain at least {minimum_seconds} seconds")

    neutral = _settings(scope, preset_id, name, -16)
    validate_preset({key: value for key, value in neutral.items() if key != "limiter"}, sample_rate=rate)
    loss = StyleLoss(source, reference, rate, scope, target_lufs)
    if not isfinite(loss.source.lufs) or not isfinite(loss.reference.lufs):
        raise MatcherError("invalid_request", "Source and reference must both pass the BS.1770 loudness gate")
    if target_lufs is None:
        loss.target_lufs = float(np.clip(loss.reference.lufs, -70, 0))
    neutral["target_lufs"] = loss.target_lufs
    knobs = _knobs(scope, rate)
    clips = slice(None) if loss.transfers_side else slice(0, 1)
    target_embedding = _measure_afx(afx, reference, rate)[clips] if afx is not None else None

    def measure(audio, style, perceptual):
        score = loss(style)
        if perceptual and isfinite(score):
            delta = _measure_afx(afx, audio, rate)[clips] - target_embedding
            score += 30 * float(np.mean(np.sum(delta**2, axis=1)))
        return score

    mean, inverse_covariance = _vocal_prior(neutral, knobs) if not mix else (None, None)
    evaluated = 0
    total = steps + (10 if afx is not None else 5)

    def evaluate(vector, perceptual):
        nonlocal evaluated
        check_cancelled()
        evaluated += 1
        if evaluated % 8 == 0:
            progress(min(0.98, evaluated / total), evaluated, total)
        parameters = _decode(vector, neutral, knobs, rate)
        audio = _render(source, rate, parameters, eq_builder=eq_builder, limiter=parameters.get("limiter"))
        score = measure(audio, loss.describe(audio), perceptual)
        if mean is not None:
            deviation = vector - mean
            score += 0.20 * float(deviation @ inverse_covariance @ deviation) / len(knobs)
        return score

    gain = float(np.clip(loss.target_lufs - loss.source.lufs, -24, 24))
    level = deepcopy(neutral)
    level["output_gain_db"] = gain
    warm = _seed_eq(level, loss)
    seeds = [_encode(level, knobs), _encode(warm, knobs)]
    if mean is not None:
        candidate = mean.copy()
        output = next(index for index, knob in enumerate(knobs) if knob.path == ("output_gain_db",))
        candidate[output] = knobs[output].read(level)
        seeds.append(candidate)
    best, previous, spectral = _search(evaluate, seeds, knobs, steps, afx is not None, seed)
    mastering_controls = None
    before = measure(source, loss.source, afx is not None)
    if mix:
        # Replay a shortlist through the transferable chain and rank the actual v1 outputs.
        finalists = dict.fromkeys(tuple(vector) for vector in (best, previous, spectral, *seeds))
        winner = None
        after = np.inf
        for vector in finalists:
            check_cancelled()
            full_chain = _decode(vector, neutral, knobs, rate)
            projection = _project_master(full_chain, source, rate, loss, eq_builder)
            if projection is None:
                continue
            preset, audio = projection
            candidate_style = loss.describe(audio)
            score = measure(audio, candidate_style, afx is not None)
            if score < after:
                after = score
                winner = preset, audio, candidate_style, full_chain
        if winner is None:
            raise MatcherError("stage_failed", "No v1 projection met the true-peak ceiling and loudness gate")
        settings, rendered, style, full_chain = winner
        mastering_controls = {".".join(map(str, knob.path)): knob.value(full_chain) for knob in knobs}
    else:
        settings = _decode(best, neutral, knobs, rate)
        rendered = _render(source, rate, settings, eq_builder=eq_builder)
        gain = settings["output_gain_db"]
        peak_correction = DEFAULT_CEILING_DBTP - true_peak_dbtp(rendered)
        if gain + peak_correction < -24:
            raise MatcherError("stage_failed", "Vocal render exceeds the true-peak ceiling at minimum output gain")
        correction = min(loss.target_lufs - integrated_lufs(rendered, rate), peak_correction)
        if isfinite(correction):
            settings["output_gain_db"] = float(np.clip(gain + correction, -24, 24))
            rendered *= db_gain(settings["output_gain_db"] - gain)
        style = loss.describe(rendered)
        after = measure(rendered, style, False)
    validate_preset(settings, sample_rate=rate)
    true_peak = true_peak_dbtp(rendered)
    check_cancelled()
    progress(0.99, total, total)
    return FitResult(settings, steps, before, after, loss.source.lufs, loss.reference.lufs, style.lufs, true_peak,
                     loss.source.sub_db if mix else None, loss.reference.sub_db if mix else None,
                     style.sub_db if mix else None, mastering_controls)


def fit_vocal(source, reference, sample_rate=SAMPLE_RATE, *, steps=160, target_lufs=None, analysis_seconds=20,
              preset_id="reference-fit", name="Vocal Reference Fit", seed=35,
              check_cancelled=lambda: None, progress=lambda fraction, completed, total: None):
    """Fit a DiffVox-style vocal chain with a Gaussian prior over studio presets."""
    with watch_fit(check_cancelled) as check:
        return _fit(source, reference, sample_rate, "vocal", steps=steps, target_lufs=target_lufs,
                    analysis_seconds=analysis_seconds, preset_id=preset_id, name=name, seed=seed, afx=None,
                    eq_builder=eq_sos, check_cancelled=check, progress=progress)


def fit_mastering(source, reference, sample_rate=SAMPLE_RATE, *, steps=120, target_lufs=None, analysis_seconds=20,
                  preset_id="reference-fit", name="Mix Reference Fit", seed=35, afx=None, eq_builder=eq_sos,
                  check_cancelled=lambda: None, progress=lambda fraction, completed, total: None):
    """Fit the mastering chain; pass AFx-Rep for joint perceptual refinement."""
    with watch_fit(check_cancelled) as check:
        return _fit(source, reference, sample_rate, "mix", steps=steps, target_lufs=target_lufs,
                    analysis_seconds=analysis_seconds, preset_id=preset_id, name=name, seed=seed, afx=afx,
                    eq_builder=eq_builder, check_cancelled=check, progress=progress)
