"""Resolve registered model stages and recheck asset licenses before loading weights."""

import json
import re
from functools import cache
from pathlib import Path

from .runtime import MODEL_MEMORY_TARGET


WORKER = Path(__file__).resolve().parents[2]
DEFAULT_BUDGET = 4_500_000_000
LARGE_MODEL_MODULES = {"voice_lab", "suno_rescue", "vocal_rescue"}
COMMERCIAL = {"MIT", "Apache-2.0", "0BSD", "BSD-2-Clause", "BSD-3-Clause", "CC-BY-4.0"}
IDENTIFIER = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,199}")


def _read(path):
    return json.loads(path.read_text(encoding="utf-8"))


@cache
def _catalog(name):
    return _read(WORKER / "presets" / name)["models"]


def admit_license(record, commercial_only):
    from .contracts import V3Error

    license_ = record.get("license")
    tier = record.get("license_tier")
    if (not isinstance(license_, str) or not license_.strip()
            or tier not in {"commercial_safe", "personal_research_only"}):
        raise V3Error("unsupported_backend", "A model is missing its verified license and tier.")
    if commercial_only and (tier != "commercial_safe" or not set(license_.split(" AND ")) <= COMMERCIAL):
        raise V3Error("license_tier_blocked", f"{license_} does not pass StudioHub's commercial-safe filter.")


def stage_budget(ctx, stage, model_id, profile_id):
    from .contracts import V3Error

    if not all(isinstance(value, str) and IDENTIFIER.fullmatch(value) for value in (model_id, profile_id)):
        raise V3Error("unsupported_backend", "Invalid model or profile identifier.")
    commercial = ctx.request.commercial_safe_only
    creative = _catalog("models_creative.json").get(model_id)
    if creative is not None and creative["profile_id"] == profile_id:
        admit_license(creative, commercial)
        return MODEL_MEMORY_TARGET if ctx.request.module in LARGE_MODEL_MODULES else DEFAULT_BUDGET

    if ctx.request.module in ("suno_rescue", "vocal_rescue"):
        from ..suno_rescue.catalog import Catalog

        entry = Catalog(ctx.ssd).models.get(model_id)
        if entry is not None and profile_id == f"suno-{model_id}-fp32-v1":
            admit_license(entry, commercial)
            return MODEL_MEMORY_TARGET

    if ctx.request.module in ("vocal_align", "auto_aligner") and profile_id == "onnx-cpu-v1":
        from ..vocal_align.models import load_profile
        from ..vocal_align.runtime import MEMORY_LIMIT

        if model_id in {"contentvec", "wavlm", "hubertfa", "mms-300m"}:
            alignment = load_profile(ctx.ssd, model_id)
            if alignment is not None:
                admit_license(alignment.manifest, commercial)
                return MEMORY_LIMIT

    if (ctx.request.module == "mix_matcher" and model_id == "st-ito-afx-rep"
            and profile_id in {"mix-matcher-afx-rep-cpu-fp32-v1", "mix-matcher-afx-rep-mps-fp32-v1"}):
        from ..mix_matcher.budget import MEMORY_BUDGET

        admit_license(_read(WORKER / "studio_worker/mix_matcher/afx-rep.manifest.json"), commercial)
        return MEMORY_BUDGET

    if ctx.request.module in ("voice_lab", "pitch_editor"):
        from ..voice_lab.bootstrap import registered

        if entry := registered(model_id, stage.split(".")[-1], profile_id):
            admit_license(entry, commercial)
            return MODEL_MEMORY_TARGET

    if ctx.request.module in ("voice_lab", "pitch_editor") and profile_id.startswith(f"{model_id}."):
        from ..voice_lab.stages import DEFAULT_BUDGET as VOICE_BUDGET, MAX_BUDGET, TARGET

        path = ctx.ssd.path(f"models/voice_lab/profiles/{profile_id}/manifest.json")
        if path.is_file():
            data = _read(path)
            if (data.get("schema_version") == 1 and data.get("model_id") == model_id and data.get("measured_on") == TARGET
                    and data.get("stage") == stage.split(".")[-1] and data.get("shape", {}).get("batch_size") == 1):
                admit_license(data, commercial)
                for asset in data.get("files", {}).values():
                    admit_license(asset, commercial)
                budget = data.get("memory_budget_bytes", VOICE_BUDGET)
                peak = data.get("peak_footprint_bytes")
                if type(budget) is not int or type(peak) is not int or not 0 < peak <= budget <= MAX_BUDGET:
                    raise V3Error("memory_budget_exceeded", f"The measured profile {profile_id} exceeds its budget.")
                return budget

    raise V3Error("unsupported_backend", f"No admitted V3 profile for {model_id}/{profile_id}.")
