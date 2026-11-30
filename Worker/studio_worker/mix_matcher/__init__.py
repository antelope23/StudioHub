"""White-box reference fitting for StudioHubPresetJSON v1."""

from .dsp import render_preset
from .job import FileMatch, match_wavs, run
from .matcher import FitResult, fit_mastering, fit_vocal
from .schema import PresetValidationError, app_group_path, dumps_preset, loads_preset, validate_preset

__all__ = [
    "FileMatch", "FitResult", "PresetValidationError", "app_group_path", "dumps_preset", "fit_mastering", "fit_vocal",
    "loads_preset", "match_wavs", "render_preset", "run", "validate_preset",
]
