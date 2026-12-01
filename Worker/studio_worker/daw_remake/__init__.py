"""Standalone, SSD-backed audio-to-DAW remake exports."""


def run_remake(source, *, options=None, ssd=None, emit=lambda _: None, check_cancelled=lambda: None):
    from .pipeline import run_remake as run

    return run(source, options=options, ssd=ssd, emit=emit, check_cancelled=check_cancelled)


__all__ = ["run_remake"]
