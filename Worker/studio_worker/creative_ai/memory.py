"""Unified memory accounting for a single model process on macOS."""

import ctypes
import errno
import os
from functools import lru_cache
from time import monotonic

from ..release3.runtime import CRITICAL_PRESSURE, PhysicalMemoryWatchdog, stage_footprint
from .runtime import CreativeError


STAGE_BUDGET = 4_500_000_000


@lru_cache(maxsize=1)
def _system_calls():
    try:
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        sysctl = libc.sysctlbyname
        sysctl.argtypes = (ctypes.c_char_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t),
                           ctypes.c_void_p, ctypes.c_size_t)
        usage = libc.proc_pid_rusage
        usage.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_void_p)
    except (OSError, AttributeError) as exc:
        raise CreativeError("unsupported_backend", "macOS memory counters are unavailable.") from exc
    return sysctl, usage


def memory_pressure():
    sysctl, _ = _system_calls()
    level = ctypes.c_int()
    size = ctypes.c_size_t(ctypes.sizeof(level))
    if sysctl(b"kern.memorystatus_vm_pressure_level", ctypes.byref(level), ctypes.byref(size), None, 0):
        raise CreativeError("unsupported_backend", "Could not read macOS memory pressure.")
    # XNU returns the dispatch pressure mask: normal=1, warning=2, critical=4.
    return level.value


class _RUsageV4(ctypes.Structure):
    # sys/resource.h: UUID followed by 35 uint64_t fields.
    _fields_ = [("uuid", ctypes.c_uint8 * 16), ("values", ctypes.c_uint64 * 35)]


def process_footprint(pid):
    """Read the lifetime physical footprint peak, including Metal mappings."""
    _, usage = _system_calls()
    info = _RUsageV4()
    if usage(pid, 4, ctypes.byref(info)):
        if ctypes.get_errno() == errno.ESRCH:
            return 0
        raise CreativeError("unsupported_backend", "Could not read the model process footprint.")
    return max(info.values[7], info.values[28])  # ri_phys_footprint, ri_lifetime_max_phys_footprint


def recommended_working_set(mx):
    try:
        value = mx.device_info()["max_recommended_working_set_size"]
        if type(value) is int and value > 0:
            return value
    except (KeyError, RuntimeError) as exc:
        raise CreativeError("unsupported_backend", "MLX Metal working set is unavailable.") from exc
    raise CreativeError("unsupported_backend", "Invalid Metal working set reported by MLX.")


class MemoryGuard:
    def __init__(self, recommended=STAGE_BUDGET, mx=None, *, live_ceiling=None):
        self.limit = min(live_ceiling or STAGE_BUDGET, recommended)
        self.watchdog = PhysicalMemoryWatchdog(self.limit) if live_ceiling is not None else None
        self.mx = mx
        self.physical_peak = 0
        self.mlx_peak = 0

    @classmethod
    def for_mlx(cls, mx):
        guard = cls(recommended_working_set(mx), mx)
        mx.set_memory_limit(guard.limit)
        mx.set_cache_limit(0)
        mx.reset_peak_memory()
        return guard

    def check(self, pid=None, *, parent_bytes=0, exit_rss=0):
        if memory_pressure() >= CRITICAL_PRESSURE:
            raise CreativeError("memory_budget_exceeded", "macOS reports critical memory pressure.")
        if pid is not None and self.watchdog is not None:
            current, peak = (0, exit_rss) if exit_rss else stage_footprint(pid)
            self.physical_peak = max(self.physical_peak, peak)
            live = current + parent_bytes
            if self.watchdog.exceeded(live, monotonic()):
                raise CreativeError("memory_budget_exceeded", f"Native stage stayed above the {self.limit:,}-byte ceiling.")
            return
        if pid is not None:
            self.physical_peak = max(self.physical_peak, exit_rss or process_footprint(pid))
        elif self.mx is not None:
            self.physical_peak = max(self.physical_peak, process_footprint(os.getpid()))
            self.mlx_peak = max(self.mlx_peak, self.mx.get_peak_memory())
        # physical_footprint already accounts for the process's unified memory mappings.
        peak = max(self.physical_peak + parent_bytes, self.mlx_peak)
        if peak > self.limit:
            raise CreativeError("memory_budget_exceeded", f"Model peak of {peak} bytes exceeded the {self.limit}-byte budget.")
