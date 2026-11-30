import hashlib
import io
import json
import re

import pytest


def test_builtin_catalog_pins_every_checkpoint_and_config():
    from studio_worker.models import CATALOG_PATH

    document = json.loads(CATALOG_PATH.read_text())
    assert set(document["models"]) == {
        "bs-roformer-sw-fp16", "bs-roformer-sw-fp32", "becruily-deux", "instv7n",
        "hyperace-v2-voc", "hyperace-v2-inst", "viperx-1297", "scnet-xl-ihf",
        "mdx23c-drumsep", "apollo-lew-universal", "delimit-becruily", "invert-clean",
        "dereverb-anvuew", "denoise-gabox", "karaoke-anvuew",
    }
    for model in document["models"].values():
        for kind in ("weights", "config"):
            artifact = model[kind]
            assert re.match(r"https://huggingface\.co/[^/]+/[^/]+/resolve/[0-9a-f]{40}/", artifact["url"])
            assert re.fullmatch(r"[0-9a-f]{64}", artifact["sha256"])
    assert document["models"]["bs-roformer-sw-fp16"]["weights"]["url"].endswith(".safetensors")


def new_catalog(root):
    from studio_worker.models import ModelCatalog
    from studio_worker.storage import SSD

    return ModelCatalog(SSD(root))


def test_new_drop_in_takes_priority_at_the_next_resolution(tmp_path):
    catalog = new_catalog(tmp_path)
    assert catalog.resolve("drumsep").id == "mdx23c-drumsep"

    custom = tmp_path / "models/custom"
    custom.mkdir(parents=True)
    checkpoint = custom / "BS-RoFormer-DrumSep-5stem.ckpt"
    checkpoint.write_bytes(b"my checkpoint")
    config = checkpoint.with_suffix(".yaml")
    config.write_text("model:\n  freqs_per_bands: !!python/tuple [2, 4]\n")

    selected = catalog.resolve("drumsep")
    assert selected.architecture == "bs_roformer"
    assert selected.weights == checkpoint
    assert selected.config == config
    assert catalog.resolve(f"custom:{checkpoint.stem}").weights == checkpoint
    assert catalog.resolve("mdx23c-drumsep").id == "mdx23c-drumsep"


def test_drop_in_with_missing_config_reports_the_expected_path(tmp_path):
    checkpoint = tmp_path / "models/custom/BS-RoFormer-DrumSep-5stem.ckpt"
    checkpoint.parent.mkdir(parents=True)
    checkpoint.touch()
    with pytest.raises(ValueError, match=r"BS-RoFormer-DrumSep-5stem\.yaml"):
        new_catalog(tmp_path).resolve("drumsep")


def test_rejects_custom_checkpoint_stored_outside_the_ssd(tmp_path):
    root = tmp_path / "ssd"
    checkpoint = root / "models/custom/other.ckpt"
    checkpoint.parent.mkdir(parents=True)
    outside = tmp_path / "other.ckpt"
    outside.touch()
    checkpoint.symlink_to(outside)
    with pytest.raises(ValueError, match="symlink"):
        new_catalog(root).resolve("custom:other")


def test_download_is_reused_only_after_a_matching_hash(tmp_path, monkeypatch):
    from studio_worker import models

    payload = b"verified checkpoint"
    artifact = models.Artifact("https://example.test/weights.ckpt", hashlib.sha256(payload).hexdigest())
    path = tmp_path / "weights.ckpt"
    path.write_bytes(b"truncated previous download")
    calls = []

    def download(url, *, timeout):
        calls.append(url)
        response = io.BytesIO(payload)
        response.headers = {"Content-Length": str(len(payload))}
        return response

    monkeypatch.setattr(models, "urlopen", download)
    progress = []
    models.fetch(artifact, path, lambda *event: progress.append(event))
    assert progress[0] == (0, len(payload), 0, None)
    assert progress[-1][:2] == (len(payload), len(payload))
    assert progress[-1][2] > 0 and progress[-1][3] == 0
    assert path.read_bytes() == payload
    models.fetch(artifact, path)
    assert calls == [artifact.url]


def test_failed_hash_leaves_no_partial_download(tmp_path, monkeypatch):
    from studio_worker import models

    artifact = models.Artifact("https://example.test/weights.ckpt", "0" * 64)
    monkeypatch.setattr(models, "urlopen", lambda *args, **kwargs: io.BytesIO(b"wrong"))
    with pytest.raises(ValueError, match="SHA-256"):
        models.fetch(artifact, tmp_path / "weights.ckpt")
    assert not list(tmp_path.iterdir())


def test_preconversion_reuses_verified_output_and_invalidates_changed_drop_in(tmp_path, monkeypatch):
    from studio_worker import models

    custom = tmp_path / "models/custom/BS-RoFormer-DrumSep-5stem.ckpt"
    custom.parent.mkdir(parents=True)
    custom.write_bytes(b"first checkpoint")
    custom.with_suffix(".yml").write_text("model: {freqs_per_bands: [2, 4]}")
    catalog = new_catalog(tmp_path)
    runs = []

    def fake_converter(checkpoint, config, architecture, output):
        runs.append(checkpoint.read_bytes())
        assert architecture == "bs_roformer"
        assert config["model"]["freqs_per_bands"] == [2, 4]
        output.write_bytes(b"converted " + checkpoint.read_bytes())

    monkeypatch.setattr(models, "convert_checkpoint", fake_converter)
    model = catalog.materialize(catalog.resolve("drumsep"))
    converted = models.preconvert(model)
    assert converted.read_bytes() == b"converted first checkpoint"
    assert converted.is_relative_to(tmp_path / "models/studiohub")
    assert models.preconvert(model) == converted
    assert runs == [b"first checkpoint"]

    custom.write_bytes(b"replacement")
    replacement = catalog.materialize(catalog.resolve("drumsep"))
    assert replacement.inference_weights == custom
    assert models.preconvert(replacement) != converted
    assert runs == [b"first checkpoint", b"replacement"]
