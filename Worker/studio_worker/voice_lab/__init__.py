"""StudioHub Release 3 Voice Lab."""

from .models import VoiceLabError


def run(request, ctx):
    # Keep the V3 entry point lazy for model-only child processes.
    from .pipeline import run as run_job

    return run_job(request, ctx)


__all__ = ["VoiceLabError", "run"]
