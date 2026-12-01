"""Memory checks for the single-process matcher stage."""

import math
import os
import gc

from ..release3.runtime import CRITICAL_PRESSURE, physical_bytes, pressure


MEMORY_BUDGET = 2_500_000_000


class MatcherError(ValueError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def check_budget(mps=None):
    # Metal mappings already contribute to the macOS physical footprint.
    if physical_bytes() < MEMORY_BUDGET:
        return
    gc.collect()
    if mps is not None:
        mps.empty_cache()
    if physical_bytes() >= MEMORY_BUDGET:
        raise MatcherError("memory_budget_exceeded", "Matcher reached its 2.5 GB memory budget")


def check_watermark():
    value = os.environ.get("PYTORCH_MPS_HIGH_WATERMARK_RATIO")
    if value is not None:
        try:
            ratio = float(value)
        except ValueError:
            ratio = 0
        if not math.isfinite(ratio) or ratio <= 0:
            raise MatcherError("invalid_request", "PYTORCH_MPS_HIGH_WATERMARK_RATIO must be positive")


def check_pressure():
    if pressure() >= CRITICAL_PRESSURE:
        raise MatcherError("memory_budget_exceeded", "macOS reports critical memory pressure.")
