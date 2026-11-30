"""Release 3 creative operations for the SSD worker."""

from __future__ import annotations

from typing import TYPE_CHECKING

from .runtime import CreativeError, V3Artifact

if TYPE_CHECKING:
    from ..release3.contracts import V3JobContext, V3Request


def run(request: V3Request, ctx: V3JobContext) -> list[V3Artifact]:
    """Execute a V3Request and return artifacts for the worker to publish."""
    from . import sam_audio, vocal_to_bgm

    runners = {"vocal_to_bgm": vocal_to_bgm.run, "sam_audio": sam_audio.run}
    options = request.options
    operation = options.get("operation")
    if not isinstance(operation, str) or operation not in runners:
        raise CreativeError("invalid_request", "Expected creative_ai operation vocal_to_bgm or sam_audio.")
    prompt = options.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip() or len(prompt) > 2000:
        raise CreativeError("invalid_request", "prompt must contain 1 to 2000 characters.")
    return runners[operation](request, ctx, prompt.strip())
