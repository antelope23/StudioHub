"""The StudioHub v3 WarpMap wire format and sample rounding."""

import json
import math
from dataclasses import asdict, dataclass
from pathlib import Path

import numpy as np


class AlignmentError(ValueError):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


@dataclass(frozen=True, slots=True)
class Anchor:
    src_sec: float
    dst_sec: float
    kind: str


def sample_frame(seconds: float, rate: int) -> int:
    frames = seconds * rate
    if not 0 <= frames < 2**63:
        raise AlignmentError("invalid_warp_map", "WarpMap time is outside the sample index range.")
    whole = math.floor(frames)
    return whole + (frames - whole >= 0.5)


def _unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise AlignmentError("invalid_warp_map", "WarpMap anchor contains duplicate fields.")
    return result


class WarpMap(tuple):
    """An immutable array of anchors with validation on both time grids."""

    def __new__(cls, anchors):
        result = super().__new__(cls, anchors)
        if len(result) < 2:
            raise AlignmentError("invalid_warp_map", "WarpMap requires at least two anchors.")
        previous_src = previous_dst = -1.0
        for anchor in result:
            if not isinstance(anchor, Anchor) or anchor.kind not in ("vowel", "consonant", "breath"):
                raise AlignmentError("invalid_warp_map", "WarpMap anchor has an invalid kind.")
            for time in (anchor.src_sec, anchor.dst_sec):
                if type(time) not in (int, float) or not 0 <= time < math.inf:
                    raise AlignmentError("invalid_warp_map", "WarpMap times must be finite nonnegative numbers.")
            if anchor.src_sec <= previous_src or anchor.dst_sec <= previous_dst:
                raise AlignmentError("invalid_warp_map", "Both WarpMap time coordinates must strictly increase.")
            previous_src, previous_dst = anchor.src_sec, anchor.dst_sec
        if result[-2].kind != result[-1].kind:
            raise AlignmentError("invalid_warp_map", "The final WarpMap anchor must repeat the preceding kind.")
        return result

    @classmethod
    def read(cls, path: Path) -> "WarpMap":
        try:
            with Path(path).open(encoding="utf-8") as stream:
                data = json.load(stream, object_pairs_hook=_unique_keys)
            if not isinstance(data, list):
                raise TypeError("Expected a JSON array.")
            return cls(Anchor(**item) for item in data)
        except AlignmentError:
            raise
        except (OSError, ValueError, TypeError, RecursionError) as exc:
            raise AlignmentError("invalid_warp_map", f"Invalid WarpMap JSON: {exc}") from exc

    def write(self, path: Path) -> None:
        with Path(path).open("w", encoding="utf-8") as stream:
            json.dump([asdict(anchor) for anchor in self], stream, allow_nan=False, separators=(",", ":"))
            stream.write("\n")

    def frames(self, rate: int, input_frames: int) -> tuple[np.ndarray, np.ndarray]:
        if rate <= 0 or input_frames <= 0 or self[-1].src_sec > input_frames / rate:
            raise AlignmentError("invalid_warp_map", "WarpMap source times exceed the input duration.")
        source = np.fromiter((sample_frame(a.src_sec, rate) for a in self), dtype=np.int64, count=len(self))
        target = np.fromiter((sample_frame(a.dst_sec, rate) for a in self), dtype=np.int64, count=len(self))
        if np.any(np.diff(source) <= 0) or np.any(np.diff(target) <= 0):
            raise AlignmentError("invalid_warp_map", "WarpMap anchors coincide after rounding to samples.")
        return source, target
