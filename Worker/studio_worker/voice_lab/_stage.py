"""Model-owning process. A process runs one registered stage and then exits."""

import gc
import json
import os
import sys
import traceback
from contextlib import ExitStack
from pathlib import Path

from ..release3.runtime import (
    MODEL_MEMORY_CEILING, MODEL_MEMORY_TARGET, StageMemory, clear_model_caches, is_allocation_failure,
    physical_bytes, stage_footprint,
)
from . import drivers, rvc, seed
from .models import RVC, SEED, VoiceLabError, read_json
from .stages import check_positive_mps_limit


TORCH_DRIVERS = {
    ("universr", "universr"): drivers.universr,
    ("soulx-singer-svc", "content"): drivers.whisper,
    ("soulx-singer-svc", "acoustic"): drivers.soulx_acoustic,
    ("soulx-singer-svc", "vocoder"): drivers.soulx_vocoder,
    (SEED, "train"): seed.train,
}
for model in ("yingmusic-svc", SEED):
    TORCH_DRIVERS.update({(model, "content"): drivers.whisper, (model, "speaker"): drivers.campplus,
                          (model, "acoustic"): seed.acoustic, (model, "vocoder"): drivers.bigvgan})


def _driver(job):
    if job["driver"] == "adapter":
        return drivers.load_adapter
    model, stage, backend = job["model_id"], job["stage"], job["backend"]
    if (model, stage, backend) == ("swiftf0", "pitch", "onnx_cpu"):
        return drivers.swiftf0
    if (model, stage, backend) == ("rmvpe", "pitch", "pytorch_cpu"):
        return drivers.rmvpe
    if model == RVC:
        if stage == "inspect" and backend == "pytorch_cpu":
            return rvc.inspect
        if stage == "content":
            encoder = job["params"]["encoder"]
            if encoder == "ContentVec" and backend == "mlx":
                return rvc.contentvec
            if encoder == "SPIN" and backend in ("pytorch_mps", "pytorch_cpu"):
                return rvc.spin
        if backend == "mlx" and stage in ("acoustic", "vocoder"):
            return rvc.acoustic if stage == "acoustic" else rvc.vocoder
    if backend.startswith("pytorch_") and (model, stage) in TORCH_DRIVERS:
        return TORCH_DRIVERS[model, stage]
    drivers.unsupported(f"No built-in {backend} driver for {model}/{stage}.")


class ModelMemory:
    def __init__(self, job):
        self.torch = self.mx = self.mps = None
        self.device = "cpu"
        self.gpu_peak = 0
        backend = job["backend"]
        check_positive_mps_limit()
        if backend == "mlx":
            import mlx.core as mx

            self.mx = mx
            self.device = "gpu"
            mx.set_cache_limit(0)
            mx.reset_peak_memory()
        if backend.startswith("pytorch_"):
            import torch

            self.torch = torch
            torch.set_default_dtype(torch.float32)
            torch.set_num_threads(4 if backend == "pytorch_cpu" else 1)
            if backend == "pytorch_mps":
                if not torch.backends.mps.is_available():
                    drivers.unsupported("This profile requires PyTorch MPS.")
                self.device = "mps"
                self.mps = torch.mps
        self.parent = os.getppid()
        self.memory = StageMemory(VoiceLabError, mx=self.mx, mps=self.mps)
        self.check()

    def clear_caches(self):
        clear_model_caches(mx=self.mx, mps=self.mps)

    def near_memory_target(self, *, force_cleanup=False):
        if force_cleanup:
            self.clear_caches()
        else:
            self.memory.check(force=True, peer_pid=self.parent)
        return physical_bytes() + stage_footprint(self.parent)[0] >= MODEL_MEMORY_TARGET

    def check(self):
        self.memory.check(peer_pid=self.parent)
        metal = 0
        if self.mx is not None:
            metal = self.mx.get_peak_memory()
        elif self.mps is not None:
            metal = self.mps.driver_allocated_memory()
        self.gpu_peak = max(self.gpu_peak, metal)
        return {"peak_footprint_bytes": stage_footprint(os.getpid())[1], "peak_gpu_bytes": self.gpu_peak}

    def between_chunks(self):
        if self.mx is not None:
            self.mx.synchronize()
            self.mx.clear_cache()
        if self.mps is not None:
            self.mps.synchronize()
            self.mps.empty_cache()
        self.check()


def _execute(job):
    from .stages import Volume

    volume = Volume(os.environ["STUDIOHUB_SSD_ROOT"])
    stage_dir = volume.path(Path.cwd())
    files = job["files"]
    paths = [volume.path(path) for path in files.get("libraries", ())]
    if source := files.get("source"):
        paths.insert(0, volume.path(source))
    sys.path[:0] = [str(path) for path in paths]
    guard = ModelMemory(job)

    def deny_nested_process(event, _args):
        if event in {"subprocess.Popen", "os.fork", "os.forkpty", "os.posix_spawn", "os.exec", "os.system"}:
            raise VoiceLabError("unsupported_backend", "A Voice Lab model driver must run in one process.")

    sys.addaudithook(deny_nested_process)

    def checkpoint():
        if not volume.path(stage_dir).is_dir():
            raise VoiceLabError("ssd_unavailable", "Voice Lab stage directory disappeared.")
        guard.check()

    job["checkpoint"] = checkpoint
    job["clear_caches"] = guard.clear_caches
    if job["driver"] == "adapter":
        gpu = job["backend"] in {"mlx", "pytorch_mps", "coreml"}
        job.update(budget=MODEL_MEMORY_CEILING, ceiling=MODEL_MEMORY_CEILING,
                   gpu_budget=MODEL_MEMORY_CEILING if gpu else 0, near_memory_target=guard.near_memory_target)
    load = _driver(job)
    if job["model_id"] == RVC and job["stage"] in ("acoustic", "vocoder"):
        job["rvc_config"] = rvc.check_checkpoint(job["params"]["weights"])
        gc.collect()

    with ExitStack() as stack:
        torch = guard.torch
        if torch is not None:
            stack.enter_context(torch.autocast("mps", enabled=False))
            stack.enter_context(torch.autocast("cpu", enabled=False))
            if job["stage"] == "train":
                stack.enter_context(drivers.contiguous_adam(torch))
            else:
                stack.enter_context(torch.no_grad())

        process = load(job, torch, guard.device)
        for task in job["tasks"]:
            checkpoint()
            if torch is not None and "seed" in task:
                torch.manual_seed(task["seed"])
            output = volume.path(task["output"])
            if not output.is_relative_to(stage_dir) or output.exists():
                raise VoiceLabError("stage_failed", "Invalid model-stage output path.")
            process(task)
            guard.between_chunks()
            if not output.is_file() or not output.stat().st_size:
                raise VoiceLabError("stage_failed", "Voice Lab stage did not write its output.")

    del process
    gc.collect()
    guard.between_chunks()
    Path(job["stats"]).write_text(json.dumps(guard.check()), encoding="utf-8")


def _failure(error):
    if isinstance(error, VoiceLabError):
        return error.code, str(error)
    message = str(error)
    lowered = message.lower()
    if is_allocation_failure(error):
        return "memory_budget_exceeded", message
    if isinstance(error, (ImportError, NotImplementedError)) or ("mps" in lowered and "not implemented" in lowered):
        return "unsupported_backend", message
    return "stage_failed", message


if __name__ == "__main__":
    os.dup2(2, 1)
    job = read_json(Path(sys.argv[1]))
    try:
        _execute(job)
    except Exception as error:
        traceback.print_exc(file=sys.stderr)
        code, message = _failure(error)
        Path(job["error"]).write_text(json.dumps({"code": code, "message": message}), encoding="utf-8")
        raise SystemExit(1)
