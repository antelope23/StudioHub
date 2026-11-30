import argparse
import gc
import hashlib
import json
import os
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import urlopen

import yaml

from .storage import SSD


CATALOG_PATH = Path(__file__).resolve().parents[1] / "presets/models.json"
MLX_ARCHITECTURES = {"bs_roformer", "mel_band_roformer", "mdx23c"}
PYMSS_ARCHITECTURES = MLX_ARCHITECTURES | {"scnet", "apollo"}
CHECKPOINT_SUFFIXES = (".safetensors", ".ckpt", ".pth", ".pt")


class ModelConfigLoader(yaml.SafeLoader):
    pass


ModelConfigLoader.add_constructor(
    "tag:yaml.org,2002:python/tuple", lambda loader, node: loader.construct_sequence(node),
)


def read_config(path):
    with path.open(encoding="utf-8") as file:
        data = yaml.load(file, Loader=ModelConfigLoader)
    if not isinstance(data, dict):
        raise ValueError(f"Expected a YAML model configuration: {path}")
    return data


@dataclass(frozen=True)
class Artifact:
    url: str
    sha256: str


@dataclass(frozen=True)
class Model:
    id: str
    name: str
    backend: str
    architecture: str
    weights: Artifact | Path
    config: Artifact | Path


@dataclass(frozen=True)
class LocalModel:
    model: Model
    weights: Path
    config: Path
    converted: Path | None

    @property
    def inference_weights(self):
        if self.converted is not None and self.converted.is_file():
            return self.converted
        return self.weights


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def fetch(artifact, path, on_progress=None):
    if path.is_file() and digest(path) == artifact.sha256:
        return
    with tempfile.TemporaryDirectory(prefix=".download-", dir=path.parent) as scratch:
        pending = Path(scratch) / path.name
        checksum = hashlib.sha256()
        with urlopen(artifact.url, timeout=60) as response, pending.open("wb") as file:
            headers = getattr(response, "headers", {})
            length = headers.get("Content-Length", "")
            total = int(length) if length.isdecimal() and int(length) > 0 else None
            started = last_report = time.monotonic()
            downloaded = 0
            if on_progress is not None:
                on_progress(0, total, 0, None)
            while block := response.read(1024 * 1024):
                file.write(block)
                checksum.update(block)
                downloaded += len(block)
                now = time.monotonic()
                if on_progress is not None and now - last_report >= 0.5:
                    speed = downloaded / (now - started)
                    eta = max(0, total - downloaded) / speed if total is not None else None
                    on_progress(downloaded, total, speed, eta)
                    last_report = now
        if checksum.hexdigest() != artifact.sha256:
            raise ValueError(f"SHA-256 mismatch for {artifact.url}")
        pending.replace(path)
        if on_progress is not None:
            on_progress(downloaded, downloaded, downloaded / max(0.001, time.monotonic() - started), 0)


class ModelCatalog:
    def __init__(self, ssd):
        self.ssd = ssd
        document = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        self.drumsep = document["drumsep"]
        self.tempo_weights = Artifact(**document["tempo"]["weights"])
        self.tempo_config = Artifact(**document["tempo"]["config"])
        self.builtins = {
            name: Model(
                name, entry["name"], entry["backend"], entry["architecture"],
                Artifact(**entry["weights"]), Artifact(**entry["config"]),
            )
            for name, entry in document["models"].items()
        }

    def resolve(self, model_id):
        if model_id == "drumsep":
            custom = self._find_custom(self.drumsep["custom_stem"])
            return custom if custom is not None else self.builtins[self.drumsep["fallback"]]
        if model_id.startswith("custom:"):
            custom = self._find_custom(model_id.removeprefix("custom:"))
            if custom is not None:
                return custom
        if model_id not in self.builtins:
            raise ValueError(f"Unknown StudioHub model: {model_id}")
        return self.builtins[model_id]

    def _find_custom(self, stem):
        custom_dir = self.ssd.path("models/custom")
        if not custom_dir.is_dir():
            return None
        candidates = [
            path for path in sorted(custom_dir.iterdir())
            if path.stem.casefold() == stem.casefold() and path.suffix.lower() in CHECKPOINT_SUFFIXES
            and (path.is_file() or path.is_symlink())
        ]
        if not candidates:
            return None
        weights = self.ssd.path(min(candidates, key=lambda p: CHECKPOINT_SUFFIXES.index(p.suffix.lower())))
        configs = [self.ssd.path(weights.with_suffix(suffix)) for suffix in (".yaml", ".yml")]
        config = next((path for path in configs if path.is_file()), None)
        if config is None:
            raise ValueError(f"Add the matching model configuration at {configs[0]} or {configs[1]}.")
        data = read_config(config)
        parameters = data.get("model", {})
        architecture = data.get("model_type")
        if architecture is None:
            for key, inferred in (
                ("freqs_per_bands", "bs_roformer"), ("num_bands", "mel_band_roformer"),
                ("num_subbands", "mdx23c"), ("feature_dim", "apollo"),
            ):
                if key in parameters:
                    architecture = inferred
                    break
        if architecture not in PYMSS_ARCHITECTURES:
            raise ValueError(f"Unsupported model_type in {config}: {architecture!r}")
        backend = "mlx" if architecture in MLX_ARCHITECTURES else "pymss"
        if backend == "pymss" and weights.suffix.lower() == ".safetensors":
            raise ValueError(f"{architecture} needs a PyTorch checkpoint: {weights}")
        return Model(f"custom:{weights.stem}", weights.stem, backend, architecture, weights, config)

    def materialize(self, model, on_download=None):
        model_dir = self.ssd.path(Path("models/studiohub") / model.id.removeprefix("custom:"))
        model_dir.mkdir(parents=True, exist_ok=True)
        weights = self._materialize_file(model.weights, model_dir, on_download)
        config = self._materialize_file(model.config, model_dir)
        converted = None
        if model.backend == "mlx" and weights.suffix.lower() != ".safetensors":
            source = model.weights.sha256 if isinstance(model.weights, Artifact) else digest(weights)
            parameters = model.config.sha256 if isinstance(model.config, Artifact) else digest(config)
            # Include the converter's version so upgrades cannot reuse an incompatible layout.
            revision = hashlib.sha256(f"0.1.20:{source}:{parameters}".encode()).hexdigest()
            converted = self.ssd.path(model_dir / f"{revision}.safetensors")
            self.ssd.path(weights.with_suffix(".safetensors"))
        return LocalModel(model, weights, config, converted)

    def _materialize_file(self, artifact, directory, on_progress=None):
        if isinstance(artifact, Path):
            return self.ssd.path(artifact)
        destination = self.ssd.path(directory / Path(urlsplit(artifact.url).path).name)
        fetch(artifact, destination, on_progress)
        return destination

    def prepare_tempo(self, on_download):
        directory = self.ssd.path("models/all-in-one-mlx")
        directory.mkdir(parents=True, exist_ok=True)
        self._materialize_file(self.tempo_weights, directory, on_download)
        self._materialize_file(self.tempo_config, directory)


def convert_checkpoint(checkpoint, config, architecture, output):
    import mlx.core as mx
    from mlx_audio_separator.separator.models.mdxc.loader import load_mdxc_model

    # The pinned loader saves a sibling file. Give it a private path so a
    # cancelled or failed conversion cannot publish a partial cache.
    previous = os.environ.get("MLX_SAVE_SAFETENSORS")
    os.environ["MLX_SAVE_SAFETENSORS"] = "1"
    try:
        with tempfile.TemporaryDirectory(prefix=".convert-", dir=output.parent) as scratch:
            staged = Path(scratch) / checkpoint.name
            os.link(checkpoint, staged)
            config["is_roformer"] = architecture.endswith("roformer")
            model, _ = load_mdxc_model(str(staged), config)
            del model
            result = staged.with_suffix(".safetensors")
            if not result.is_file():
                raise RuntimeError(f"MLX did not produce safetensors for {checkpoint.name}.")
            result.replace(output)
    finally:
        if previous is None:
            os.environ.pop("MLX_SAVE_SAFETENSORS", None)
        else:
            os.environ["MLX_SAVE_SAFETENSORS"] = previous
        gc.collect()
        mx.clear_cache()


def preconvert(local):
    if local.converted is not None and not local.converted.is_file():
        convert_checkpoint(
            local.weights, read_config(local.config), local.model.architecture, local.converted,
        )
    return local.inference_weights


def main():
    parser = argparse.ArgumentParser(description="Verify StudioHub models and preconvert MLX checkpoints.")
    parser.add_argument("models", nargs="*", help="Model IDs. Defaults to the complete catalog.")
    options = parser.parse_args()
    try:
        ssd = SSD.configure()
        catalog = ModelCatalog(ssd)
        model_ids = options.models or [
            "drumsep" if model_id == catalog.drumsep["fallback"] else model_id
            for model_id in catalog.builtins
        ]
        with ssd.inference_lock():
            for model_id in model_ids:
                model = catalog.materialize(catalog.resolve(model_id))
                print(f"{model.model.name}: {preconvert(model)}", flush=True)
    except (OSError, RuntimeError, ValueError) as exc:
        parser.exit(1, f"StudioHub: {exc}\n")


if __name__ == "__main__":
    main()
