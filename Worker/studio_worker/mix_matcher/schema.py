"""StudioHubPresetJSON v1 as defined in SPEC_V3.md §2."""

import json
import re
from dataclasses import dataclass
from pathlib import Path


class PresetValidationError(ValueError):
    pass


EQ_TYPES = ("low_shelf", "peaking", "peaking", "peaking", "peaking", "high_shelf")
DEESSER_BANDS = ((4000, 6000), (8000, 11000))
SCOPE_FOLDERS = {"vocal": "vocal_presets", "mix": "presets"}
SAMPLE_RATE = 48_000
_ID = re.compile(r"[a-z0-9][a-z0-9_-]{0,63}")


@dataclass(frozen=True)
class _Number:
    low: float
    high: float
    frequency: bool = False


_HZ = _Number(20, 20_000, frequency=True)
_GAIN = _Number(-24, 24)
_Q = _Number(0.1, 18)
_WET = _Number(0, 1)
_DETECTOR = {
    "threshold_dbfs": _Number(-80, 0), "ratio": _Number(1, 20),
    "attack_ms": _Number(0.1, 1000), "release_ms": _Number(1, 5000),
}
_COMPRESSOR = dict(_DETECTOR, knee_db=_Number(0, 24), makeup_db=_GAIN)
_REDUCTION = dict(_DETECTOR, max_reduction_db=_Number(0, 24))

_SCHEMA = {
    "schema_version": 1, "id": str, "name": str, "scope": frozenset(SCOPE_FOLDERS),
    "input_gain_db": _GAIN, "output_gain_db": _GAIN,
    "eq": {"enabled": bool, "bands": tuple(
        {"type": kind, "frequency_hz": _HZ, "gain_db": _GAIN, "q": _Q} for kind in EQ_TYPES
    )},
    "dynamic_eq": dict(_REDUCTION, enabled=bool, frequency_hz=3500, q=_Q),
    "deesser": {"enabled": bool, "stages": tuple(
        dict(_REDUCTION, band_low_hz=low, band_high_hz=high) for low, high in DEESSER_BANDS
    )},
    "multiband_compressor": {"enabled": bool, "crossover_hz": (_HZ, _HZ), "bands": (_COMPRESSOR,) * 3},
    "saturation": {
        "enabled": bool, "mode": frozenset(("soft_clip", "nam_a2", "rtneural_s4d")),
        "model_id": str | None, "drive_db": _Number(0, 24), "wet": _WET,
    },
    "opto_compressor": dict(_COMPRESSOR, enabled=bool, slow_release_ms=_Number(1, 5000)),
    "transient_shaper": {
        "enabled": bool, "attack_db": _Number(-12, 12), "sustain_db": _Number(-12, 12),
        "attack_ms": _DETECTOR["attack_ms"], "release_ms": _DETECTOR["release_ms"],
    },
    "ms_imager": {"enabled": bool, "width": _Number(0, 2), "side_hpf_hz": 220},
    "reverb": {
        "enabled": bool, "pre_delay_ms": _Number(0, 250), "decay_s": _Number(0.1, 12),
        "damping_hz": _HZ, "wet": _WET,
    },
    "delay": {
        "enabled": bool, "time_ms": _Number(1, 2000), "feedback": _Number(0, 0.95),
        "low_cut_hz": _HZ, "high_cut_hz": _HZ, "wet": _WET,
    },
    "target_lufs": _Number(-70, 0),
}
# Fixed frequencies are checked against Nyquist even when their section is bypassed.
_FIXED_HZ = (3500, 220, *(hz for band in DEESSER_BANDS for hz in band))


def _check(value, rule, path, nyquist):
    if isinstance(rule, dict):
        if type(value) is not dict or value.keys() != rule.keys():
            raise PresetValidationError(f"{path} must have exactly the v1 fields")
        for key, child in rule.items():
            _check(value[key], child, f"{path}.{key}", nyquist)
    elif isinstance(rule, tuple):
        if type(value) is not list or len(value) != len(rule):
            raise PresetValidationError(f"{path} must be an array with {len(rule)} entries")
        for index, (item, child) in enumerate(zip(value, rule)):
            _check(item, child, f"{path}[{index}]", nyquist)
    elif isinstance(rule, _Number):
        if type(value) not in (float, int) or not rule.low <= value <= rule.high:
            raise PresetValidationError(f"{path} must be finite and in [{rule.low}, {rule.high}]")
        if rule.frequency and value >= nyquist:
            raise PresetValidationError(f"{path} must be below Nyquist")
    elif isinstance(rule, frozenset):
        if type(value) is not str or value not in rule:
            raise PresetValidationError(f"{path} has an invalid value")
    elif rule == str | None:
        if value is not None and type(value) is not str:
            raise PresetValidationError(f"{path} must be a string or null")
    elif isinstance(rule, type):
        if type(value) is not rule:
            raise PresetValidationError(f"{path} must be {rule.__name__}")
    else:
        types = (int,) if path == "preset.schema_version" else (int, float) if type(rule) is int else (str,)
        if type(value) not in types or value != rule:
            raise PresetValidationError(f"{path} must equal {rule!r}")


def validate_preset(preset, *, sample_rate=SAMPLE_RATE, filename=None, models=None):
    """Validate a parsed preset. For model modes, supply registered IDs mapped to their modes."""
    if type(sample_rate) is not int or sample_rate <= 2 * max(_FIXED_HZ):
        raise PresetValidationError("sample rate must put fixed v1 frequencies below Nyquist")
    _check(preset, _SCHEMA, "preset", sample_rate / 2)
    if not _ID.fullmatch(preset["id"]) or preset["id"] == "state":
        raise PresetValidationError("preset.id is invalid or reserved")
    if filename is not None and Path(filename).name != f'{preset["id"]}.json':
        raise PresetValidationError("preset.id must match the JSON filename")
    if not preset["name"].strip():
        raise PresetValidationError("preset.name must contain text")
    try:
        preset["name"].encode("utf-8")
    except UnicodeEncodeError as exc:
        raise PresetValidationError("preset.name must be UTF-8") from exc

    low, high = preset["multiband_compressor"]["crossover_hz"]
    if low >= high:
        raise PresetValidationError("crossover frequencies must strictly increase")
    delay = preset["delay"]
    if delay["low_cut_hz"] >= delay["high_cut_hz"]:
        raise PresetValidationError("delay.low_cut_hz must be lower than high_cut_hz")
    opto = preset["opto_compressor"]
    if opto["slow_release_ms"] < opto["release_ms"]:
        raise PresetValidationError("opto_compressor.slow_release_ms must be at least release_ms")
    mode, model_id = (preset["saturation"][key] for key in ("mode", "model_id"))
    if mode == "soft_clip":
        if model_id is not None:
            raise PresetValidationError("soft_clip requires null model_id")
    elif (not model_id or model_id in (".", "..") or any(c in model_id for c in "/\\\0")
          or models is None or models.get(model_id) != mode):
        raise PresetValidationError("saturation.model_id must identify a registered model in the selected mode")


def _object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise PresetValidationError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def loads_preset(data, **validation):
    try:
        if isinstance(data, bytes):
            data = data.decode("utf-8")
        preset = json.loads(data, object_pairs_hook=_object)
    except PresetValidationError:
        raise
    except (TypeError, ValueError, RecursionError) as exc:
        raise PresetValidationError("expected UTF-8 preset JSON") from exc
    validate_preset(preset, **validation)
    return preset


def dumps_preset(preset, **validation):
    validate_preset(preset, **validation)
    return json.dumps(preset, ensure_ascii=False, allow_nan=False, indent=2) + "\n"


def app_group_path(preset, **validation):
    """Return the path relative to the signed App Group container."""
    validate_preset(preset, **validation)
    return Path(SCOPE_FOLDERS[preset["scope"]], f'{preset["id"]}.json')


def neutral_preset(scope, preset_id="reference-fit", name="Reference Fit"):
    def detector(threshold, ratio, attack, release):
        return {"threshold_dbfs": threshold, "ratio": ratio, "attack_ms": attack, "release_ms": release}

    def compressor(attack, release):
        return dict(detector(-24, 2, attack, release), knee_db=6, makeup_db=0)

    return {
        "schema_version": 1, "id": preset_id, "name": name, "scope": scope,
        "input_gain_db": 0, "output_gain_db": 0,
        "eq": {"enabled": False, "bands": [
            {"type": kind, "frequency_hz": hz, "gain_db": 0, "q": q}
            for kind, hz, q in zip(EQ_TYPES, (90, 220, 550, 1500, 3500, 10000), (0.70710678, 1, 1, 1, 1, 0.70710678))
        ]},
        "dynamic_eq": dict(detector(-24, 2, 8, 100), enabled=False, frequency_hz=3500, q=1.4, max_reduction_db=6),
        "deesser": {"enabled": False, "stages": [
            dict(detector(threshold, 3, 2, 60), band_low_hz=low, band_high_hz=high, max_reduction_db=6)
            for (low, high), threshold in zip(DEESSER_BANDS, (-24, -27))
        ]},
        "multiband_compressor": {
            "enabled": False, "crossover_hz": [220, 3500],
            "bands": [compressor(30, 160), compressor(15, 120), compressor(5, 80)],
        },
        "saturation": {"enabled": False, "mode": "soft_clip", "model_id": None, "drive_db": 0, "wet": 1},
        "opto_compressor": dict(
            detector(-20, 2, 15, 120), enabled=False, knee_db=6, makeup_db=0, slow_release_ms=700,
        ),
        "transient_shaper": {"enabled": False, "attack_db": 0, "sustain_db": 0, "attack_ms": 10, "release_ms": 120},
        "ms_imager": {"enabled": False, "width": 1, "side_hpf_hz": 220},
        "reverb": {"enabled": False, "pre_delay_ms": 20, "decay_s": 1.2, "damping_hz": 6500, "wet": 0.12},
        "delay": {"enabled": False, "time_ms": 250, "feedback": 0.2, "low_cut_hz": 150, "high_cut_hz": 6500, "wet": 0.1},
        "target_lufs": -16,
    }
