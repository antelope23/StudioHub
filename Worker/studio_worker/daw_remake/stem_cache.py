"""Content-addressed, atomic bundles of sample-aligned 44.1 kHz stems."""

import fcntl
import hashlib
import json
import re
import shutil
import tempfile
import time
from pathlib import Path

import soundfile as sf

from ..audio import SAMPLE_RATE


STEMS = ("vocals", "bass", "drums", "other", "kick", "snare", "hihat", "perc")


def source_digest(path, check=lambda: None):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        while block := stream.read(1024 * 1024):
            check()
            digest.update(block)
    return digest.hexdigest()


class StemCache:
    def __init__(self, ssd, check=lambda: None):
        self.ssd = ssd
        self.check = check

    def _entry(self, digest, params):
        if not re.fullmatch(r"[a-f0-9]{64}", digest):
            raise ValueError("Invalid source SHA-256.")
        encoded = json.dumps(params, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()
        variant = hashlib.sha256(encoded).hexdigest()
        return self.ssd.path(Path("cache/stems") / digest / variant)

    def _read(self, entry, frames):
        if not entry.is_dir():
            return None
        stems = {stem: self.ssd.path(entry / f"{stem}.wav") for stem in STEMS}
        for path in stems.values():
            try:
                info = sf.info(path)
            except (OSError, sf.LibsndfileError):
                return None
            if (info.frames, info.samplerate, info.channels, info.subtype) != (frames, SAMPLE_RATE, 2, "FLOAT"):
                return None
        return stems

    def lookup(self, digest, params, frames):
        self.check()
        return self._read(self._entry(digest, params), frames)

    def get_or_create(self, digest, params, frames, build):
        entry = self._entry(digest, params)
        if stems := self._read(entry, frames):
            return stems, True
        entry.parent.mkdir(parents=True, exist_ok=True)
        with self.ssd.path(entry.with_suffix(".lock")).open("ab") as lock:
            while True:
                self.check()
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    time.sleep(0.05)
            if stems := self._read(entry, frames):
                return stems, True
            with tempfile.TemporaryDirectory(prefix=".stems-", dir=entry.parent) as scratch:
                pending = Path(scratch) / "bundle"
                pending.mkdir()
                build(pending)
                if self._read(pending, frames) is None:
                    raise ValueError("Separation did not produce eight aligned stereo float WAVs.")
                self.check()
                if entry.is_dir():
                    shutil.rmtree(entry)
                pending.rename(self.ssd.path(entry))
        return {stem: entry / f"{stem}.wav" for stem in STEMS}, False
