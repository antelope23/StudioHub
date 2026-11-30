"""CPU memory and subprocess guards shared by alignment and rendering."""

import ctypes
import os
import resource
import signal
import subprocess
import sys
import time
from contextlib import suppress

from .warp import AlignmentError


MEMORY_LIMIT = 1_200_000_000
_DARWIN = sys.platform == "darwin"

if _DARWIN:
    class _TaskUsage(ctypes.Structure):
        # Darwin rusage_info_v0, bsd/sys/resource.h.
        _fields_ = [
            ("uuid", ctypes.c_ubyte * 16),
            ("counters", ctypes.c_uint64 * 6),
            ("resident_size", ctypes.c_uint64),
            ("physical_footprint", ctypes.c_uint64),
            ("start_and_exit", ctypes.c_uint64 * 2),
        ]

    _libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
    _libproc.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    _system = ctypes.CDLL(None)
    _system.sysctlbyname.argtypes = [
        ctypes.c_char_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t,
    ]


def process_memory(pid: int) -> int:
    if _DARWIN:
        usage = _TaskUsage()
        if _libproc.proc_pid_rusage(pid, 0, ctypes.byref(usage)) == 0:
            return max(usage.resident_size, usage.physical_footprint)
    elif sys.platform.startswith("linux"):
        try:
            with open(f"/proc/{pid}/statm", encoding="ascii") as stream:
                return int(stream.read().split()[1]) * os.sysconf("SC_PAGE_SIZE")
        except (OSError, ValueError, IndexError):
            pass
    return 0


def peak_memory() -> int:
    return _rss_bytes(resource.getrusage(resource.RUSAGE_SELF))


def _rss_bytes(usage) -> int:
    return usage.ru_maxrss if _DARWIN else usage.ru_maxrss * 1024


def check_memory(additional_bytes: int = 0, *, child_pid: int | None = None) -> None:
    if _DARWIN:
        pressure = ctypes.c_int()
        size = ctypes.c_size_t(ctypes.sizeof(pressure))
        if _system.sysctlbyname(b"kern.memorystatus_vm_pressure_level", ctypes.byref(pressure),
                               ctypes.byref(size), None, 0) == 0 and pressure.value >= 4:
            raise AlignmentError("memory_budget_exceeded", "macOS reports critical memory pressure.")
    resident = process_memory(os.getpid())
    child = process_memory(child_pid) if child_pid is not None else 0
    if max(peak_memory(), resident + child + additional_bytes) >= MEMORY_LIMIT:
        raise AlignmentError("memory_budget_exceeded", "Vocal alignment reached its 1.2 GB memory budget.")


def run_child(command, check_cancelled, *, env=None, pass_fds=(), stdout=2, stderr=None) -> int:
    """Keep the child in the Worker process group and stdout off the NDJSON wire."""
    check_cancelled()
    check_memory()
    with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
                          env=env, pass_fds=pass_fds) as child:
        try:
            while True:
                finished, status, usage = os.wait4(child.pid, os.WNOHANG)
                if finished:
                    child.returncode = os.waitstatus_to_exitcode(status)
                    check_cancelled()
                    # Capture the child's lifetime peak even when it spikes between two polls.
                    check_memory(_rss_bytes(usage))
                    return child.returncode
                check_cancelled()
                check_memory(child_pid=child.pid)
                time.sleep(0.025)
        except BaseException:
            if child.returncode is None:
                with suppress(ProcessLookupError):
                    child.terminate()
                    child.send_signal(signal.SIGCONT)
                try:
                    child.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
            raise
