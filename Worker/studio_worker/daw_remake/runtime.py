"""SSD stage admission, cancellation and memory accounting for standalone remake."""

import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from contextlib import nullcontext, suppress
from pathlib import Path

from ..release3.runtime import pressure
from ..storage import inference_lock_fds
from ..suno_rescue.macos import footprint
from ..vocal_align.runtime import process_memory


MEMORY_LIMIT = 2_500_000_000
MODEL_HEADROOM = 130_000_000
MEMORY_EXIT = 78
WORKER_ROOT = Path(__file__).resolve().parents[2]


class RemakeError(RuntimeError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def peak_bytes(pid):
    if sys.platform == "darwin":
        usage = footprint(pid)
        return usage[1] if usage is not None else 0
    return process_memory(pid)


def _fail_memory(limit, peak):
    return RemakeError("memory_budget_exceeded", f"DAW Remake measured {peak:,} bytes at a {limit:,}-byte limit.")


def _terminate(child):
    if child.returncode is not None:
        return
    with suppress(ProcessLookupError):
        child.terminate()
        child.send_signal(signal.SIGCONT)
    try:
        child.wait(timeout=2)
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait()


def daw_input_active(supervisor):
    if supervisor is None:
        return False
    if supervisor.input_active():
        return True
    audio = supervisor.recording
    if audio is None:
        return False  # StudioMLBridge already owns pausing in supervised mode.
    for process in audio.read(1, b"prs#") or ():
        if audio.bundle_id(process) == "com.image-line.flstudio" and audio.read(process, b"piri") != [0]:
            devices = audio.read(process, b"pdv#", b"inpt") or audio.read(1, b"dIn ")
            if not devices or any(audio.read(device, b"gone") != [0] for device in devices):
                return True
    return False


class StageRunner:
    def __init__(self, ssd, check, input_active=lambda: False, report=lambda *_: None):
        self.ssd = ssd
        self.check = check
        self.input_active = input_active
        self.report = report

    def _wait_for_input(self):
        while self.input_active():
            self.check()
            time.sleep(0.15)
        self.check()

    def call(self, command, directory, *, name=None, model=False):
        self._wait_for_input()
        if pressure() != 1:
            raise RemakeError("memory_budget_exceeded", "DAW Remake needs normal system memory pressure.")
        parent = peak_bytes(os.getpid())
        limit = MEMORY_LIMIT - (MODEL_HEADROOM if model else 0)
        if parent >= limit:
            raise _fail_memory(limit, parent)
        scratch = str(self.ssd.path(directory))
        env = {
            **os.environ,
            "PYTHONPATH": str(WORKER_ROOT),
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONNOUSERSITE": "1",
            "STUDIOHUB_SSD_ROOT": str(self.ssd.root),
            "TMPDIR": scratch,
            "TEMP": scratch,
            "TMP": scratch,
            "OMP_NUM_THREADS": "1",
            "VECLIB_MAXIMUM_THREADS": "1",
            "PYTORCH_MPS_HIGH_WATERMARK_RATIO": "0.12",
            "PYTORCH_MPS_LOW_WATERMARK_RATIO": "0.10",
            "STUDIOHUB_REMAKE_STAGE_BYTES": str(limit - parent),
        }
        try:
            child = subprocess.Popen(
                command, cwd=directory, env=env, stdin=subprocess.DEVNULL, stdout=2, stderr=2,
                pass_fds=inference_lock_fds(),
            )
        except FileNotFoundError as exc:
            raise RemakeError("unsupported_backend", f"Required stage executable is missing: {command[0]}") from exc

        peak = parent
        paused = False
        next_input_check = 0.0
        try:
            while True:
                self.check()
                if pressure() >= 4:
                    raise RemakeError("memory_budget_exceeded", "macOS reports critical memory pressure.")
                parent = max(parent, peak_bytes(os.getpid()))
                peak = max(peak, parent + peak_bytes(child.pid))
                if peak >= limit:
                    raise _fail_memory(limit, peak)
                pid, status, usage = os.wait4(child.pid, os.WNOHANG)
                if pid:
                    child.returncode = os.waitstatus_to_exitcode(status)
                    rss = usage.ru_maxrss if sys.platform == "darwin" else usage.ru_maxrss * 1024
                    peak = max(peak, parent + rss)
                    if peak >= limit:
                        raise _fail_memory(limit, peak)
                    break
                now = time.monotonic()
                if now >= next_input_check:
                    active = self.input_active()
                    if paused != active:
                        with suppress(ProcessLookupError):
                            child.send_signal(signal.SIGSTOP if active else signal.SIGCONT)
                        paused = active
                    next_input_check = now + 0.15
                time.sleep(0.02)
        finally:
            _terminate(child)
        self.check()
        if child.returncode == MEMORY_EXIT:
            raise RemakeError("memory_budget_exceeded", f"Stage {name or command[0]} reached its memory limit.")
        if child.returncode:
            raise RemakeError("stage_failed", f"Stage {name or command[0]} exited with status {child.returncode}. See stderr.")
        self.report(name or Path(command[0]).name, peak)

    def stage(self, name, payload, work, *, model=False):
        lock = self.ssd.model_stage_lock(self.check) if model else nullcontext()
        with lock:
            self._stage(name, payload, work, model)

    def model_stage(self, name, payload, work):
        # The caller already owns the shared lock while resolving or converting model assets.
        self._stage(name, payload, work, True)

    def _stage(self, name, payload, work, model):
        with tempfile.TemporaryDirectory(prefix=f"{name}-", dir=work) as directory:
            request = Path(directory) / "stage.json"
            request.write_text(json.dumps(payload, allow_nan=False), encoding="utf-8")
            self.call([sys.executable, "-B", "-m", "studio_worker.daw_remake.stage", name, str(request)],
                      directory, name=name, model=model)
