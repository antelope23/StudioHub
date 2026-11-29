import json
import subprocess
from dataclasses import dataclass


MAX_MP3_BITRATE = 192_000
LOSSLESS = {"alac", "ape", "flac", "mlp", "shorten", "tak", "truehd", "tta", "wavpack", "wmalossless"}


@dataclass(frozen=True)
class SourceAudio:
    codec: str
    bitrate_bps: int | None

    @property
    def lossless(self):
        return self.codec.startswith("pcm_") or self.codec in LOSSLESS

    @property
    def restoration_available(self):
        return self.codec == "mp3" and self.bitrate_bps is not None and 0 < self.bitrate_bps <= MAX_MP3_BITRATE

    def as_dict(self):
        return {
            "codec": self.codec, "bitrate_bps": self.bitrate_bps, "lossless": self.lossless,
            "restoration_available": self.restoration_available,
        }


def _bitrate(value):
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return None
    return parsed if parsed > 0 else None


def probe_source(source):
    try:
        process = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "a:0",
             "-show_entries", "stream=codec_name,bit_rate:format=format_name,bit_rate",
             "-of", "json", str(source)],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True, timeout=30,
        )
    except FileNotFoundError as exc:
        raise RuntimeError("ffprobe must be on PATH to inspect audio and enable MP3 restoration.") from exc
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
    rate = _bitrate(stream.get("bit_rate"))
    container = metadata.get("format", {})
    if rate is None and codec == "mp3" and container.get("format_name") == "mp3":
        rate = _bitrate(container.get("bit_rate"))
    return SourceAudio(codec, rate)
