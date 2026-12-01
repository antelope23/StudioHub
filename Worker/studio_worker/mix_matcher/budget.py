"""Matcher errors and validation for the MPS environment."""

import math
import os


class MatcherError(ValueError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def check_watermark():
    value = os.environ.get("PYTORCH_MPS_HIGH_WATERMARK_RATIO")
    if value is not None:
        try:
            ratio = float(value)
        except ValueError:
            ratio = 0
        if not math.isfinite(ratio) or ratio <= 0:
            raise MatcherError("invalid_request", "PYTORCH_MPS_HIGH_WATERMARK_RATIO must be positive")
