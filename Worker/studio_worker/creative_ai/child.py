"""Entry point for an isolated, single-model MLX stage."""

import json
import os
import sys
import traceback
from pathlib import Path

from ..release3.runtime import clear_model_caches, is_allocation_failure, stage_footprint
from ..vocal_align.runtime import stage_memory
from ..storage import SSD
from .assets import model_assets
from .runtime import CreativeError, ssd_path


def run(stage, model, job, send):
    from . import sam_audio, vocal_to_bgm
    import mlx.core as mx

    stages = {
        "ace_plan": vocal_to_bgm.plan, "ace_text": vocal_to_bgm.encode_text,
        "ace_vae_encode": vocal_to_bgm.encode_vocal, "ace_dit": vocal_to_bgm.diffuse,
        "ace_vae_decode": vocal_to_bgm.decode_bgm,
        "sam_text": sam_audio.encode_text, "sam_separate": sam_audio.infer,
    }
    ssd = SSD(os.environ["STUDIOHUB_SSD_ROOT"])
    payload = json.loads(ssd_path(ssd, job).read_text())
    mx.set_default_device(mx.gpu)
    mx.set_cache_limit(0)
    mx.reset_peak_memory()
    parent = os.getppid()
    memory = stage_memory(CreativeError)

    def check(force=False):
        ssd_path(ssd, payload["scratch"])
        memory.check(force=force, peer_pid=parent)

    def notify(progress, **counts):
        send(dict(progress=progress, counts=counts))

    try:
        check()
        directory = model_assets(ssd, model)
        check()
        stages[stage](payload, directory, mx, check, notify)
        mx.synchronize()
        check(force=True)
        if os.getenv("STUDIOHUB_CREATIVE_PROFILE") == "1":
            peak = stage_footprint(os.getpid())[1]
            print(f"[creative_ai] {stage} process_peak_bytes={peak} mlx_peak_bytes={mx.get_peak_memory()}",
                  file=sys.stderr)
    finally:
        clear_model_caches(mx=mx)


def main():
    # The original pipe carries structured events. Even native fd 1 logs go to stderr.
    sys.stdout.flush()
    with os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1) as events:
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

        def send(event):
            events.write(json.dumps(event, ensure_ascii=False, allow_nan=False) + "\n")

        try:
            stage, model, job = sys.argv[1:]
            run(stage, model, Path(job), send)
        except CreativeError as exc:
            send(dict(error=exc.code, message=str(exc)))
            return 1
        except ImportError as exc:
            send(dict(error="unsupported_backend", message=f"Creative MLX runtime unavailable: {exc}"))
            return 1
        except Exception as exc:
            traceback.print_exc(file=sys.stderr)
            code = "memory_budget_exceeded" if is_allocation_failure(exc) else "stage_failed"
            send(dict(error=code, message=str(exc)))
            return 1
        send(dict(done=True))
        return 0


if __name__ == "__main__":
    sys.exit(main())
