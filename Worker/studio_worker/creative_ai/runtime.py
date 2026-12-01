"""SSD paths, V3 progress and supervision shared by the creative stages."""

import json
import math
import os
import selectors
import signal
import subprocess
import sys
from contextlib import suppress
from pathlib import Path
from time import monotonic, sleep

from ..storage import SSD
from ..release3.contracts import V3Artifact
from ..release3.runtime import MODEL_MEMORY_CEILING, is_allocation_failure, physical_bytes


WORKER_ROOT = Path(__file__).resolve().parents[2]
CATALOG = WORKER_ROOT / "presets" / "models_creative.json"


class CreativeError(RuntimeError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def read_catalog():
    with CATALOG.open(encoding="utf-8") as file:
        return json.load(file)


def allow_model(model, commercial_safe_only):
    if commercial_safe_only and model["license_tier"] != "commercial_safe":
        raise CreativeError("license_tier_blocked", "The selected model is unavailable in commercial-safe mode.")


def ssd_path(ssd, path):
    try:
        return ssd.path(path)
    except (OSError, ValueError) as exc:
        raise CreativeError("ssd_unavailable", str(exc)) from exc


def open_job(ctx, source):
    try:
        ssd = SSD(ctx.ssd_root)
    except OSError as exc:
        raise CreativeError("ssd_unavailable", "The external SSD is unavailable.") from exc
    work = ssd_path(ssd, ctx.work_dir)
    if work == ssd.root or not work.is_dir():
        raise CreativeError("ssd_unavailable", "The V3 work directory is unavailable.")
    if not Path(source).is_absolute():
        raise CreativeError("invalid_request", "The input audio path must be absolute.")
    source = ssd_path(ssd, source)
    if not source.is_file():
        raise CreativeError("invalid_request", f"Input audio does not exist: {source}")
    return ssd, work, source


def child_environment(root):
    ssd = SSD(root)
    env = os.environ.copy()
    env["STUDIOHUB_SSD_ROOT"] = str(ssd.root)
    # Never inherit an unlimited (zero) MPS watermark. These stages use MLX/Metal.
    env["PYTORCH_MPS_HIGH_WATERMARK_RATIO"] = "0.3"
    env.pop("PYTHONHOME", None)
    env.update(PYTHONPATH=str(WORKER_ROOT), PYTHONDONTWRITEBYTECODE="1", PYTHONNOUSERSITE="1",
               TOKENIZERS_PARALLELISM="false", HF_HUB_DISABLE_TELEMETRY="1",
               HF_HUB_DISABLE_PROGRESS_BARS="1", HF_HUB_DISABLE_IMPLICIT_TOKEN="1")
    env.setdefault("HF_HUB_DISABLE_XET", "1")
    directories = {
        "TMPDIR": "tmp", "TMP": "tmp", "TEMP": "tmp", "XDG_CACHE_HOME": ".cache",
        "XDG_CONFIG_HOME": ".config", "XDG_DATA_HOME": ".local/share", "XDG_STATE_HOME": ".local/state",
        "HF_HOME": ".cache/huggingface", "HF_HUB_CACHE": ".cache/huggingface/hub",
        "HUGGINGFACE_HUB_CACHE": ".cache/huggingface/hub", "HF_XET_CACHE": ".cache/huggingface/xet",
        "HF_ASSETS_CACHE": ".cache/huggingface/assets", "TORCH_HOME": ".cache/torch",
        "HF_MODULES_CACHE": ".cache/huggingface/modules", "NUMBA_CACHE_DIR": ".cache/numba",
        "MPLCONFIGDIR": ".cache/matplotlib",
    }
    for name, relative in directories.items():
        path = ssd_path(ssd, relative)
        path.mkdir(parents=True, exist_ok=True)
        env[name] = str(path)
    return env


def _stage_lock_fds(ssd):
    """Keep the V3 stage lock open in a model child until it exits."""
    path = ssd_path(ssd, "tmp/studiohub-model.lock")
    if not path.is_file():
        return ()
    lock = path.stat()
    for name in os.listdir("/dev/fd"):
        if name.isdecimal():
            fd = int(name)
            with suppress(OSError):
                if fd > 2 and os.path.samestat(lock, os.fstat(fd)):
                    return (fd,)
    return ()


def _reap(process):
    if process.poll() is None:
        with suppress(ProcessLookupError):
            process.terminate()
            process.send_signal(signal.SIGCONT)
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            with suppress(ProcessLookupError):
                process.kill()
            process.wait()


def run_child(argv, *, cwd, env, ctx, on_line, native_logs=False):
    import mlx.core as mx

    from ..release3.profiles import LARGE_MODEL_MODULES
    from .memory import MemoryGuard, recommended_working_set

    ssd = SSD(ctx.ssd_root)
    cwd = ssd_path(ssd, cwd)
    module = getattr(getattr(ctx, "request", None), "module", None)
    ceiling = MODEL_MEMORY_CEILING if module in LARGE_MODEL_MODULES else None
    guard = MemoryGuard(recommended_working_set(mx), live_ceiling=ceiling)
    ctx.check_cancelled()
    guard.check()
    with subprocess.Popen(
        argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT if native_logs else None,
        pass_fds=getattr(ctx, "stage_lock_fds", ()) or _stage_lock_fds(ssd),
    ) as process, selectors.DefaultSelector() as reader:
        # The app uses the inherited Worker process group for recording pause and cancellation.
        reader.register(process.stdout, selectors.EVENT_READ)
        buffered = b""
        supervisor = getattr(ctx, "supervisor", None)
        paused = False
        next_audio_poll = 0.0
        allocation_failure = None

        def forward(line):
            nonlocal allocation_failure
            message = line.decode("utf-8", errors="replace")
            if native_logs and is_allocation_failure(message):
                allocation_failure = message.strip()[:500]
            on_line(message)

        try:
            while True:
                ctx.check_cancelled()
                ssd_path(ssd, cwd)
                guard.check(process.pid, parent_bytes=physical_bytes())
                now = monotonic()
                if supervisor is not None and now >= next_audio_poll:
                    next_audio_poll = now + .2
                    recording = supervisor.input_active()
                    if recording != paused:
                        with suppress(ProcessLookupError):
                            # Avoid reaping here because wait4 records the final model footprint.
                            os.kill(process.pid, signal.SIGSTOP if recording else signal.SIGCONT)
                        paused = recording
                for key, _ in reader.select(timeout=0.15):
                    block = os.read(key.fd, 65_536)
                    if not block:
                        reader.unregister(key.fileobj)
                    buffered += block
                    lines = buffered.split(b"\n")
                    buffered = lines.pop()
                    for line in lines:
                        forward(line)
                if not reader.get_map():
                    finished, status, usage = os.wait4(process.pid, os.WNOHANG)
                    if finished:
                        process.returncode = os.waitstatus_to_exitcode(status)
                        if process.returncode == 0:
                            guard.check(process.pid, parent_bytes=physical_bytes(), exit_rss=usage.ru_maxrss)
                        break
                    # stdout can close before the process exits.
                    sleep(.05)
            if buffered:
                forward(buffered)
            ctx.check_cancelled()
            if process.returncode:
                if allocation_failure:
                    raise CreativeError("memory_budget_exceeded", allocation_failure)
                raise CreativeError("stage_failed", f"{Path(argv[0]).name} exited with status {process.returncode}. See stderr.")
            if env.get("STUDIOHUB_CREATIVE_PROFILE") == "1":
                print(f"[creative_ai] {Path(argv[0]).name} process_peak_bytes={guard.physical_peak}", file=sys.stderr)
        finally:
            _reap(process)


class Progress:
    def __init__(self, ctx):
        self.ctx = ctx
        self.value = -1.0
        self.stage = None

    def emit(self, stage, fraction, **counts):
        if math.isfinite(fraction) and 0.0 <= fraction < 1.0 and (
            self.value < fraction or (self.value == fraction and self.stage != stage)
        ):
            self.value = fraction
            self.stage = stage
            self.ctx.emit(dict(event="progress", stage=stage, progress=fraction, **counts))


def run_mlx_stage(ctx, stage, model_id, payload, on_progress):
    """One inference process per model stage. Intermediates cross via the SSD."""
    model = read_catalog()["models"][model_id]

    def body():
        ssd = SSD(ctx.ssd_root)
        cwd = ssd_path(ssd, payload["scratch"])
        env = child_environment(ssd.root)
        python = Path(env.get("STUDIOHUB_CREATIVE_PYTHON", sys.executable))
        if not python.is_absolute() or not ssd_path(ssd, python.parent).is_dir():
            raise CreativeError("unsupported_backend", "Use a Python environment on STUDIOHUB_SSD_ROOT.")
        executable = python.resolve()
        if not executable.is_relative_to(ssd.root) or not ssd_path(ssd, executable).is_file():
            raise CreativeError("unsupported_backend", "Use a Python environment on STUDIOHUB_SSD_ROOT.")
        job = cwd / f"{stage}.json"
        job.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        done = False

        def read_line(line):
            nonlocal done
            message = json.loads(line)
            if "error" in message:
                raise CreativeError(message["error"], message["message"])
            if message.get("done") is True:
                done = True
            elif "progress" in message:
                on_progress(message["progress"], **message.get("counts", {}))

        # Execute through the venv symlink so CPython discovers pyvenv.cfg.
        run_child([str(python), "-B", "-m", "studio_worker.creative_ai.child", stage, model_id, str(job)],
                  cwd=cwd, env=env, ctx=ctx, on_line=read_line)
        if not done:
            raise CreativeError("stage_failed", f"No completion event from {stage}.")

    return ctx.run_stage(f"creative_ai.{stage}", model_id, model["profile_id"], body)


def valid_wav(path, *, sample_rate=None, frames=None, channels=None, check_cancelled=lambda: None):
    import numpy as np
    import soundfile as sf

    try:
        with sf.SoundFile(path) as file:
            if (file.format not in {"WAV", "WAVEX", "RF64"} or file.subtype != "FLOAT" or file.frames <= 0
                    or file.channels not in (1, 2) or (channels and file.channels != channels)
                    or (sample_rate and file.samplerate != sample_rate) or (frames and file.frames != frames)):
                raise ValueError("Unexpected format, sample rate, channels or length.")
            count = 0
            for block in file.blocks(blocksize=65_536, dtype="float32", always_2d=True):
                check_cancelled()
                if not np.isfinite(block).all():
                    raise ValueError("Audio contains non-finite samples.")
                count += len(block)
            if count != file.frames:
                raise ValueError("Audio is truncated or contains non-finite samples.")
    except (OSError, ValueError, sf.LibsndfileError) as exc:
        raise CreativeError("stage_failed", f"Invalid float WAV at {path}: {exc}") from exc


def install_artifacts(ctx, ssd, work, sources):
    """Install validated stage outputs into the V3 work directory as a group."""
    ctx.check_cancelled()
    targets = [ssd_path(ssd, work / source.name) for source in sources]
    if any(path.exists() for path in targets):
        raise CreativeError("invalid_request", "The creative output already exists in the V3 work directory.")
    installed = []
    try:
        for source, target in zip(sources, targets, strict=True):
            os.link(ssd_path(ssd, source), target)
            installed.append(target)
        ctx.check_cancelled()
    except BaseException:
        for path in installed:
            with suppress(OSError):
                path.unlink()
        raise
    return targets
