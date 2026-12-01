"""Read one standalone v3-style NDJSON request and return the manifest path."""

import json
import os
import signal
import sys

from . import run_remake
from .runtime import RemakeError


def main():
    cancelled = False
    envelope = {"id": None, "action": "v3", "module": "daw_remake"}

    def cancel(*_):
        nonlocal cancelled
        cancelled = True

    def check():
        if cancelled:
            raise RemakeError("cancelled", "DAW Remake was cancelled.")

    signal.signal(signal.SIGTERM, cancel)
    signal.signal(signal.SIGINT, cancel)

    with os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1) as protocol:
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

        def emit(event):
            print(json.dumps(envelope | event, ensure_ascii=False, allow_nan=False), file=protocol, flush=True)

        try:
            request = json.loads(sys.stdin.readline())
            if not isinstance(request, dict) or not isinstance(request.get("id"), str) or not request["id"].strip():
                raise ValueError("Expected one request with a nonempty id.")
            envelope["id"] = request["id"]
            if request.get("action") != "v3" or request.get("module") != "daw_remake":
                raise ValueError("Expected action v3 and module daw_remake.")
            source = request.get("input")
            if not isinstance(source, str) or not os.path.isabs(source):
                raise ValueError("input must be an absolute audio path.")
            path = run_remake(source, options=request.get("options"), emit=emit, check_cancelled=check)
            emit({"event": "result", "progress": 1.0, "output_dir": str(path.parent),
                  "manifest_path": str(path), "artifacts": [
                      {"role": "remake_manifest", "path": str(path), "media_type": "application/json"},
                  ]})
        except Exception as exc:
            code = getattr(exc, "code", "memory_budget_exceeded" if isinstance(exc, MemoryError)
                           else "invalid_request" if isinstance(exc, (ValueError, FileNotFoundError)) else "stage_failed")
            emit({"event": "error", "code": code, "message": str(exc)})
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
