"""Discover local model profiles and run one isolated, SSD-backed model stage."""

import fcntl
import hashlib
import importlib.util
import json
import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path

from ..storage import SSD
from .runtime import check_memory, run_child
from .warp import AlignmentError


_COMMERCIAL = {"MIT", "Apache-2.0", "0BSD", "BSD-2-Clause", "BSD-3-Clause", "CC-BY-4.0"}
_MAX_MODEL_BYTES = {"mms-300m": 330_000_000, "hubertfa": 425_000_000,
                    "contentvec": 405_000_000, "wavlm": 405_000_000}
SINGING_LANGUAGES = {"en", "zh", "ja", "yue"}


@dataclass(frozen=True, slots=True)
class ModelProfile:
    model_id: str
    folder: Path
    manifest: dict

    @property
    def rate(self):
        return 44_100 if self.model_id == "hubertfa" else 16_000

    def file(self, name):
        if name not in self.manifest["files"]:
            raise AlignmentError("unsupported_backend", f"Unregistered model asset: {name}")
        return self.folder / name


def load_profile(ssd: SSD, model_id: str) -> ModelProfile | None:
    folder = ssd.path(f"models/vocal_align/{model_id}")
    path = ssd.path(folder / "manifest.json")
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        files = data["files"]
        if (data["id"] != model_id or not data["version"] or not data["license"] or not data["source"]
                or data["license_tier"] not in {"commercial_safe", "personal_research_only"}
                or "model.onnx" not in files or not isinstance(files, dict)
                or any(not re.fullmatch(r"[A-Za-z0-9_.-]+", name) or name in (".", "..")
                       or not re.fullmatch(r"[a-f0-9]{64}", digest) for name, digest in files.items())):
            raise ValueError("Missing or invalid model metadata.")
        for name in files:
            ssd.path(folder / name)
    except (KeyError, OSError, TypeError, ValueError) as exc:
        raise AlignmentError("unsupported_backend", f"Invalid {model_id} model manifest: {exc}") from exc
    return ModelProfile(model_id, folder, data)


def _licensed(profile, commercial_only):
    data = profile.manifest
    return not commercial_only or (profile.model_id != "mms-300m" and data["license"] in _COMMERCIAL
                                   and data["license_tier"] == "commercial_safe")


def _available(profile, language):
    if importlib.util.find_spec("onnxruntime") is None:
        return False
    if profile.model_id == "hubertfa":
        return language in profile.manifest.get("languages", ())
    if profile.model_id == "mms-300m":
        import importlib.metadata as metadata

        try:
            distribution = metadata.distribution("ctc-forced-aligner")
        except metadata.PackageNotFoundError:
            return False
        return (distribution.version == "0.3.0" and importlib.util.find_spec("uroman") is not None)
    return True


def profiles(ssd, settings, transcript, language, commercial_only):
    mode = settings.mode
    if mode in ("singing", "ctc") and not transcript:
        raise AlignmentError("invalid_request", f"{mode} mode requires a nonempty transcript.")
    textless = mode == "textless" or (mode == "auto" and not transcript)
    if textless:
        backend = settings.feature_backend
        candidates = {"auto": ("contentvec", "wavlm"), "mfcc": ()}.get(backend, (backend,))
        fallback = backend in ("auto", "mfcc")
    elif mode == "singing":
        if language not in SINGING_LANGUAGES:
            raise AlignmentError("unsupported_backend", f"HubertFA does not support {language}.")
        candidates, fallback = ("hubertfa",), False
    elif mode == "ctc" or language not in SINGING_LANGUAGES:
        candidates, fallback = ("mms-300m",), False
    else:
        candidates, fallback = ("hubertfa", "mms-300m"), False

    blocked = offered = False
    recoverable = fallback or (not textless and mode == "auto")
    for model_id in candidates:
        try:
            profile = load_profile(ssd, model_id)
        except AlignmentError:
            if not recoverable:
                raise
            continue
        if profile is None:
            continue
        if not _licensed(profile, commercial_only):
            blocked = True
            continue
        if _available(profile, language):
            offered = True
            yield profile
    if fallback:
        yield None
    elif not offered and blocked:
        raise AlignmentError("license_tier_blocked", "No requested alignment checkpoint passes the license filter.")
    elif not offered:
        raise AlignmentError("unsupported_backend", f"No local alignment profile is ready ({', '.join(candidates)}).")


def verify_profile(profile, check_cancelled):
    artifact = profile.file("model.onnx")
    if not artifact.is_file():
        raise AlignmentError("unsupported_backend", f"Missing local model: {artifact}")
    assets = {profile.file(name): digest for name, digest in profile.manifest["files"].items()}
    for path in assets:
        if not path.is_file():
            raise AlignmentError("unsupported_backend", f"Missing model asset: {path}")
    total = sum(path.stat().st_size for path in assets)
    if artifact.stat().st_size <= 0 or total > _MAX_MODEL_BYTES[profile.model_id]:
        raise AlignmentError("memory_budget_exceeded", f"{profile.model_id} needs a bounded-size ONNX export.")
    check_memory(2 * total + 90_000_000)
    for path, expected in assets.items():
        check_cancelled()
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                check_cancelled()
                digest.update(block)
        if digest.hexdigest() != expected:
            raise AlignmentError("unsupported_backend", f"SHA-256 mismatch for model asset: {path}")


def infer(profile, paths, results, transcript, language, work, ssd, ctx):
    stage = "auto_aligner.features" if profile.model_id in ("contentvec", "wavlm") else "auto_aligner.lyrics"
    request_path = work / "model-request.json"
    error_path = work / "model-error.json"
    error_path.unlink(missing_ok=True)
    request_path.write_text(json.dumps({"model_id": profile.model_id, "root": str(ssd.root), "language": language,
                                       "transcript": transcript, "audio": [str(p) for p in paths],
                                       "results": [str(p) for p in results]}, ensure_ascii=False), encoding="utf-8")
    worker_path = str(Path(__file__).resolve().parents[2])
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1",
               TMPDIR=str(work), PYTHONPATH=os.pathsep.join(filter(None, (worker_path, os.getenv("PYTHONPATH")))))
    command = [sys.executable, "-B", "-m", "studio_worker.vocal_align.model_stage", str(request_path), str(error_path)]

    def body(pass_fds=()):
        verify_profile(profile, ctx.check_cancelled)
        status = run_child(command, ctx.check_cancelled, env=env, pass_fds=pass_fds)
        if status:
            if error_path.is_file():
                error = json.loads(error_path.read_text(encoding="utf-8"))
                raise AlignmentError(error["code"], error["message"])
            raise AlignmentError("stage_failed", f"{profile.model_id} model process exited with status {status}.")

    if hasattr(ctx, "run_stage"):
        def gated_body():
            lock_fd = getattr(ctx, "model_lock_fd", None)
            body((lock_fd,) if lock_fd is not None else ())

        ctx.run_stage(stage, profile.model_id, "onnx-cpu-v1", gated_body)
    else:
        lock_path = ssd.path("tmp/studiohub-model.lock")
        with lock_path.open("ab") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise AlignmentError("stage_failed", "Another model stage is running on the StudioHub SSD.") from exc
            body((lock.fileno(),))
