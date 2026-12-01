"""Materialize revision-pinned weights in the external SSD model catalog."""

import argparse
import hashlib
import os
import sys
import tempfile
from pathlib import Path

from ..storage import SSD
from .runtime import CreativeError, read_catalog, ssd_path


def _verify(path, expected):
    with path.open("rb") as file:
        actual = hashlib.file_digest(file, "sha256").hexdigest()
    if actual != expected:
        raise CreativeError("stage_failed", f"SHA-256 mismatch for {path}.")


def model_assets(ssd, model_id):
    from huggingface_hub import snapshot_download
    from huggingface_hub.errors import HfHubHTTPError, LocalEntryNotFoundError

    model = read_catalog()["models"][model_id]
    directory = ssd_path(ssd, f"models/creative/{model_id}/{model['revision']}")
    directory.mkdir(parents=True, exist_ok=True)
    weights = {ssd_path(ssd, directory / file): digest for file, digest in model["weights"].items()}
    files = [ssd_path(ssd, directory / file) for file in model.get("files", ())]
    marker = ssd_path(ssd, directory / ".studiohub-ready")
    if not marker.is_file() or not all(path.is_file() for path in weights):
        ssd_path(ssd, directory / ".cache/huggingface")
        try:
            snapshot_download(
                repo_id=model["repo_id"], revision=model["revision"], local_dir=directory,
                allow_patterns=[str(path.relative_to(directory)) for path in [*weights, *files]], max_workers=1,
            )
        except (HfHubHTTPError, LocalEntryNotFoundError) as exc:
            raise CreativeError("unsupported_backend", f"Weights for {model_id} are unavailable on the SSD.") from exc
        for path, digest in weights.items():
            _verify(ssd_path(ssd, path), digest)
        marker.touch()
    else:
        for path, digest in weights.items():
            _verify(path, digest)
    return directory


def download_gguf(ssd, model_id):
    from huggingface_hub import hf_hub_download

    model = read_catalog()["models"][model_id]
    if model["backend"] != "metal":
        raise ValueError(f"Expected an audio.cpp model ID, got {model_id}.")
    directory = ssd_path(ssd, f"models/gguf/{model_id}")
    directory.mkdir(parents=True, exist_ok=True)
    (file, digest), = model["weights"].items()
    output = ssd_path(ssd, directory / "model.gguf")
    if output.exists():
        _verify(output, digest)
        return output
    with ssd.temporary_workspace(), tempfile.TemporaryDirectory(dir=ssd_path(ssd, "tmp"), prefix="gguf-") as scratch:
        downloaded = hf_hub_download(model["repo_id"], file, revision=model["revision"], local_dir=scratch)
        source = ssd_path(ssd, downloaded)
        _verify(source, digest)
        try:
            os.link(source, output)
        except FileExistsError:
            _verify(output, digest)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("backend", choices=("mlx", "metal"))
    parser.add_argument("models", nargs="*")
    args = parser.parse_args()
    ssd = SSD.configure()
    os.environ.setdefault("HF_HUB_DISABLE_XET", "1")
    models = {key for key, value in read_catalog()["models"].items() if value["backend"] == args.backend}
    for model_id in args.models or sorted(models):
        if model_id not in models:
            parser.error(f"Unknown {args.backend} model: {model_id}")
        location = (download_gguf if args.backend == "metal" else model_assets)(ssd, model_id)
        print(f"{model_id}: {location}", file=sys.stderr)


if __name__ == "__main__":
    main()
