"""Install the pinned ONNX asset and prepare a Python 3.12 pretty_midi wheel."""

import base64
import csv
import hashlib
import io
import json
import os
import sys
import zipfile
from pathlib import Path

from ..models import Artifact, fetch
from ..storage import SSD


PRETTY_MIDI_WHEEL = Artifact(
    "https://files.pythonhosted.org/packages/db/4f/fae82739ec54708915e90772938ac2745f2084550223f94cbee175a24910/"
    "pretty_midi-0.2.11.post0-py3-none-any.whl",
    "a3e2321736245a9c92259716d85a4762f16b7bde2f591fb0dba95bdb6e793d8a",
)


def _pretty_midi(directory):
    download = directory / "upstream.whl"
    fetch(PRETTY_MIDI_WHEEL, download)
    # This package uses only resources.files(), available from Python 3.12.
    # Substitute the stdlib module so uv need not install the backport.
    root = "pretty_midi-0.2.11.post0.dist-info"
    record = f"{root}/RECORD"
    src = "pretty_midi/fluidsynth.py"
    metadata = f"{root}/METADATA"
    with zipfile.ZipFile(download) as wheel:
        files = {name: wheel.read(name) for name in wheel.namelist() if name != record}
    if b"import importlib_resources\n" not in files[src] or b"Requires-Dist: importlib_resources\n" not in files[metadata]:
        raise RuntimeError("The pinned pretty_midi wheel has an unexpected resources dependency.")
    files[src] = files[src].replace(b"import importlib_resources\n", b"from importlib import resources as importlib_resources\n")
    files[metadata] = files[metadata].replace(b"Requires-Dist: importlib_resources\n", b"")
    rows = io.StringIO(newline="")
    written = csv.writer(rows)
    path = directory / PRETTY_MIDI_WHEEL.url.rsplit("/", 1)[-1]
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as wheel:
        for name, data in files.items():
            checksum = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
            written.writerow((name, f"sha256={checksum}", len(data)))
            wheel.writestr(name, data)
        written.writerow((record, "", ""))
        wheel.writestr(record, rows.getvalue())


def main(directory):
    ssd = SSD(os.environ["STUDIOHUB_SSD_ROOT"])
    catalog = Path(__file__).resolve().parents[2] / "presets/models_daw_remake.json"
    asset = json.loads(catalog.read_text(encoding="utf-8"))["basic_pitch"]
    destination = ssd.path(asset["file"])
    with ssd.model_stage_lock(lambda: ssd.path(".")):
        fetch(Artifact(asset["url"], asset["sha256"]), destination)
    _pretty_midi(ssd.path(directory))
    print(f"Basic Pitch ONNX ready at {destination}")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
