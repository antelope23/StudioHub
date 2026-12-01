"""Model admission and cancellation used by the NDJSON Worker."""

import gc
import os
import resource
import sys
from time import monotonic


CRITICAL_PRESSURE = 4
MODEL_MEMORY_TARGET = 7_000_000_000
MODEL_MEMORY_CEILING = 8_500_000_000
OVER_CEILING_SECONDS = 0.30
MPS_WATERMARKS = {
    "PYTORCH_MPS_HIGH_WATERMARK_RATIO": "1.0",
    "PYTORCH_MPS_LOW_WATERMARK_RATIO": "0.55",
}


def is_allocation_failure(error):
    return isinstance(error, MemoryError) or any(
        phrase in str(error).lower() for phrase in
        ("out of memory", "insufficient memory", "unable to allocate", "failed to allocate", "can't allocate memory",
         "cannot allocate memory", "allocation limit", "memory limit", "[metal::malloc]")
    )


def pressure():
    if sys.platform == "darwin":
        from ..suno_rescue.macos import memory_pressure

        return memory_pressure()
    return 1


def physical_bytes():
    return stage_footprint(os.getpid())[0]


def stage_footprint(pid):
    """Current and peak physical bytes. Use the current value for watchdogs."""
    if sys.platform == "darwin":
        from ..suno_rescue.macos import footprint

        return footprint(pid) or (0, 0)
    current = 0
    if sys.platform.startswith("linux"):
        try:
            with open(f"/proc/{pid}/statm", encoding="ascii") as stream:
                current = int(stream.read().split()[1]) * os.sysconf("SC_PAGE_SIZE")
        except (OSError, ValueError, IndexError):
            pass
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * 1024 if pid == os.getpid() else current
    return current, peak


def clear_model_caches(*, mx=None, mps=None):
    gc.collect()
    if mx is not None:
        mx.clear_cache()
    if mps is not None:
        mps.empty_cache()


class StageMemory:
    """Keep one watchdog per stage and count Metal through the live physical footprint."""

    def __init__(self, error_type, *, mx=None, mps=None):
        self.error_type = error_type
        self.mx = mx
        self.mps = mps
        self.next_sample = 0.0
        self.next_cleanup = 0.0
        self.last_sample = None
        self.over_limit_since = None

    def _sample(self, peer_pid):
        own = physical_bytes()
        peer, peak = stage_footprint(peer_pid) if peer_pid is not None else (0, 0)
        return own, own + peer, peak

    def check(self, *, force=False, peer_pid=None):
        """Check self and an optional parent or child. Return own current bytes and the peer's peak."""
        now = monotonic()
        if not force and now < self.next_sample:
            return
        self.next_sample = now + .05
        previous = self.last_sample
        self.last_sample = now
        if pressure() >= CRITICAL_PRESSURE:
            raise self.error_type("memory_budget_exceeded", "macOS reports critical memory pressure.")
        own, live, peak = self._sample(peer_pid)
        if live >= MODEL_MEMORY_TARGET and now >= self.next_cleanup:
            self.next_cleanup = now + OVER_CEILING_SECONDS
            clear_model_caches(mx=self.mx, mps=self.mps)
            own, live, after_peak = self._sample(peer_pid)
            peak = max(peak, after_peak)
        if live <= MODEL_MEMORY_CEILING:
            self.over_limit_since = None
        # A long gap between checkpoints cannot establish a continuous breach.
        elif self.over_limit_since is None or now - previous >= OVER_CEILING_SECONDS:
            self.over_limit_since = now
        elif now - self.over_limit_since >= OVER_CEILING_SECONDS:
            self.over_limit_since = None
            raise self.error_type("memory_budget_exceeded", f"Stage stayed above the "
                                  f"{MODEL_MEMORY_CEILING:,}-byte physical memory ceiling ({live:,} bytes).")
        return own, peak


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
