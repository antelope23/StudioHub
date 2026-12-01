import fcntl
import os
import subprocess
from contextlib import contextmanager
from contextvars import ContextVar
from pathlib import Path
from time import sleep


SCRIPTS = Path(__file__).resolve().parents[2] / "Scripts"
_MODEL_LOCK = "tmp/studiohub-model.lock"
_LEGACY_LOCK = ".studiohub-inference.lock"
_TEMP_LOCK = ".studiohub-temp.lock"
_inherited_locks = ContextVar("studiohub_inference_locks", default=())


def inference_lock_fds():
    return _inherited_locks.get()


class SSD:
    def __init__(self, root):
        self.root = Path(root).resolve(strict=True)
        self.device = self.root.stat().st_dev

    @classmethod
    def configure(cls):
        result = subprocess.run(
            ["/bin/bash", str(SCRIPTS / "ssd_env.sh")], capture_output=True, check=False,
        )
        if result.returncode:
            raise ValueError(os.fsdecode(result.stderr).strip() or "Unable to prepare the external SSD.")
        settings = dict(
            pair.split("=", 1) for pair in os.fsdecode(result.stdout).split("\0") if pair
        )
        ssd = cls(settings["STUDIOHUB_SSD_ROOT"])
        # mlx-spectro ignores XDG_CACHE_HOME on macOS unless given an explicit path.
        settings["SPEC_MLX_AUTOTUNE_CACHE_PATH"] = str(ssd.path(".cache/mlx-spectro/spec_mlx_autotune.json"))
        os.environ.update(settings)
        return ssd

    def path(self, path):
        """Resolve a managed path without following links or crossing volumes."""
        path = Path(os.path.abspath(self.root / path))
        if not path.is_relative_to(self.root):
            raise ValueError(f"Path must be inside STUDIOHUB_SSD_ROOT: {path}")
        if self.root.stat().st_dev != self.device:
            raise ValueError("STUDIOHUB_SSD_ROOT changed volumes during the job.")
        candidate = self.root
        for part in path.relative_to(self.root).parts:
            candidate /= part
            if candidate.is_symlink():
                raise ValueError(f"Managed path cannot be a symlink: {candidate}")
            if candidate.exists() and candidate.stat().st_dev != self.device:
                raise ValueError(f"Managed path crosses to a different volume: {candidate}")
        return path

    @contextmanager
    def temporary_workspace(self):
        """Keep scratch files live across stages while Settings can clear idle caches."""
        with self.path(_TEMP_LOCK).open("ab") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("Wait for StudioHub SSD cache cleanup to finish.") from exc
            yield

    @contextmanager
    def inference_lock(self):
        with self.path(_LEGACY_LOCK).open("ab") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("An inference or conversion job is already running on this SSD.") from exc
            token = _inherited_locks.set((lock.fileno(),))
            try:
                yield
            finally:
                _inherited_locks.reset(token)

    @contextmanager
    def model_stage_lock(self, checkpoint):
        """Serialize V3 stages and interoperate with legacy Worker jobs."""
        canonical = self.path(_MODEL_LOCK)
        canonical.parent.mkdir(exist_ok=True)
        with canonical.open("ab") as model, self.path(_LEGACY_LOCK).open("ab") as legacy:
            for handle in (model, legacy):
                while True:
                    checkpoint()
                    try:
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        sleep(.10)
            fds = (model.fileno(), legacy.fileno())
            token = _inherited_locks.set(fds)
            try:
                yield fds
            finally:
                _inherited_locks.reset(token)
