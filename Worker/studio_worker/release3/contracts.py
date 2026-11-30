"""Public request, job context and pending artifact types."""

import math
import os
from dataclasses import dataclass
from pathlib import Path
from time import sleep
from typing import Callable, TypeVar

from .profiles import stage_budget
from .runtime import StageMemory


T = TypeVar("T")


class V3Error(RuntimeError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


@dataclass(frozen=True, slots=True)
class V3Request:
    id: str
    module: str
    input: Path
    options: dict
    commercial_safe_only: bool = False
    action: str = "v3"


@dataclass(frozen=True, slots=True)
class V3Artifact:
    role: str
    path: Path
    media_type: str


class V3JobContext:
    def __init__(self, request, ssd, work_dir, emit, check_cancelled, *, supervisor=None):
        self.request = request
        self.ssd = ssd
        self.ssd_root = ssd.root
        self.work_dir = work_dir
        self.supervisor = supervisor
        self._emit = emit
        self._check_cancelled = check_cancelled
        self._progress = 0.0
        self._memory = None
        self.stage_lock_fds = ()
        self.verified_assets = set()

    @property
    def stage_lock_fd(self):
        return self.stage_lock_fds[0] if self.stage_lock_fds else None

    @property
    def model_lock_fd(self):
        return self.stage_lock_fd

    def check_cancelled(self):
        try:
            if not self.ssd.path(self.work_dir).is_dir():
                raise OSError("V3 work directory disappeared.")
        except (OSError, ValueError) as exc:
            raise V3Error("ssd_unavailable", str(exc)) from exc
        self._check_cancelled()
        if self._memory is not None:
            self._memory.check()

    def emit(self, event):
        self.check_cancelled()
        event = dict(event)
        if event.get("event") == "progress":
            progress = event.get("progress")
            if type(progress) not in (int, float) or not math.isfinite(progress) or not 0 <= progress < 1:
                raise V3Error("stage_failed", "A stage reported invalid progress.")
            stage = event.get("stage")
            if not isinstance(stage, str) or not stage.strip():
                raise V3Error("stage_failed", "A stage reported an invalid name.")
            self._progress = max(self._progress, progress)
            event["progress"] = self._progress
            event["stage"] = f"{self.request.module}.{stage.split('.', 1)[-1]}"
        elif event.get("event") not in ("warning", "download_progress"):
            raise V3Error("stage_failed", "Only the Worker can emit a terminal event.")
        self._emit(event)

    def run_stage(self, stage: str, model_id: str, profile_id: str, body: Callable[[], T]) -> T:
        self.check_cancelled()
        if self.stage_lock_fds:
            raise V3Error("stage_failed", "Model stages cannot be nested.")
        try:
            ratio = float(os.getenv("PYTORCH_MPS_HIGH_WATERMARK_RATIO", "1"))
        except ValueError:
            ratio = 0
        if not math.isfinite(ratio) or ratio <= 0:
            raise V3Error("memory_budget_exceeded", "PYTORCH_MPS_HIGH_WATERMARK_RATIO must be finite and positive.")
        while self.supervisor is not None and self.supervisor.input_active():
            self.check_cancelled()
            sleep(.20)
        with self.ssd.model_stage_lock(self.check_cancelled) as fds:
            budget = stage_budget(self, stage, model_id, profile_id)
            self._memory = StageMemory(budget)
            self.stage_lock_fds = fds
            try:
                self._memory.check(force=True)
                result = body()
                self.check_cancelled()
                self._memory.check(force=True)
                return result
            finally:
                self.stage_lock_fds = ()
                self._memory = None
