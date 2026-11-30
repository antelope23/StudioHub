import json
import subprocess
from dataclasses import dataclass
from functools import cached_property


MAX_AUTO_BITRATE = 192_000


@dataclass(frozen=True)
class SourceAudio:
    codec: str
    bitrate_bps: int | None
    format_name: str | None = None
    sample_rate_hz: int | None = None

    @cached_property
    def _descriptor(self):
        from av.codec import Codec

        try:
            return Codec(self.codec, "r")
        except ValueError:
            return None

    @property
    def lossless(self):
        return self.codec.startswith("dsd_") or (self._descriptor is not None and self._descriptor.lossless)

    @property
    def lossy(self):
        # A descriptor can cover both variants of a codec, e.g. WavPack.
        return not self.lossless and self._descriptor is not None and self._descriptor.lossy

    @property
    def restoration_available(self):
        return self.lossy and self.bitrate_bps is not None and 0 < self.bitrate_bps <= MAX_AUTO_BITRATE

    def as_dict(self):
        return {
            "codec": self.codec, "bitrate_bps": self.bitrate_bps, "lossless": self.lossless, "lossy": self.lossy,
            "restoration_available": self.restoration_available, "format_name": self.format_name,
            "sample_rate_hz": self.sample_rate_hz,
        }


def _positive_int(value):
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return None
    return parsed if parsed > 0 else None


def probe_source(source):
    try:
        process = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "a:0",
             "-show_entries", "stream=codec_name,bit_rate,sample_rate:format=format_name,bit_rate,nb_streams",
             "-of", "json", str(source)],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True, timeout=30,
        )
    except FileNotFoundError as exc:
        raise RuntimeError("ffprobe must be on PATH to inspect audio and enable Apollo.") from exc
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(f"ffprobe failed for {source}: {exc.stderr.strip()}") from exc
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"ffprobe timed out for {source}.") from exc
    metadata = json.loads(process.stdout)
    streams = metadata.get("streams", [])
    if not streams or not streams[0].get("codec_name"):
        raise ValueError(f"ffprobe did not identify an audio stream: {source}")
    stream = streams[0]
    codec = stream["codec_name"].lower()
    bitrate = _positive_int(stream.get("bit_rate"))
    container = metadata.get("format", {})
    format_name = container.get("format_name")
    if bitrate is None and container.get("nb_streams") == 1:
        # Container overhead makes this a conservative fallback for Auto.
        bitrate = _positive_int(container.get("bit_rate"))
    return SourceAudio(codec, bitrate, format_name, _positive_int(stream.get("sample_rate")))


def restore_mix(render, mix, destination, *, apollo, delimit, end):
    """Apply the chosen input processors in signal order."""
    effects = []
    if apollo:
        effects.append(("apollo-lew-universal", "restored", "apollo"))
    if delimit:
        effects.append(("delimit-becruily", "delimit", "delimit"))

    start = 0.02
    width = (end - start) / max(1, len(effects))
    for index, (model, stem, effect) in enumerate(effects):
        span = (start + index * width, min(end, start + (index + 1) * width))
        tracks, = render.predict("restoration", span, mix, ((model, (stem,)),), effect=effect)
        mix = tracks[stem]
    return mix.rename(destination)
