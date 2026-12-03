"""SSD model stages and their subprocesses inside the Release 3 stage gate."""

import fcntl
import json
import os
import platform
import select
import signal
import subprocess
import sys
import time
from contextlib import contextmanager, nullcontext, suppress
from dataclasses import dataclass
from pathlib import Path
from tempfile import NamedTemporaryFile, TemporaryDirectory

import numpy as np
import soundfile as sf

from ..release3.audio_cpp_bridge import NATIVE_FALLBACK, audio_cpp_bridge
from ..release3.runtime import MODEL_MEMORY_CEILING, MPS_WATERMARKS, StageMemory
from ..storage import SSD
from ..suno_rescue.audio import NATIVE_UNIVERSR_FRAMES
from . import bootstrap
from .audio import ChunkPlan, SAMPLE_RATE, write_wav
from .models import RVC, VoiceLabError, check_license, read_json, verify_provenance, verify_sha256


BACKENDS = ("mlx", "audio_cpp", "coreml", "pytorch_mps", "pytorch_cpu", "onnx_cpu")
NATIVE_RETRY = {NATIVE_FALLBACK, "unsupported_backend", "license_tier_blocked", "memory_budget_exceeded"}
TARGET = {"device": "Apple M1 Pro", "unified_memory_bytes": 16 * 1024**3, "macos_version": "26.7.3"}


class Volume:
    def __init__(self, root):
        self.ssd = SSD(root)
        self.root = self.ssd.root

    def path(self, path):
        try:
            if self.root.stat().st_dev != self.ssd.device:
                raise VoiceLabError("ssd_unavailable", "The StudioHub SSD changed during the job.")
            return self.ssd.path((self.root / path).resolve())
        except OSError as error:
            raise VoiceLabError("ssd_unavailable", str(error)) from error


def check_positive_mps_limit():
    value = os.environ.get("PYTORCH_MPS_HIGH_WATERMARK_RATIO")
    if value is not None:
        try:
            ratio = float(value)
        except ValueError:
            ratio = 0
        if not 0 < ratio <= 2:
            raise VoiceLabError("invalid_request", "PYTORCH_MPS_HIGH_WATERMARK_RATIO must be positive and finite.")


@dataclass(frozen=True)
class Profile:
    id: str
    model_id: str
    stage: str
    backend: str
    driver: str
    files: dict[str, Path]
    builtin: bool = False


class Runtime:
    def __init__(self, ctx, commercial_safe_only):
        self.ctx = ctx
        self.volume = Volume(ctx.ssd_root)
        self.work_dir = self.volume.path(ctx.work_dir)
        if not self.work_dir.is_dir() or not self.work_dir.is_relative_to(self.volume.root / "tmp" / "v3"):
            raise VoiceLabError("invalid_request", "Voice Lab requires a job directory under SSD tmp/v3.")
        self.commercial_safe_only = commercial_safe_only
        self.checked_files = set()
        self.assets = bootstrap.Assets(self)
        self.native_unavailable = set()
        self.python_unavailable = set()
        self.memory = StageMemory(VoiceLabError)
        check_positive_mps_limit()

    def checkpoint(self):
        self.ctx.check_cancelled()
        self.volume.path(self.work_dir)
        self.memory.check()

    def warning(self, code, message):
        self.ctx.emit({"event": "warning", "code": code, "message": message})

    def optional_executable(self, path):
        executable = self.volume.root / path
        target = self.volume.path(executable)
        # The venv launcher must be invoked through its symlink for pyvenv.cfg discovery.
        return executable if target.is_file() and os.access(target, os.X_OK) else None

    def prepare_native(self, model):
        from ..creative_ai.runtime import read_catalog

        if model in self.native_unavailable:
            return False
        if self.optional_executable("bin/audio-cli") is None:
            self.native_unavailable.add(model)
            self.warning(NATIVE_FALLBACK, "audio.cpp is unavailable on the SSD. Using Python.")
            return False
        entry = read_catalog()["models"][model]
        (remote, _), = entry["weights"].items()
        if not any(self.volume.path(Path("models/gguf") / model / name).is_file()
                   for name in ("model.gguf", Path(remote).name)):
            self.ctx.run_stage("voice_lab.assets", model, entry["profile_id"], lambda: self.assets.native(model))
        return True

    def fallback_native(self, model, error):
        if getattr(error, "code", None) not in NATIVE_RETRY:
            raise error
        self.native_unavailable.add(model)
        if error.code != NATIVE_FALLBACK:
            self.warning(NATIVE_FALLBACK, str(error))

    def profiles(self, model_id, stage, *, seconds, sample_rate, variant="", backends=BACKENDS):
        rejected = None
        for backend in backends:
            identifier = ".".join(filter(None, (model_id, stage, variant, backend)))
            path = self.volume.path(f"models/voice_lab/profiles/{identifier}/manifest.json")
            if not path.is_file():
                continue
            try:
                yield self._profile(identifier, path, model_id, stage, backend, seconds, sample_rate)
            except VoiceLabError as error:
                if error.code not in {"license_tier_blocked", "unsupported_backend"}:
                    raise
                if rejected is None or error.code != "unsupported_backend":
                    rejected = error
            except (OSError, KeyError, ValueError, TypeError) as error:
                rejected = VoiceLabError("unsupported_backend", f"Invalid {identifier} profile: {error}")
        if rejected is not None:
            raise rejected

    def _profile(self, identifier, path, model_id, stage, backend, seconds, sample_rate):
        self.checkpoint()
        data = read_json(path)
        if not isinstance(data, dict):
            raise ValueError("Expected a profile object.")
        if (data.get("schema_version"), data.get("model_id"), data.get("stage"), data.get("backend")) != (1, model_id, stage, backend):
            raise ValueError("Profile identity does not match its registered stage.")
        shape = data["shape"]
        if shape != {"chunk_seconds": seconds, "sample_rate_hz": sample_rate, "batch_size": 1}:
            raise ValueError("No measured profile for this chunk length, rate and batch size.")
        if data.get("measured_on") != TARGET:
            raise ValueError("Profile has no measurement on the StudioHub M1 Pro target.")
        peak, gpu_peak = data.get("peak_footprint_bytes"), data.get("peak_gpu_bytes")
        if type(peak) is not int or peak <= 0 or type(gpu_peak) is not int or gpu_peak < 0:
            raise ValueError("Profile requires byte counts for measured footprint and GPU peak.")
        check_license(data, self.commercial_safe_only)
        verify_provenance(data)
        driver = data.get("driver", "upstream")
        if driver not in {"upstream", "adapter"}:
            raise ValueError("Unknown Voice Lab profile driver.")
        files = {}
        if not isinstance(data.get("files"), dict):
            raise ValueError("The profile must declare a manifest for each file.")
        for role, item in data["files"].items():
            if not isinstance(item, dict):
                raise ValueError(f"Invalid file manifest for {role}.")
            check_license(item, self.commercial_safe_only)
            verify_provenance(item)
            file = self.volume.path(item["path"])
            fingerprint = file, item["sha256"], file.stat().st_size, file.stat().st_mtime_ns
            if fingerprint not in self.checked_files:
                verify_sha256(file, item["sha256"])
                self.checked_files.add(fingerprint)
            files[role] = file
        if not files or (driver == "adapter" and "adapter" not in files):
            raise ValueError("Profile must pin all model files and any custom stage adapter.")
        if backend == "audio_cpp":
            executable = self.optional_executable("bin/audio-cli")
            if executable is None or executable.resolve() != files.get("executable"):
                raise ValueError("Profile requires its verified SSD bin/audio-cli.")
        return Profile(identifier, model_id, stage, backend, driver, files)

    def run(self, model_id, stage, tasks, params, directory, *, seconds, sample_rate, variant="", backends=BACKENDS):
        unavailable = None
        if model_id == "universr" and stage == "universr" and "audio_cpp" in backends and hasattr(self.ctx, "request"):
            try:
                if self.prepare_native(model_id):
                    def enhance(source, output, seed):
                        audio_cpp_bridge(self.ctx, operation="super_resolution", model_id=model_id,
                                         input_path=source, output_path=output,
                                         request_options={"input_sample_rate": 24_000, "seed": seed,
                                                          "audio_chunk_duration_sec": 0}, on_progress=lambda _: None)

                    for task in tasks:
                        self._native_universr(task, enhance)
                    return
            except Exception as error:
                self.fallback_native(model_id, error)
                unavailable = error
                for task in tasks:
                    self.volume.path(task["output"]).unlink(missing_ok=True)

        def execute(profile):
            def body():
                stats = self._run(profile, tasks, params, directory)
                if profile.builtin and stats is not None:
                    try:
                        self._measure(profile, stats, seconds, sample_rate, variant)
                    except OSError as error:
                        self.checkpoint()
                        self.warning("measurement_unavailable", f"Could not save {profile.id} memory measurements: {error}")

            self.ctx.run_stage(f"voice_lab.{stage}", model_id, profile.id, body)

        try:
            for profile in self.profiles(model_id, stage, seconds=seconds, sample_rate=sample_rate,
                                         variant=variant, backends=backends):
                if model_id == RVC and stage in ("acoustic", "vocoder") and (
                    profile.files.get("voice") != params["weights"] or (
                        stage == "acoustic" and params["index_rate"] and profile.files.get("index") != params["index"]
                    )
                ):
                    unavailable = VoiceLabError("unsupported_backend", "The RVC profile must pin this voice and enabled index.")
                    continue
                try:
                    execute(profile)
                    return
                except Exception as error:
                    if getattr(error, "code", None) not in NATIVE_RETRY:
                        raise
                    unavailable = error
                    for task in tasks:
                        self.volume.path(task["output"]).unlink(missing_ok=True)
        except VoiceLabError as error:
            if error.code not in {"unsupported_backend", "license_tier_blocked"}:
                raise
            unavailable = error

        candidates = bootstrap.RECIPES.get((model_id, stage), ())
        if model_id == RVC:
            if stage == "content" and variant != "contentvec":
                candidates = ()  # SPIN weights supplied with an existing compatible profile.
            if stage in ("acoustic", "vocoder") and not self.volume.path(params["weights"]).is_file():
                candidates = ()
        for backend in candidates:
            identifier = bootstrap.profile_id(model_id, stage, backend)
            if backend not in backends or identifier in self.python_unavailable:
                continue
            profile = Profile(identifier, model_id, stage, backend, "upstream", {}, builtin=True)
            try:
                execute(profile)
                return
            except Exception as error:
                if backend != "pytorch_mps" or getattr(error, "code", None) not in {"unsupported_backend", "memory_budget_exceeded"}:
                    raise
                unavailable = error
                self.python_unavailable.add(identifier)
                self.warning("python_fallback", f"{model_id}/{stage} is switching to CPU: {error}")
                for task in tasks:
                    self.volume.path(task["output"]).unlink(missing_ok=True)
        if unavailable:
            raise unavailable
        stage_name = "/".join(filter(None, (model_id, stage, variant)))
        raise VoiceLabError("unsupported_backend", f"No compatible Voice Lab backend for {stage_name}.")

    def _measure(self, profile, stats, seconds, sample_rate, variant):
        name = ".".join(filter(None, (profile.id, variant, str(sample_rate), f"{seconds}s")))
        path = self.volume.path(f"models/voice_lab/measurements/{name}.json")
        path.parent.mkdir(parents=True, exist_ok=True)
        record = {
            "schema_version": 1, "model_id": profile.model_id, "stage": profile.stage, "backend": profile.backend,
            "macos_version": platform.mac_ver()[0], "machine": platform.machine(),
            "unified_memory_bytes": os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE"),
            "shape": {"chunk_seconds": seconds, "sample_rate_hz": sample_rate, "batch_size": 1},
            "memory_budget_bytes": MODEL_MEMORY_CEILING, **stats,
        }
        with NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete_on_close=False) as pending:
            json.dump(record, pending, indent=2)
            pending.close()
            self.checkpoint()
            os.replace(pending.name, path)

    def _run(self, profile, tasks, params, directory):
        self.checkpoint()
        if profile.backend == "audio_cpp":
            return self._run_audio_cpp(profile, tasks)
        python = self.optional_executable(".venv/bin/python")
        if python is None:
            raise VoiceLabError("unsupported_backend", "Voice Lab needs the SSD Python environment.")
        job = directory / f"{profile.id}.json"
        error_file = job.with_suffix(".error.json")
        stats_file = job.with_suffix(".stats.json")
        files = self.assets.files(profile.model_id, profile.stage, params) if profile.builtin else profile.files
        payload = {
            "model_id": profile.model_id, "stage": profile.stage, "backend": profile.backend,
            "driver": profile.driver,
            "files": files, "tasks": tasks, "params": params, "error": error_file, "stats": stats_file,
        }
        job.write_text(json.dumps(payload, default=os.fspath, allow_nan=False), encoding="utf-8")
        env = self._environment(directory)
        status = self.command([python, "-m", "studio_worker.voice_lab._stage", job], directory,
                              env=env, model_stage=True)
        if status:
            if error_file.is_file():
                error = read_json(error_file)
                raise VoiceLabError(error["code"], error["message"])
            raise VoiceLabError("stage_failed", f"Voice Lab profile {profile.id} exited with code {status}.")
        if not stats_file.is_file():
            raise VoiceLabError("stage_failed", f"{profile.id} did not report its memory usage.")
        stats = read_json(stats_file)
        if stats["peak_footprint_bytes"] <= 0 or stats["peak_gpu_bytes"] < 0:
            raise VoiceLabError("stage_failed", f"{profile.id} reported invalid memory usage.")
        return stats

    def _run_audio_cpp(self, profile, tasks):
        if profile.model_id != "universr" or profile.stage != "universr" or not {"executable", "weights"} <= profile.files.keys():
            raise VoiceLabError("unsupported_backend", "The audio.cpp profile must provide the FP32 UniverSR GGUF.")

        def enhance(input_path, output_path, seed):
            command = [profile.files["executable"], "--task", "s2s", "--family", "universr",
                       "--model", profile.files["weights"], "--backend", "metal", "--audio", input_path,
                       "--out", output_path, "--out-format", "float32", "--session-option", "universr.weight_type=f32",
                       "--request-option", "input_sample_rate=24000", "--request-option", "audio_chunk_duration_sec=0",
                       "--request-option", f"seed={seed}"]
            status = self.command(command, output_path.parent, model_stage=True)
            if status:
                message = f"audio-cli UniverSR exited with status {status}. Using Python."
                self.warning(NATIVE_FALLBACK, message)
                raise VoiceLabError(NATIVE_FALLBACK, message)

        for task in tasks:
            self._native_universr(task, enhance)

    def _native_universr(self, task, enhance):
        """One inference per window. audio.cpp concatenates its internal segments without a crossfade."""
        audio, rate = sf.read(self.volume.path(task["input"]), dtype="float32")
        if rate != 24_000 or audio.ndim != 1 or task["output_rate"] != SAMPLE_RATE or task["frames"] != 2 * len(audio):
            raise VoiceLabError("stage_failed", "UniverSR requires a mono 24 kHz input and a matching 48 kHz timeline.")
        duration = NATIVE_UNIVERSR_FRAMES / SAMPLE_RATE
        plan = ChunkPlan(SAMPLE_RATE, task["frames"], duration)
        with TemporaryDirectory(prefix="universr-", dir=task["output"].parent) as scratch:
            source = Path(scratch) / "input.wav"
            output = Path(scratch) / "output.wav"

            def blocks():
                for index, chunk in enumerate(plan.chunks):
                    self.checkpoint()
                    start = chunk.start // 2
                    x = audio[start:start + chunk.valid // 2]
                    # The output iSTFT rounds down to a 512-frame hop. Pad only
                    # this model call, then discard the padding on the project grid.
                    x = np.pad(x, (0, (-len(x)) % 256))
                    write_wav(source, x, rate)
                    output.unlink(missing_ok=True)
                    enhance(source, output, (task["seed"] + index) % 2**32)
                    self.check_native_wav({"output": output, "output_rate": SAMPLE_RATE, "frames": len(x) * 2})
                    y, _ = sf.read(output, dtype="float32")
                    if not np.isfinite(y).all():
                        message = "UniverSR returned non-finite samples."
                        self.warning(NATIVE_FALLBACK, message)
                        raise VoiceLabError(NATIVE_FALLBACK, message)
                    yield np.pad(y[:chunk.valid], (0, plan.size - chunk.valid))

            write_wav(task["output"], plan.join(blocks()))

    def _environment(self, directory):
        env = os.environ.copy()
        paths = {
            "STUDIOHUB_SSD_ROOT": ".", "HF_HOME": ".cache/huggingface", "HF_HUB_CACHE": ".cache/huggingface/hub",
            "TORCH_HOME": ".cache/torch", "XDG_CACHE_HOME": ".cache", "XDG_CONFIG_HOME": ".config",
            "MPLCONFIGDIR": ".cache/matplotlib", "NUMBA_CACHE_DIR": ".cache/numba", "UV_CACHE_DIR": ".cache/uv",
            "UV_PYTHON_INSTALL_DIR": "python", "MLX_AUDIO_SEPARATOR_DEMUCS_CACHE_DIR": "models/mlx-demucs",
            "TMPDIR": directory, "TMP": directory, "TEMP": directory,
        }
        env.update({key: str(self.volume.path(path)) for key, path in paths.items()})
        env.update({"HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "PYTHONNOUSERSITE": "1",
                    "PYTHONDONTWRITEBYTECODE": "1", "PYTHONPATH": str(Path(__file__).resolve().parents[2]),
                    "OMP_NUM_THREADS": "1", "MKL_NUM_THREADS": "1", "OPENBLAS_NUM_THREADS": "1",
                    "MPLBACKEND": "Agg", "MPL_IGNORE_SYSTEM_FONTS": "1",
                    "PYTORCH_ENABLE_MPS_FALLBACK": "0", **MPS_WATERMARKS})
        return env

    @contextmanager
    def _legacy_slot(self):
        # Release 2 jobs use this lock. Keep it alive in the model process as well.
        lock_path = self.volume.path(".studiohub-inference.lock")
        with lock_path.open("ab") as lock:
            while True:
                self.checkpoint()
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    time.sleep(.1)
            yield lock.fileno()

    def _stage_lock_fd(self):
        registered = getattr(self.ctx, "stage_lock_fd", None)
        try:
            status = self.volume.path("tmp/studiohub-model.lock").stat()
            own_fds = (registered,) if type(registered) is int else (
                int(name) for name in os.listdir("/dev/fd") if name.isdecimal())
            for fd in own_fds:
                try:
                    descriptor = os.fstat(fd)
                    if (descriptor.st_dev, descriptor.st_ino) != (status.st_dev, status.st_ino):
                        continue
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return fd
                except OSError:
                    continue
        except OSError:
            pass
        raise VoiceLabError("stage_failed", "The V3 context did not make its active model lock available for inheritance.")

    def command(self, args, directory, *, env=None, model_stage=False, quiet_stdout=False):
        self.checkpoint()
        shared_fds = getattr(self.ctx, "stage_lock_fds", ())
        if model_stage and shared_fds:
            return self._command(args, directory, env, quiet_stdout, shared_fds)
        inherited_lock = self._stage_lock_fd() if model_stage else None
        slot = self._legacy_slot() if model_stage else nullcontext()
        with slot as legacy_lock:
            return self._command(args, directory, env, quiet_stdout,
                                 [fd for fd in (inherited_lock, legacy_lock) if fd is not None])

    def _command(self, args, directory, env, quiet_stdout, inherited_fds):
        # An inherited pipe signals exit and lets the watchdog poll while the child runs.
        reader, writer = os.pipe()
        try:
            with subprocess.Popen([os.fspath(arg) for arg in args], cwd=self.volume.path(directory),
                                  env=env if env is not None else self._environment(directory), stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL if quiet_stdout else 2, stderr=2,
                                  pass_fds=tuple(set([writer, *inherited_fds]))) as process:
                os.close(writer)
                writer = None
                return self._wait(process, reader)
        finally:
            if writer is not None:
                os.close(writer)
            os.close(reader)

    def _wait(self, process, reader):
        supervisor = getattr(self.ctx, "supervisor", None)
        paused = False
        next_audio_poll = 0.0
        memory = StageMemory(VoiceLabError)
        try:
            while True:
                exited = bool(select.select([reader], [], [], .1)[0])
                self.checkpoint()
                memory.check(force=True, peer_pid=None if exited else process.pid)
                now = time.monotonic()
                if exited:
                    return process.wait()
                if supervisor is not None and now >= next_audio_poll:
                    next_audio_poll = now + .2
                    recording = supervisor.input_active()
                    if recording != paused:
                        with suppress(ProcessLookupError):
                            process.send_signal(signal.SIGSTOP if recording else signal.SIGCONT)
                        paused = recording
        except BaseException:
            with suppress(ProcessLookupError):
                process.terminate()
                process.send_signal(signal.SIGCONT)
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            raise

    def check_wav(self, path, sample_rate, frames, *, channels):
        try:
            info = sf.info(self.volume.path(path))
        except (ValueError, sf.LibsndfileError) as error:
            raise VoiceLabError("stage_failed", f"Missing or invalid WAV output: {path.name}") from error
        if (info.samplerate, info.frames, info.channels, info.subtype) != (sample_rate, frames, channels, "FLOAT") or info.format not in {"WAV", "WAVEX", "RF64"}:
            raise VoiceLabError("stage_failed", f"Wrong float32 WAV grid for {path.name}.")

    def check_native_wav(self, task):
        try:
            self.check_wav(task["output"], task["output_rate"], task["frames"], channels=1)
        except VoiceLabError as error:
            if error.code != "stage_failed":
                raise
            self.warning(NATIVE_FALLBACK, str(error))
            raise VoiceLabError(NATIVE_FALLBACK, str(error)) from error
