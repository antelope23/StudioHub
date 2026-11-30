"""Model admission and cancellation used by the NDJSON Worker."""

import os
import sys
from functools import cache
from time import monotonic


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
    if sys.platform == "darwin":
        from ..suno_rescue.macos import footprint

        usage = footprint(os.getpid())
        return usage[0] if usage is not None else 0
    from ..vocal_align.runtime import process_memory

    return process_memory(os.getpid())


class StageMemory:
    def __init__(self, budget):
        self.budget = min(budget, _metal_budget()) if sys.platform == "darwin" else budget
        self.next_sample = 0.0

    def check(self, *, force=False):
        from .contracts import V3Error

        now = monotonic()
        if force or now >= self.next_sample:
            self.next_sample = now + .05
            if pressure() >= 4:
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
