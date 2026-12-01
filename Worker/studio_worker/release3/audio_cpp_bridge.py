"""Shared native model adapter implemented by the Creative AI runtime."""

from ..creative_ai.audio_cpp_bridge import NATIVE_FALLBACK, audio_cpp_bridge

__all__ = ["NATIVE_FALLBACK", "audio_cpp_bridge"]
