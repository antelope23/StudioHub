"""Standalone, SSD-backed vocal restoration for StudioHub."""

__all__ = ["run", "run_suno_rescue"]


def run(request, ctx):
    from .pipeline import run as render

    return render(request, ctx)


def run_suno_rescue(request, progress_cb):
    """Render the request and call progress_cb with JSON-compatible event objects."""
    from .pipeline import run_suno_rescue as run

    return run(request, progress_cb)
