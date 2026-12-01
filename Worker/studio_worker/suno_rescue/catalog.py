"""Resolve pinned checkpoints with the worker's verified SSD downloader."""

import json
from pathlib import Path
from urllib.parse import urlsplit

from ..models import Artifact, ModelCatalog, digest, fetch
from ..release3.contracts import V3Error


CATALOG_PATH = Path(__file__).resolve().parents[2] / "presets/models_suno_rescue.json"
VOCAL_REFERENCE = "viperx-1297"
KARAOKE = "mvsep_karaoke_bs_roformer"
DEREVERB = "mvsep_dereverb_bs_roformer"
DEEFFECT = "deeffect_vocals"
APOLLO = "apollo_vocal_lew"
APOLLO_ORIGINAL = "apollo_original"
UNIVERSR = "universr_48k"
MOSSFORMER = "mossformer2_se_48k_mlx"


class Catalog:
    def __init__(self, ssd):
        self.ssd = ssd
        self.models = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))["models"]
        self.models[VOCAL_REFERENCE] = {
            "name": "Viperx 1297", "backend": "mlx-roformer", "architecture": "bs_roformer",
            "native_stem": "vocals", "sample_rate": 44_100,
            "license": "LicenseRef-Unpublished", "license_tier": "personal_research_only",
        }

    def apollo_for_v3(self):
        directory = self.ssd.path(Path("models/suno-rescue") / APOLLO)
        entry = self.models[APOLLO]
        try:
            for name in ("weights", "config"):
                self._authorized_local(Artifact(**entry[name]), directory)
        except V3Error as exc:
            if exc.code != "unsupported_backend":
                raise
            return APOLLO_ORIGINAL
        return APOLLO

    def materialize(self, model_id, emit, *, local_only=False):
        entry = self.models[model_id]

        def download(completed, total, speed, eta):
            emit({
                "event": "download_progress", "model_id": model_id, "model_name": entry["name"],
                "downloaded_bytes": completed, "total_bytes": total, "speed_bps": speed, "eta_sec": eta,
            })

        if model_id == VOCAL_REFERENCE:
            shared = ModelCatalog(self.ssd)
            model = shared.resolve(model_id)
            if local_only:
                directory = self.ssd.path(Path("models/studiohub") / model.id)
                return tuple(self._authorized_local(artifact, directory) for artifact in (model.weights, model.config))
            local = shared.materialize(model, download)
            return local.weights, local.config

        directory = self.ssd.path(Path("models/suno-rescue") / model_id)
        directory.mkdir(parents=True, exist_ok=True)
        files = []
        for name in ("weights", "config"):
            artifact = Artifact(**entry[name])
            if local_only:
                path = self._authorized_local(artifact, directory)
            else:
                path = self.ssd.path(directory / Path(urlsplit(artifact.url).path).name)
                fetch(artifact, path, download if name == "weights" else None)
            files.append(path)
        return tuple(files)

    def _authorized_local(self, artifact, directory):
        path = self.ssd.path(directory / Path(urlsplit(artifact.url).path).name)
        if not path.is_file() or digest(path) != artifact.sha256:
            raise V3Error("unsupported_backend", f"Supply the rights-holder-authorized, pinned file on the SSD: {path}.")
        return path
