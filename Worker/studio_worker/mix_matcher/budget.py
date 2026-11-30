"""Memory checks for the single-process matcher stage."""

import math
import os
import resource
import subprocess
import sys


MEMORY_BUDGET = 2_500_000_000


class MatcherError(ValueError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def peak_rss_bytes():
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return rss if sys.platform == "darwin" else rss * 1024


def check_budget(mps=None):
    driver = mps.driver_allocated_memory() if mps is not None else 0
    if peak_rss_bytes() + driver >= MEMORY_BUDGET:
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
    if sys.platform != "darwin":
        return
    try:
        query = subprocess.run(["/usr/bin/memory_pressure", "-Q"], capture_output=True, text=True,
                               check=False, timeout=2)
    except (OSError, subprocess.TimeoutExpired):
        return
    for line in query.stdout.splitlines():
        if line.startswith("System-wide memory free percentage:"):
            free = line.split()[-1].removesuffix("%")
            if free.isdecimal() and int(free) < 5:
                raise MatcherError("memory_budget_exceeded", "macOS is under memory pressure")
