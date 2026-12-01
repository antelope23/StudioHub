"""Resolve the shipped Voice Lab stages and materialize their pinned SSD assets."""

import json
import shutil
from functools import cache
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.error import URLError
from urllib.parse import urlsplit
from zipfile import ZipFile

from ..models import Artifact, fetch
from .models import RVC, SEED, Registry, VoiceLabError, check_license


SOULX = "soulx-singer-svc"
YING = "yingmusic-svc"
TORCH = ("pytorch_mps", "pytorch_cpu")
RECIPES = {
    ("swiftf0", "pitch"): ("onnx_cpu",),
    ("rmvpe", "pitch"): ("pytorch_cpu",),
    ("universr", "universr"): ("pytorch_cpu",),
    (SOULX, "content"): TORCH,
    (SOULX, "acoustic"): TORCH,
    (SOULX, "vocoder"): ("pytorch_cpu",),
    (RVC, "inspect"): ("pytorch_cpu",),
    (RVC, "content"): ("mlx",),
    (RVC, "acoustic"): ("mlx",),
    (RVC, "vocoder"): ("mlx",),
    (SEED, "train"): TORCH,
    **{(model, stage): TORCH for model in (YING, SEED) for stage in ("content", "speaker", "acoustic", "vocoder")},
}
CATALOG = Path(__file__).resolve().parents[2] / "presets/voice_lab_assets.json"


def profile_id(model, stage, backend):
    return f"voice-lab-{model}-{stage}-{backend}-v1"


def registered(model, stage, identifier):
    if identifier not in {profile_id(model, stage, backend) for backend in RECIPES.get((model, stage), ())}:
        return None
    registry = Registry()
    return registry.models[model].data if model in registry.models else registry.components[model]


@cache
def _catalog():
    return json.loads(CATALOG.read_text(encoding="utf-8"))


class Assets:
    def __init__(self, runtime):
        self.runtime = runtime
        self.volume = runtime.volume
        self.checkpoint = runtime.checkpoint
        self.resolved = {}

    def _fetch(self, model, name, url, sha256, *, filename=None, directory):
        key = directory, name
        if key in self.resolved:
            return self.resolved[key]
        path = self.volume.path(directory / (filename or Path(urlsplit(url).path).name))
        path.parent.mkdir(parents=True, exist_ok=True)

        def progress(completed, total, speed, eta):
            self.checkpoint()
            self.runtime.ctx.emit({"event": "download_progress", "model_id": model, "model_name": f"{model} · {name}",
                                   "downloaded_bytes": completed, "total_bytes": total,
                                   "speed_bps": speed, "eta_sec": eta})

        try:
            fetch(Artifact(url=url, sha256=sha256), path, progress)
        except (URLError, TimeoutError) as error:
            raise VoiceLabError("unsupported_backend", f"Unable to download {name} to the StudioHub SSD: {error}") from error
        self.resolved[key] = path
        return path

    def bundle(self, name, *roles):
        bundle = _catalog()[name]
        check_license(bundle, self.runtime.commercial_safe_only)
        directory = Path("models/voice_lab/assets") / name
        return {role: self._fetch(name, role, **bundle["files"][role], directory=directory) for role in roles}

    def unpack(self, archive, *, source=False, members=None):
        suffix = ".inference.d" if members else ".d"
        directory = self.volume.path(archive.with_suffix(archive.suffix + suffix))
        if directory.is_dir():
            return directory
        # Both wheels and upstream source archives are checksum-pinned. Extract into
        # a private directory so the next run sees either the whole bundle or none of it.
        with TemporaryDirectory(dir=directory.parent, prefix=".unpack-") as temporary:
            root = Path(temporary) / "files"
            root.mkdir()
            with ZipFile(archive) as zip_file:
                for member in zip_file.infolist():
                    if member.is_dir():
                        continue
                    path = Path(member.filename)
                    if path.is_absolute() or ".." in path.parts:
                        raise VoiceLabError("stage_failed", f"Invalid archive path in {archive.name}.")
                    if members and member.filename not in members and not member.filename.endswith("/LICENSE"):
                        continue
                    if source:
                        path = Path(*path.parts[1:])
                        if path.suffix not in {".py", ".yaml", ".yml", ".json", ".txt"} and path.name != "LICENSE":
                            continue
                    self.checkpoint()
                    target = root / path
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with zip_file.open(member) as original, target.open("wb") as destination:
                        shutil.copyfileobj(original, destination)
            root.rename(directory)
        return directory

    def libraries(self, name, *roles):
        return [self.unpack(path) for path in self.bundle(name, *roles).values()]

    def native(self, model):
        from ..creative_ai.runtime import read_catalog

        entry = read_catalog()["models"][model]
        check_license(entry, self.runtime.commercial_safe_only)
        directory = Path("models/gguf") / model
        (remote, digest), = entry["weights"].items()
        if any(self.volume.path(directory / name).is_file() for name in ("model.gguf", Path(remote).name)):
            return
        url = f"https://huggingface.co/{entry['repo_id']}/resolve/{entry['revision']}/{remote}"
        self._fetch(model, "GGUF weights", url, digest, filename="model.gguf", directory=directory)

    def files(self, model, stage, params):
        if model == "swiftf0":
            path = self.volume.path(".venv/lib/python3.12/site-packages/swift_f0/model.onnx")
            if not path.is_file():
                raise VoiceLabError("unsupported_backend", "SwiftF0 0.3.0 is required in the SSD .venv.")
            return {"weights": path}
        if model == "rmvpe":
            return self.bundle(model, "weights")
        if model == "universr":
            from ..suno_rescue.catalog import UNIVERSR, Catalog

            def universal():
                weights, config = Catalog(self.volume.ssd).materialize(UNIVERSR, self.runtime.ctx.emit)
                return {"weights": weights, "config": config}

            if model not in self.resolved:
                self.resolved[model] = universal()
            return self.resolved[model]
        if stage == "content" and model != RVC:
            bundle = "whisper-base" if model == SOULX else "whisper-small"
            return self.bundle(bundle, "weights", "config", "features")
        if model == RVC:
            if stage == "inspect":
                return {"voice": params["weights"]}
            source = self.unpack(self.bundle("rvc", "source")["source"], source=True)
            if stage == "content":
                return {"source": source, **self.bundle("contentvec", "weights")}
            return {"source": source, "voice": params["weights"], **({"index": params["index"]} if params.get("index") else {})}

        bundle = {SOULX: "soulx", YING: "yingmusic", SEED: "seed"}[model]
        source = self.unpack(self.bundle(bundle, "source")["source"], source=True)
        if model == SOULX:
            libraries = self.libraries("soulx-libraries", "transformers", "huggingface_hub", "tokenizers", "accelerate")
            return {"source": source, "libraries": libraries, **self.bundle(bundle, "weights", "config")}
        if stage == "speaker":
            return {"source": source, **self.bundle("campplus", "weights")}
        if stage == "vocoder":
            return {"source": source, **self.bundle("bigvgan", "weights", "config")}
        config = {YING: "configs/YingMusic-SVC.yml",
                  SEED: "configs/presets/config_dit_mel_seed_uvit_whisper_base_f0_44k.yml"}[model]
        libraries = self.libraries("dit-libraries", "munch", "loralib", "beartype", "rotary")
        # These upstream inference modules use the DAC vector quantizer, without
        # the DAC training and audio-I/O packages (including its legacy protobuf).
        libraries.append(self.unpack(self.bundle("dit-libraries", "dac")["dac"],
                                     members={"dac/nn/quantize.py", "dac/nn/layers.py"}))
        return {"source": source, "config": source / config, "libraries": libraries,
                **self.bundle(bundle, "weights")}
