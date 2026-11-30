"""Windowed local normalized cross-correlation and coarse-to-fine banded DTW."""

import numpy as np
from scipy import ndimage, signal

from .features import BREATH, CONSONANT, STEP, Features, unit_rows
from .runtime import check_memory
from .warp import AlignmentError


def rigid_shift(lead: np.ndarray, backing: np.ndarray) -> int:
    """Estimate backing delay on the feature grid using Hann-weighted local NCC."""
    max_lag = min(1_200, max(400, abs(len(lead) - len(backing))))
    length = min(len(lead), len(backing), 240)
    if length < 4:
        return 0
    padded = np.pad(np.asarray(backing, dtype=np.float64), (max_lag, max_lag + max(0, len(lead) - len(backing))))
    weights = signal.windows.hann(length, sym=False)
    weights /= weights.sum()
    template_starts = np.linspace(0, len(lead) - length, min(24, 1 + len(lead) // 80), dtype=int)
    scores = np.zeros(2 * max_lag + 1)
    for start in template_starts:
        template = np.asarray(lead[start:start + length], dtype=np.float64)
        centered = template - np.dot(weights, template)
        variance = np.dot(weights, centered**2)
        if variance < 1e-7:
            continue
        candidates = padded[start:start + length + 2 * max_lag]
        mean = signal.correlate(candidates, weights, mode="valid", method="fft")
        local_variance = signal.correlate(candidates**2, weights, mode="valid", method="fft") - mean**2
        covariance = signal.correlate(candidates, centered * weights, mode="valid", method="fft")
        valid = local_variance >= max(variance * 0.025, 1e-8)
        corr = np.where(valid, covariance / np.sqrt(variance * np.maximum(1e-8, local_variance)), 0)
        scores += np.sqrt(variance) * np.clip(corr, -1, 1) ** 3
    if np.max(scores) <= 1e-8:
        return 0
    scores -= 0.01 * np.max(scores) * (np.arange(-max_lag, max_lag + 1) / max_lag) ** 2
    return int(np.argmax(scores) - max_lag)


def _resolution(features, start, end, step):
    grid = np.rint(np.linspace(start, end, max(2, 1 + (end - start) // step))).astype(np.int64)
    if step == 1:
        return grid, features.vector[grid], features.energy[grid], features.state[grid]
    # Low-pass in bounded tiles before decimation so coarse costs retain short events.
    vectors = np.empty((len(grid), features.vector.shape[1]), dtype=np.float32)
    energy = np.empty(len(grid), dtype=np.float32)
    for begin in range(0, len(grid), 1_024):
        indices = grid[begin:begin + 1_024]
        left = max(0, indices[0] - step)
        right = indices[-1] + step + 1
        vectors[begin:begin + len(indices)] = ndimage.uniform_filter1d(
            features.vector[left:right], size=step, axis=0, mode="nearest")[indices - left]
        energy[begin:begin + len(indices)] = ndimage.uniform_filter1d(
            features.energy[left:right], size=step, mode="nearest")[indices - left]
    return grid, unit_rows(vectors), energy, features.state[grid]


def _from_row(values, first, columns):
    if not len(values):
        return np.full(len(columns), np.inf, dtype=np.float32)
    offsets = columns - first
    return np.where((offsets >= 0) & (offsets < len(values)), values[np.clip(offsets, 0, len(values) - 1)], np.inf)


def _band_path(source, target, center, radius, protect_breaths, check_cancelled):
    _, source_vector, source_energy, source_state = source
    _, target_vector, target_energy, target_state = target
    n, m = len(source_vector) - 1, len(target_vector) - 1
    columns = np.arange(n + 1) * (m / n)
    # Itakura parallelogram on normalized time, plus one coarse-grid cell of slack.
    lower = np.maximum(0.5 * columns, m - 2 * (m - columns))
    upper = np.minimum(2 * columns, m - 0.5 * (m - columns))
    starts = np.maximum(0, np.maximum(np.floor(center - radius), np.floor(lower) - 1)).astype(int)
    stops = np.minimum(m + 1, np.minimum(np.ceil(center + radius) + 1, np.ceil(upper) + 2)).astype(int)
    if np.any(stops <= starts):
        return None
    width = int(np.max(stops - starts))
    check_memory((n + 1) * width + width * 128)
    trace = np.full((n + 1, width), 255, dtype=np.uint8)
    prev = older = prev_distance = np.empty(0, dtype=np.float32)
    for i, (start, stop) in enumerate(zip(starts, stops)):
        if i % 256 == 0:
            check_cancelled()
            check_memory()
        j = np.arange(start, stop)
        states = target_state[start:stop]
        similarity = np.einsum("ij,j->i", target_vector[start:stop], source_vector[i])
        neither_voiced = (source_state[i] <= BREATH) & (states <= BREATH)
        distance = np.where(neither_voiced, 0.10, 1 - np.clip(similarity, -1, 1))
        distance += 1.8 * (target_energy[start:stop] - source_energy[i]) ** 2
        mismatch = (source_state[i] <= BREATH) != (states <= BREATH)
        distance += (7.0 if protect_breaths else 0.65) * mismatch
        if protect_breaths:
            distance += 0.9 * neither_voiced * (source_state[i] != states)
        if not i:
            row = np.full(len(j), np.inf, dtype=np.float32)
            row[0] = distance[0]
        else:
            diagonal = _from_row(prev, starts[i - 1], j - 1)
            wide = _from_row(prev, starts[i - 1], j - 2) + 0.5 * _from_row(distance, start, j - 1) + 0.10
            tall = _from_row(older, starts[max(0, i - 2)], j - 1) + 0.5 * _from_row(
                prev_distance, starts[i - 1], j) + 0.10
            choices = np.stack((diagonal, wide, tall))
            moves = np.argmin(choices, axis=0)
            trace[i, :len(j)] = moves
            row = choices[moves, np.arange(len(j))] + distance
        older, prev, prev_distance = prev, row, distance
    if not np.isfinite(prev[-1]):
        return None
    i, j = n, m
    path = [(i, j)]
    steps = ((1, 1), (1, 2), (2, 1))
    while i:
        di, dj = steps[trace[i, j - starts[i]]]
        i, j = i - di, j - dj
        path.append((i, j))
    return np.asarray(path[::-1])


def pyramid(lead: Features, backing: Features, delay: int, protect_breaths: bool, check_cancelled):
    """Return coarse-to-fine correspondences in original five-ms frame indices."""
    source_active = np.flatnonzero(backing.state >= CONSONANT)
    target_active = np.flatnonzero(lead.state >= CONSONANT)
    if len(source_active) < 2 or len(target_active) < 2:
        return None
    s0, s1 = source_active[[0, -1]]
    t0, t1 = target_active[[0, -1]]
    mapped = None
    check_memory(12 * (backing.vector.nbytes + lead.vector.nbytes) // 4)
    for level in (16, 4, 1):
        source = _resolution(backing, s0, s1, level)
        target = _resolution(lead, t0, t1, level)
        xs, ys = source[0], target[0]
        axis = np.arange(len(ys))
        if mapped is None:
            linear = np.linspace(0, len(ys) - 1, len(xs))
            shifted = np.interp(xs - delay, ys, axis)
            center = 0.5 * (linear + shifted)
            radius = int(np.clip(0.09 * len(xs), 14, 72))
        else:
            center = np.interp(np.interp(xs, mapped[:, 0], mapped[:, 1]), ys, axis)
            radius = 14
        center[[0, -1]] = (0, len(ys) - 1)
        path = _band_path(source, target, center, radius, protect_breaths, check_cancelled)
        if path is None:
            path = _band_path(source, target, center, radius * 3, protect_breaths, check_cancelled)
        if path is None:
            raise AlignmentError("stage_failed", "No Itakura-constrained path for these vocal takes.")
        mapped = np.column_stack((xs[path[:, 0]], ys[path[:, 1]]))
    return mapped
