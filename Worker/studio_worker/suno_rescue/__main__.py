"""Standalone NDJSON entry point for Suno Rescue."""

import json
import signal
import sys

from . import run_suno_rescue
from .runtime import child_main, protocol_stdout, terminate_on_sigterm


def main():
    if sys.argv[1:] == ["--model-stage"]:
        return child_main()
    signal.signal(signal.SIGTERM, terminate_on_sigterm)
    with protocol_stdout() as emit:
        for line in sys.stdin:
            if not line.strip():
                continue
            request_id = None
            try:
                request = json.loads(line)
                if isinstance(request, dict) and isinstance(request.get("id"), str):
                    request_id = request["id"]
                run_suno_rescue(request, emit)
            except (OSError, RuntimeError, TypeError, ValueError) as exc:
                emit({"id": request_id, "event": "error", "message": str(exc)})
    return 0


if __name__ == "__main__":
    sys.exit(main())
