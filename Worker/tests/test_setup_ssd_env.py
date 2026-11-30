import json
import os
import plistlib
import subprocess
import sys
from pathlib import Path

import pytest


SETUP = Path(__file__).resolve().parents[2] / "Scripts/setup_ssd_env.sh"


@pytest.fixture
def provisioning(tmp_path):
    root = tmp_path / "External Studio SSD"
    root.mkdir()
    commands = tmp_path / "commands"
    commands.mkdir()
    disk_info = tmp_path / "disk.plist"
    disk_info.write_bytes(plistlib.dumps({"Internal": False, "MountPoint": str(root)}))
    diskutil = commands / "diskutil"
    diskutil.write_text('#!/bin/bash\ncat "$DISK_INFO"\n')
    diskutil.chmod(0o755)
    python_launcher = commands / "Python with spaces"
    python_launcher.symlink_to(sys.executable)
    uv = commands / "uv"
    # A kernel shebang cannot quote an interpreter path containing spaces.
    uv.write_text(
        """#!/bin/sh
exec "$PYTHON" - "$@" <<'PYTHON_SCRIPT'
import json, os, sys
from pathlib import Path

with open(os.environ["UV_COMMANDS"], "a") as log:
    log.write(json.dumps([sys.argv[1:], dict(os.environ)]) + "\\n")

if sys.argv[2] == "venv":
    venv = Path(sys.argv[-1])
    (venv / "bin").mkdir(exist_ok=True)
    python = Path(os.environ["UV_PYTHON_INSTALL_DIR"]) / "cpython-3.12/bin/python3.12"
    python.parent.mkdir(parents=True, exist_ok=True)
    python.write_text("#!/bin/bash\\nexit 0\\n")
    python.chmod(0o755)
    (venv / "bin/python").symlink_to(python)
    (venv / "pyvenv.cfg").write_text(f"home = {python.parent}\\nrelocatable = true\\n")
PYTHON_SCRIPT
"""
    )
    uv.chmod(0o755)
    log = tmp_path / "uv.jsonl"
    env = {
        "STUDIOHUB_SSD_ROOT": str(root),
        "PATH": f"{commands}{os.pathsep}{os.environ['PATH']}",
        "PYTHON": str(python_launcher),
        "UV_COMMANDS": str(log),
        "DISK_INFO": str(disk_info),
        "UV_CACHE_DIR": str(tmp_path / "outside-cache"),
        "HF_HOME": str(tmp_path / "outside-hf"),
    }
    return root, env, disk_info, log


def run_setup(env):
    return subprocess.run(["/bin/bash", str(SETUP)], env=env, capture_output=True, text=True)


def test_provisions_managed_python_and_keeps_tools_and_caches_on_ssd(provisioning):
    root, env, _, log = provisioning
    result = run_setup(env)
    assert result.returncode == 0, result.stderr
    calls = [json.loads(line) for line in log.read_text().splitlines()]
    assert [args[1:3] for args, _ in calls] == [
        ["python", "install"], ["venv", "--relocatable"], ["pip", "install"],
    ]
    assert "3.12" in calls[0][0]
    assert "--managed-python" in calls[1][0]
    requirements = Path(calls[2][0][-1]).read_text()
    for dependency in ("mlx-audio-separator[convert]", "mlx-audio-io>=1.3.23", "pymss",
                       "all-in-one-mlx", "essentia", "librosa", "scipy", "mido"):
        assert dependency in requirements
    for _, run_env in calls:
        for key in ("UV_CACHE_DIR", "UV_PYTHON_INSTALL_DIR", "HF_HOME", "HF_HUB_CACHE",
                    "TORCH_HOME", "TMPDIR", "AUDIO_SEPARATOR_MODEL_DIR", "PYMSS_MODEL_DIR",
                    "MLX_AUDIO_SEPARATOR_DEMUCS_CACHE_DIR", "DEMUCS_MLX_CACHE_DIR"):
            assert Path(run_env[key]).is_relative_to(root)
            assert Path(run_env[key]).is_dir()


def test_venv_python_link_survives_a_mount_path_change(provisioning):
    root, env, _, _ = provisioning
    result = run_setup(env)
    assert result.returncode == 0, result.stderr
    relocated = root.rename(root.with_name("Remounted SSD"))
    python = relocated / ".venv/bin/python"
    assert not os.readlink(python).startswith("/")
    assert python.resolve(strict=True).is_relative_to(relocated / "python")
    assert str(root) not in (relocated / ".venv/pyvenv.cfg").read_text()
    assert subprocess.run([str(python)], check=False).returncode == 0


def test_v3_python_setup_uses_the_same_external_environment(provisioning):
    root, env, _, log = provisioning
    script = SETUP.with_name("setup_v3_deps.sh")
    result = subprocess.run(["/bin/bash", str(script), "--python-only"], env=env, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    calls = [json.loads(line) for line in log.read_text().splitlines()]
    install, install_env = calls[-1]
    assert Path(install[install.index("--python") + 1]) == root / ".venv/bin/python"
    assert Path(install_env["UV_CACHE_DIR"]).is_relative_to(root)
    requirements = Path(install[install.index("--requirement") + 1]).read_text()
    for dependency in ("requirements.txt", "torch==2.15.0", "onnxruntime==1.27.0", "ctc-forced-aligner", "mlx-audio"):
        assert dependency in requirements


def test_rejects_internal_volume_before_creating_directories(provisioning):
    root, env, disk_info, log = provisioning
    disk_info.write_bytes(plistlib.dumps({"Internal": True, "MountPoint": str(root)}))
    result = run_setup(env)
    assert result.returncode != 0
    assert "external" in result.stderr.lower()
    assert not list(root.iterdir())
    assert not log.exists()


def test_rejects_unmounted_ssd_and_missing_setting(provisioning):
    root, env, _, log = provisioning
    root.rmdir()
    assert "mounted" in run_setup(env).stderr
    del env["STUDIOHUB_SSD_ROOT"]
    assert "STUDIOHUB_SSD_ROOT" in run_setup(env).stderr
    assert not root.exists()
    assert not log.exists()


def test_rejects_cache_directory_redirected_off_ssd(provisioning, tmp_path):
    root, env, _, log = provisioning
    escaped = tmp_path / "wrong-disk"
    escaped.mkdir()
    (root / ".cache").symlink_to(escaped, target_is_directory=True)
    result = run_setup(env)
    assert result.returncode != 0
    assert "symlink" in result.stderr.lower()
    assert not list(escaped.iterdir())
    assert not log.exists()


def test_worker_routes_mlx_spectro_autotune_cache_to_external_ssd(provisioning):
    root, env, _, _ = provisioning
    result = subprocess.run([sys.executable, "-B", "-c", """
import os
from studio_worker.storage import SSD

SSD.configure()
print(os.environ['SPEC_MLX_AUTOTUNE_CACHE_PATH'])
"""], capture_output=True, text=True, env={
        **env, "PYTHONPATH": str(SETUP.parents[1] / "Worker"),
        "SPEC_MLX_AUTOTUNE_CACHE_PATH": str(root.parent / "outside-autotune.json"),
    })
    assert result.returncode == 0, result.stderr
    assert Path(result.stdout.strip()) == root / ".cache/mlx-spectro/spec_mlx_autotune.json"
