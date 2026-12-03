"""Matcher errors, memory sampling and validation for the MPS environment."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import math
import os
from threading import Event

from ..vocal_align.runtime import stage_memory


class MatcherError(ValueError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


@contextmanager
def watch_fit(check_cancelled):
    """Keep sampling while a single CPU or MPS kernel occupies the fitter."""
    memory = stage_memory(MatcherError)
    memory.check(force=True)
    stop = Event()

    def sample():
        while not stop.wait(0.075):
            memory.check()

    with ThreadPoolExecutor(max_workers=1, thread_name_prefix="mix-memory") as sampler:
        pending = sampler.submit(sample)

        def check():
            check_cancelled()
            if pending.done():
                pending.result()

        try:
            yield check
        finally:
            stop.set()
        pending.result()
    memory.check(force=True)


def check_watermark():
    value = os.environ.get("PYTORCH_MPS_HIGH_WATERMARK_RATIO")
    if value is not None:
        try:
            ratio = float(value)
        except ValueError:
            ratio = 0
        if not math.isfinite(ratio) or ratio <= 0:
            raise MatcherError("invalid_request", "PYTORCH_MPS_HIGH_WATERMARK_RATIO must be positive")
