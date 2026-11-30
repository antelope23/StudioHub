import fcntl
import os
import subprocess
from contextlib import contextmanager
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parents[2] / "Scripts"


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
    def inference_lock(self):
        with self.path(".studiohub-inference.lock").open("ab") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("An inference or conversion job is already running on this SSD.") from exc
            yield
