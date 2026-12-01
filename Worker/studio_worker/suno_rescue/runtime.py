"""Run each model in a fresh process with bounded Metal and physical memory."""

import gc
import json
import math
import os
import signal
import subprocess
import sys
import threading
import time
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from pathlib import Path

from ..release3.runtime import (
    CRITICAL_PRESSURE, MODEL_MEMORY_CEILING, MODEL_MEMORY_TARGET, PhysicalMemoryWatchdog,
    is_allocation_failure, pressure,
)
from ..storage import inference_lock_fds
from .macos import footprint


MODEL_PROCESS_FLOOR = 1_500_000_000
WORKER_ROOT = Path(__file__).resolve().parents[2]
CPU_BACKENDS = {"pymss-cpu", "universr-cpu"}


class MemoryBudgetError(RuntimeError):
    pass


class ChunkMemoryError(MemoryBudgetError):
    """The stage can try again with a smaller inference window."""


class BackendError(RuntimeError):
    pass


def validate_mps_watermark():
    name = "PYTORCH_MPS_HIGH_WATERMARK_RATIO"
    try:
        ratio = float(os.environ.get(name, "1"))
    except ValueError:
        ratio = float("nan")
    if not math.isfinite(ratio) or ratio <= 0:
        raise ValueError(f"{name} must be a finite, positive value for Suno Rescue.")


def configure_memory(mx, torch, backend, worker_limit):
    recommended = int(mx.device_info()["max_recommended_working_set_size"])
    mps_recommended = torch.mps.recommended_max_memory()
    effective = min(worker_limit, recommended, mps_recommended)
    if effective < MODEL_PROCESS_FLOOR:
        raise MemoryBudgetError("Insufficient Metal working set for Suno Rescue.")
    # Only one backend runs inference. Reserve a small positive MPS allocator
    # cap for PyTorch and use the live process footprint for unified memory.
    idle_backend = 200_000_000
    budget = min(effective - idle_backend, MODEL_MEMORY_TARGET)
    mlx_limit = idle_backend if backend in CPU_BACKENDS else budget
    mx.set_cache_limit(0)
    mx.set_memory_limit(mlx_limit)
    mx.reset_peak_memory()
    torch.mps.set_per_process_memory_fraction(idle_backend / mps_recommended)
    return budget


def check_chunk_memory(spec, mx, mps, metal_target):
    if pressure() >= CRITICAL_PRESSURE:
        raise MemoryBudgetError("macOS reports critical memory pressure.")
    physical_target = min(MODEL_MEMORY_TARGET, spec["worker_limit"])
    # MLX peak counts active arrays. Metal's driver counter also includes MPS
    # cache buffers, so only use it for adaptation after reclaiming that cache.
    metal = mx.get_peak_memory() + mps.driver_allocated_memory()
    physical = footprint(os.getpid())[0]
    if physical < physical_target * .95 and metal < metal_target * .95:
        return
    gc.collect()
    mx.clear_cache()
    mps.empty_cache()
    metal = mx.get_peak_memory() + mps.driver_allocated_memory()
    physical = footprint(os.getpid())[0]
    if spec.get("retry_smaller_chunks") and (physical >= physical_target * .95 or metal >= metal_target * .95):
        raise ChunkMemoryError(f"Suno Rescue is close to the stage memory target "
                               f"(physical {physical:,}/{physical_target:,} bytes, Metal {metal:,}/{metal_target:,} bytes).")
    mx.reset_peak_memory()


def _environment():
    settings = {
        **os.environ,
        "PYTHONPATH": str(WORKER_ROOT),
        "PYTHONNOUSERSITE": "1",
        "OMP_NUM_THREADS": "2",
        "VECLIB_MAXIMUM_THREADS": "2",
        "TORCH_FORCE_WEIGHTS_ONLY_LOAD": "1",
        "PYTORCH_ENABLE_MPS_FALLBACK": "0",
        "PYTORCH_MPS_HIGH_WATERMARK_RATIO": "1.0",
        "PYTORCH_MPS_LOW_WATERMARK_RATIO": "0.7",
        "HF_HUB_OFFLINE": "1",
        "MLX_ENABLE_AMP": "0",
        "MLX_ENABLE_COMPILE": "0",
        "MLX_SAVE_SAFETENSORS": "0",
        "MLX_USE_FAST_SDP": "1",
        "MLX_AUDIO_SEPARATOR_ROFORMER_FAST_NORM": "1",
        "MLX_AUDIO_SEPARATOR_ROFORMER_COMPILE_FULLGRAPH": "0",
    }
    settings.pop("MLX_FIXED_CHUNK_SAMPLES", None)
    return settings


def _terminate(process, send):
    if process.poll() is None:
        send(signal.SIGTERM)
        send(signal.SIGCONT)  # A suspended child needs to resume to run its cleanup.
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            send(signal.SIGKILL)
            process.wait()


@dataclass
class StageAudit:
    parent_peak: int = 0
    peak: int = 0
    failure: Exception | None = None


@contextmanager
def watch_stage(child, send, supervisor):
    """Poll the subprocess even if the client's progress callback is blocked."""
    audit = StageAudit()
    stop = threading.Event()

    def watch():
        paused = False
        next_audio_poll = 0
        watchdog = PhysicalMemoryWatchdog(MODEL_MEMORY_CEILING)
        try:
            while child.poll() is None and not stop.is_set():
                supervisor.check()
                if pressure() >= CRITICAL_PRESSURE:
                    raise MemoryBudgetError("macOS reports critical memory pressure.")
                parent = footprint(os.getpid())[0]
                audit.parent_peak = max(audit.parent_peak, parent)
                now = time.monotonic()
                usage = footprint(child.pid)
                if usage is not None:
                    audit.peak = max(audit.peak, parent + usage[1])
                    live = parent + usage[0]
                    if watchdog.exceeded(live, now):
                        raise ChunkMemoryError(f"Suno Rescue stayed above its physical memory ceiling ({live:,} bytes).")
                if now >= next_audio_poll:
                    next_audio_poll = now + 0.2
                    active = supervisor.input_active()
                    if active != paused:
                        send(signal.SIGSTOP if active else signal.SIGCONT)
                        paused = active
                stop.wait(0.025)
        except MemoryBudgetError as exc:
            audit.failure = exc
            send(signal.SIGKILL)
            child.wait()
        except Exception as exc:
            audit.failure = exc
            _terminate(child, send)

    thread = threading.Thread(target=watch, name="suno-rescue-memory-watchdog")
    thread.start()
    try:
        yield audit
    finally:
        stop.set()
        thread.join()


def run_stage_process(spec, directory, supervisor, on_chunk):
    validate_mps_watermark()
    ssd = supervisor.ssd
    # Check the interpreter's resolved path and venv so dependencies also live on the SSD.
    executable = Path(sys.executable)
    for path in (executable.resolve(strict=True), Path(sys.prefix).resolve(strict=True)):
        ssd.path(path)
    while supervisor.input_active():
        supervisor.check()
        time.sleep(0.2)
    supervisor.check()

    parent = footprint(os.getpid())[0]
    if pressure() >= CRITICAL_PRESSURE:
        raise MemoryBudgetError("macOS reports critical memory pressure.")
    limit = MODEL_MEMORY_CEILING - parent
    if limit < MODEL_PROCESS_FLOOR:
        raise MemoryBudgetError("Suno Rescue has insufficient headroom in the worker's memory budget.")
    payload = json.dumps({**spec, "worker_limit": limit}, allow_nan=False).encode() + b"\n"
    own_group = os.environ.get("STUDIOHUB_SUPERVISED_WORKER") != "1" and "v3" not in spec
    with subprocess.Popen(
        [str(executable), "-B", "-m", "studio_worker.suno_rescue", "--model-stage"],
        cwd=directory, env=_environment(), start_new_session=own_group,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, pass_fds=inference_lock_fds(),
    ) as child:
        def send(sig):
            with suppress(ProcessLookupError):
                (os.killpg if own_group else os.kill)(child.pid, sig)

        try:
            with child.stdin:
                child.stdin.write(payload)
            response = None
            with watch_stage(child, send, supervisor) as audit:
                for line in child.stdout:
                    event = json.loads(line)
                    if "chunk" in event:
                        on_chunk(*event["chunk"])
                    else:
                        response = event
                child.wait()
        except BaseException:
            _terminate(child, send)
            raise

    if audit.failure is not None:
        raise audit.failure
    supervisor.check()
    if response is not None and "error" in response:
        error = {"memory": MemoryBudgetError, "chunk_memory": ChunkMemoryError,
                 "backend": BackendError}.get(response["kind"], RuntimeError)
        raise error(f"{spec['id']}: {response['error']}")
    if child.returncode or response is None:
        raise RuntimeError(f"{spec['id']} exited with status {child.returncode}. See stderr.")
    return max(audit.peak, max(parent, audit.parent_peak) + response["peak_memory_bytes"])


@contextmanager
def protocol_stdout():
    """Reserve stdout for NDJSON, including when a native library writes to FD 1."""
    with os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1) as protocol:
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

        def emit(event):
            print(json.dumps(event, allow_nan=False), file=protocol, flush=True)

        yield emit


def terminate_on_sigterm(_signal, _frame):
    raise SystemExit(143)


def child_main():
    signal.signal(signal.SIGTERM, terminate_on_sigterm)
    with protocol_stdout() as emit:
        try:
            spec = json.load(sys.stdin)
            validate_mps_watermark()
            import mlx.core as mx
            import torch

            if spec["backend"] in CPU_BACKENDS:
                torch.set_num_threads(4)
            budget = configure_memory(mx, torch, spec["backend"], spec["worker_limit"])
            from .backends import execute_stage

            def chunk(completed, total, eta):
                check_chunk_memory(spec, mx, torch.mps, budget)
                emit({"chunk": [completed, total, eta]})

            execute_stage(spec, mx, torch, chunk)
            if pressure() >= CRITICAL_PRESSURE:
                raise MemoryBudgetError("macOS reports critical memory pressure.")
            emit({"peak_memory_bytes": footprint(os.getpid())[1]})
            return 0
        except Exception as exc:
            message = str(exc).split("Use PYTORCH_MPS_HIGH_WATERMARK_RATIO=0.0", 1)[0].strip()
            if isinstance(exc, ChunkMemoryError):
                kind = "chunk_memory"
            elif isinstance(exc, MemoryBudgetError):
                kind = "memory"
            elif is_allocation_failure(exc):
                kind = "chunk_memory"
            elif isinstance(exc, BackendError):
                kind = "backend"
            else:
                kind = "failure"
            emit({"kind": kind, "error": message or type(exc).__name__})
            return 1
