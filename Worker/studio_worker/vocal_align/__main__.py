"""Run one V3 auto-aligner request without the Release 3 Worker router."""

import json
import os
import shutil
import signal
import sys
import uuid
from dataclasses import asdict
from types import SimpleNamespace

from .job import _root, run
from .warp import AlignmentError


def _publish(request, emit, check_signal):
    check_signal()
    ssd = _root(os.getenv("STUDIOHUB_SSD_ROOT"))
    with ssd.temporary_workspace():
        return _run_and_publish(request, emit, check_signal, ssd)


def _run_and_publish(request, emit, check_signal, ssd):
    jobs = ssd.path("tmp/v3")
    job_id = str(uuid.uuid4())
    ready = ssd.path(f"outputs/v3/{job_id}")
    work = ssd.path(f"tmp/v3/{job_id}")
    jobs.mkdir(parents=True, exist_ok=True)
    ready.parent.mkdir(parents=True, exist_ok=True)

    work.mkdir(mode=0o700)
    try:
        def check_cancelled():
            check_signal()
            try:
                if not ssd.path(work).is_dir():
                    raise OSError("The working directory disappeared.")
            except (OSError, ValueError) as exc:
                raise AlignmentError("ssd_unavailable", f"StudioHub SSD disappeared: {exc}") from exc

        ctx = SimpleNamespace(ssd_root=ssd.root, work_dir=work, emit=emit, check_cancelled=check_cancelled)
        artifacts = run(request, ctx)
        result = []
        for artifact in artifacts:
            item = asdict(artifact)
            item["path"] = str(ready / artifact.path.relative_to(work / "aligned"))
            result.append(item)
        check_cancelled()
        (work / "aligned").rename(ready)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return {"event": "result", "progress": 1.0, "output_dir": str(ready), "artifacts": result}


def main():
    cancelled = False

    def cancel(_signum, _frame):
        nonlocal cancelled
        cancelled = True

    def check_signal():
        if cancelled:
            raise AlignmentError("cancelled", "Vocal alignment was cancelled.")

    signal.signal(signal.SIGTERM, cancel)
    signal.signal(signal.SIGINT, cancel)
    envelope = {"id": None}

    def emit(event):
        print(json.dumps(envelope | event, ensure_ascii=False, allow_nan=False), flush=True)

    try:
        try:
            data = json.loads(sys.stdin.readline())
        except (ValueError, RecursionError) as exc:
            raise AlignmentError("invalid_request", f"Invalid NDJSON request: {exc}") from exc
        if not isinstance(data, dict) or not isinstance(data.get("id"), str) or not data["id"].strip():
            raise AlignmentError("invalid_request", "Request requires a nonempty string id.")
        envelope.update(id=data["id"], action="v3", module="auto_aligner")
        if data.get("action") != "v3" or data.get("module") != "auto_aligner":
            raise AlignmentError("invalid_request", "Expected action v3 and module auto_aligner.")
        request = SimpleNamespace(input=data.get("input"), options=data.get("options"),
                                  commercial_safe_only=data.get("commercial_safe_only", False))
        emit(_publish(request, emit, check_signal))
    except Exception as exc:
        if isinstance(exc, AlignmentError):
            code = exc.code
        elif isinstance(exc, MemoryError):
            code = "memory_budget_exceeded"
        else:
            code = "stage_failed"
        emit({"event": "error", "code": code, "message": str(exc)})
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
