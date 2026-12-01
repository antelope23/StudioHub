"""Model catalog, voice manifests and the Release 3 license filter."""

import hashlib
import json
import math
import re
from dataclasses import dataclass
from pathlib import Path

from .pitch import VocalRange


CATALOG = Path(__file__).resolve().parents[2] / "presets" / "models_voice_lab.json"
COMMERCIAL = {"MIT", "Apache-2.0", "0BSD", "BSD-2-Clause", "BSD-3-Clause", "CC-BY-4.0"}
SAFE = "commercial_safe"
PERSONAL = "personal_research_only"
RVC = "rvc-mlx-48k"
SEED = "seed-vc"


class VoiceLabError(ValueError):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


def _unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON key: {key}")
        result[key] = value
    return result


def _invalid_constant(value):
    raise ValueError(f"Nonfinite JSON value: {value}")


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=_unique_keys,
                      parse_constant=_invalid_constant)


def declared_tier(record):
    license_ = record.get("license")
    tier = record.get("license_tier")
    if not isinstance(license_, str) or not license_.strip() or tier not in (SAFE, PERSONAL):
        raise ValueError("A license expression and license_tier are required.")
    if tier == SAFE and not set(license_.split(" AND ")) <= COMMERCIAL:
        raise ValueError(f"License expression {license_} exceeds the commercial allowlist.")
    return tier


def check_license(record, commercial_safe_only):
    if declared_tier(record) == PERSONAL and commercial_safe_only:
        raise VoiceLabError("license_tier_blocked", f"{record['license']} is unavailable in commercial mode.")


def verify_sha256(path, expected):
    if not path.is_file() or not isinstance(expected, str) or not re.fullmatch(r"[0-9a-f]{64}", expected):
        raise ValueError(f"Expected a file with a pinned SHA-256: {path}")
    with path.open("rb") as stream:
        actual = hashlib.file_digest(stream, "sha256").hexdigest()
    if expected != actual:
        raise ValueError(f"SHA-256 mismatch for {path}")


def verify_provenance(record):
    revision, url = record.get("revision"), record.get("license_url")
    if not isinstance(revision, str) or not revision.strip() or not isinstance(url, str) or not url.startswith("https://"):
        raise ValueError("Local model manifests must pin the revision and license source.")


@dataclass(frozen=True)
class Engine:
    id: str
    data: dict

    @property
    def sample_rate_hz(self):
        return self.data["sample_rate_hz"]

    @property
    def output_rate_hz(self):
        return self.data["output_rate_hz"]

    @property
    def stages(self):
        return tuple(self.data["stages"])

    @property
    def license(self):
        return self.data["license"]

    @property
    def license_tier(self):
        return self.data["license_tier"]


@dataclass(frozen=True)
class RVCVoice:
    id: str
    weights: Path
    index: Path | None
    encoder: str
    vocoder: str
    vocal_range: VocalRange | None
    protect: float
    index_rate: float
    rms_mix_rate: float


class Registry:
    def __init__(self):
        registry = read_json(CATALOG)
        if registry["schema_version"] != 1:
            raise ValueError("Unsupported Voice Lab catalog version.")
        self.models = {key: Engine(key, data) for key, data in registry["models"].items()}
        self.components = registry["components"]
        for record in [*registry["models"].values(), *self.components.values()]:
            declared_tier(record)

    def available(self, *, commercial_safe_only=False):
        return tuple(key for key, model in self.models.items() if not commercial_safe_only or model.license_tier == SAFE)

    def select(self, model_id, commercial_safe_only):
        if not isinstance(model_id, str) or model_id not in self.models:
            raise VoiceLabError("invalid_request", "Unknown Voice Lab model_id.")
        engine = self.models[model_id]
        check_license(engine.data, commercial_safe_only)
        return engine

    def few_shot_steps(self, steps, seconds):
        limits = self.models[SEED].data["few_shot"]
        if steps is None:
            steps = limits["default_steps"]
        if type(steps) is not int or not limits["min_steps"] <= steps <= limits["max_steps"]:
            raise VoiceLabError("invalid_request", "Seed-VC expects 100–300 fine-tuning steps.")
        if not limits["min_seconds"] <= seconds <= limits["max_seconds"]:
            raise VoiceLabError("invalid_request", "Seed-VC expects 1–5 minutes of dry training WAVs.")
        return steps

    def rvc_voice(self, volume, voice_id, options, commercial_safe_only=False):
        if not isinstance(voice_id, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", voice_id):
            raise VoiceLabError("invalid_request", "RVC requires an installed voice_id.")
        model = self.models[RVC].data
        directory = Path(model["voice_directory"]) / voice_id
        try:
            data = read_json(volume.path(directory / "manifest.json"))
            if not isinstance(data, dict) or data.get("sample_rate_hz") != 48_000:
                raise ValueError("RVC requires 48 kHz checkpoints.")
            check_license(data, commercial_safe_only)
            verify_provenance(data)
            encoder = options.get("encoder", data["encoder"])
            vocoder = data["vocoder"]
            if encoder not in model["encoders"] or encoder != data["encoder"] or vocoder not in model["voice_architectures"]:
                raise ValueError("Choose a voice trained for the selected ContentVec/SPIN and RefineGAN/TITAN profile.")
            weights = _voice_file(volume, directory, data["artifact"], ".pth", data["sha256"])
            index = _voice_file(volume, directory, data["index"], ".index", data.get("index_sha256")) if data.get("index") else None
            pitch_range = VocalRange(*data["f0_range_hz"])
            return RVCVoice(voice_id, weights, index, encoder, vocoder, pitch_range, **self.rvc_rates(options))
        except VoiceLabError:
            raise
        except (OSError, KeyError, TypeError, ValueError) as error:
            raise VoiceLabError("invalid_request", f"RVC voice {voice_id}: {error}") from error

    def rvc_rates(self, options):
        rates = {}
        for key, default in self.models[RVC].data["defaults"].items():
            value = options.get(key, default)
            upper = .5 if key == "protect" else 1.0
            if type(value) not in (float, int) or not math.isfinite(value) or not 0 <= value <= upper:
                raise ValueError(f"{key} must be between 0 and {upper}.")
            rates[key] = float(value)
        return rates


def _voice_file(volume, directory, name, suffix, digest):
    if not isinstance(name, str) or Path(name).name != name or not name.endswith(suffix):
        raise ValueError(f"Expected a {suffix} filename within the voice directory.")
    path = volume.path(directory / name)
    if path.parent != volume.path(directory):
        raise ValueError("RVC voice files must remain inside the voice directory.")
    verify_sha256(path, digest)
    return path
