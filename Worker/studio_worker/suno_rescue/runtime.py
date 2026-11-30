"""Run each model in a fresh process with bounded Metal and physical memory."""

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

from ..storage import inference_lock_fds
from .macos import footprint


MAX_MEMORY = 4_500_000_000
# Stop at a lower threshold to leave room for already submitted Metal work.
WATCHDOG_MARGIN = 350_000_000
MODEL_PROCESS_FLOOR = 1_500_000_000
WORKER_ROOT = Path(__file__).resolve().parents[2]
CPU_BACKENDS = {"pymss-cpu", "universr-cpu"}


class MemoryBudgetError(RuntimeError):
    pass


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
    # Both frameworks share unified memory. Keep CPU and graph bookkeeping headroom.
    idle_backend = 200_000_000
    # Apollo has a 38 MB checkpoint and serializes both channels. The watchdog
    # independently enforces the combined physical-footprint threshold.
    cpu_reserve = 150_000_000 if backend == "apollo-mlx" else 950_000_000
    budget = effective - cpu_reserve - idle_backend
    mlx_limit = idle_backend if backend in CPU_BACKENDS else budget
    mx.set_cache_limit(0)
    mx.set_memory_limit(mlx_limit)
    mx.reset_peak_memory()
    torch.mps.set_per_process_memory_fraction(idle_backend / mps_recommended)
    return budget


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
        try:
            while child.poll() is None and not stop.is_set():
                supervisor.check()
                audit.parent_peak = max(audit.parent_peak, footprint(os.getpid())[0])
                usage = footprint(child.pid)
                if usage is not None:
                    audit.peak = max(audit.peak, audit.parent_peak + usage[1])
                    if audit.peak >= MAX_MEMORY - WATCHDOG_MARGIN:
                        raise MemoryBudgetError(f"Suno Rescue stopped at the physical memory watchdog threshold "
                                                f"({audit.peak:,} bytes peak).")
                now = time.monotonic()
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
    limit = MAX_MEMORY - parent - WATCHDOG_MARGIN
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
        error = {"memory": MemoryBudgetError, "backend": BackendError}.get(response["kind"], RuntimeError)
        raise error(f"{spec['id']}: {response['error']}")
    if child.returncode or response is None:
        raise RuntimeError(f"{spec['id']} exited with status {child.returncode}. See stderr.")
    peak = max(audit.peak, max(parent, audit.parent_peak) + response["peak_memory_bytes"])
    if peak >= MAX_MEMORY - WATCHDOG_MARGIN:
        raise MemoryBudgetError("Suno Rescue stopped at the physical memory watchdog threshold.")
    return peak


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

            def check():
                peak = footprint(os.getpid())[1]
                metal = mx.get_peak_memory() + torch.mps.driver_allocated_memory()
                if peak >= spec["worker_limit"] or metal > budget:
                    raise MemoryBudgetError(
                        f"Suno Rescue reached the stage memory budget (physical {peak:,}/{spec['worker_limit']:,} bytes, "
                        f"Metal {metal:,}/{budget:,} bytes)."
                    )

            def chunk(completed, total, eta):
                check()
                emit({"chunk": [completed, total, eta]})

            execute_stage(spec, mx, torch, chunk)
            check()
            emit({"peak_memory_bytes": footprint(os.getpid())[1]})
            return 0
        except Exception as exc:
            message = str(exc).split("Use PYTORCH_MPS_HIGH_WATERMARK_RATIO=0.0", 1)[0].strip()
            out_of_memory = ("out of memory", "unable to allocate", "failed to allocate")
            if isinstance(exc, (MemoryBudgetError, MemoryError)) or any(s in message.lower() for s in out_of_memory):
                kind = "memory"
            elif isinstance(exc, BackendError):
                kind = "backend"
            else:
                kind = "failure"
            emit({"kind": kind, "error": message or type(exc).__name__})
            return 1
