"""Model admission and cancellation used by the NDJSON Worker."""

import os
import resource
import sys
from functools import cache
from time import monotonic


CRITICAL_PRESSURE = 4
MODEL_MEMORY_TARGET = 7_000_000_000  # 55% of the M1 Pro's 12.7 GB Metal working set.
MODEL_MEMORY_CEILING = 8_500_000_000


def is_allocation_failure(error):
    return isinstance(error, MemoryError) or any(
        phrase in str(error).lower() for phrase in
        ("out of memory", "unable to allocate", "failed to allocate", "can't allocate memory",
         "cannot allocate memory", "allocation limit", "memory limit", "[metal::malloc]")
    )


@cache
def _metal_budget():
    import mlx.core as mx

    from ..creative_ai.memory import recommended_working_set

    return recommended_working_set(mx)


def pressure():
    if sys.platform == "darwin":
        from ..creative_ai.memory import memory_pressure

        return memory_pressure()
    return 1


def physical_bytes():
    return stage_footprint(os.getpid())[0]


def stage_footprint(pid):
    """Current and peak physical bytes. Use the current value for watchdogs."""
    if sys.platform == "darwin":
        from ..suno_rescue.macos import footprint

        return footprint(pid) or (0, 0)
    from ..vocal_align.runtime import process_memory

    current = process_memory(pid)
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * 1024 if pid == os.getpid() else current
    return current, peak


class PhysicalMemoryWatchdog:
    def __init__(self, ceiling):
        self.ceiling = ceiling
        self.over_limit_since = None

    def exceeded(self, current, now):
        if current < self.ceiling:
            self.over_limit_since = None
        elif self.over_limit_since is None:
            self.over_limit_since = now
        else:
            # Give allocator/cache reclamation a chance to release a short peak.
            return now - self.over_limit_since >= .30
        return False


class StageMemory:
    def __init__(self, budget):
        self.budget = min(budget, _metal_budget()) if sys.platform == "darwin" else budget
        self.next_sample = 0.0

    def check(self, *, force=False):
        from .contracts import V3Error

        now = monotonic()
        if force or now >= self.next_sample:
            self.next_sample = now + .05
            if pressure() >= CRITICAL_PRESSURE:
                raise V3Error("memory_budget_exceeded", "macOS is under critical memory pressure.")
            if physical_bytes() >= self.budget:
                raise V3Error("memory_budget_exceeded", f"Worker reached the {self.budget:,}-byte stage limit.")


class Cancellation:
    def __init__(self):
        self.active = False
        self.requested = False

    def terminate(self, _signum, _frame):
        if not self.active:
            raise SystemExit(143)
        self.requested = True

    def check(self):
        if self.requested:
            from .contracts import V3Error

            raise V3Error("cancelled", "The V3 job was cancelled.")
