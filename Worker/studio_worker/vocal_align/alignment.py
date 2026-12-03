"""Turn acoustic and lyric correspondences into sample-accurate, bounded WarpMaps."""

import math
from dataclasses import dataclass, replace

import numpy as np

from .dtw import pyramid, rigid_shift
from .features import BREATH, CONSONANT, SILENCE, STEP, VOICED, Features
from .runtime import check_memory
from .warp import AlignmentError, Anchor, WarpMap, sample_frame


@dataclass(frozen=True, slots=True)
class Settings:
    mode: str = "auto"
    tightness: float = 100.0
    protect_breaths: bool = True
    protect_consonants: bool = True
    stretch: tuple[float, float] = (0.75, 1.5)
    feature_backend: str = "auto"

    @classmethod
    def from_options(cls, options):
        mode = options.get("mode", "auto")
        features = options.get("feature_backend", "auto")
        tightness = options.get("tightness", 100.0)
        breaths = options.get("protect_breaths", True)
        consonants = options.get("protect_consonants", True)
        stretch = options.get("max_stretch_ratio", (0.75, 1.5))
        if mode not in ("auto", "textless", "singing", "ctc"):
            raise AlignmentError("invalid_request", "mode must be auto, textless, singing or ctc.")
        if features not in ("auto", "contentvec", "wavlm", "mfcc"):
            raise AlignmentError("invalid_request", "feature_backend must be auto, contentvec, wavlm or mfcc.")
        if type(tightness) not in (int, float) or not 0 <= tightness <= 100:
            raise AlignmentError("invalid_request", "tightness must be a number between 0 and 100.")
        if type(breaths) is not bool or type(consonants) is not bool:
            raise AlignmentError("invalid_request", "The protection options must be booleans.")
        if type(stretch) in (int, float) and 1 <= stretch < math.inf:
            stretch = (1 / stretch, stretch)
        if (not isinstance(stretch, (tuple, list)) or len(stretch) != 2
                or any(type(value) not in (int, float) for value in stretch)
                or not 0 < stretch[0] <= 1 <= stretch[1] < math.inf):
            raise AlignmentError("invalid_request", "max_stretch_ratio must bracket 1 with finite positive ratios.")
        return cls(mode, tightness, breaths, consonants, tuple(stretch), features)


def identity(rate, frames):
    return WarpMap((Anchor(0, 0, "vowel"), Anchor(frames / rate, frames / rate, "vowel")))


def _bounded_path(ideal, minimum, maximum):
    """Retain the desired end when reachable, keeping every interval within bounds."""
    if len(ideal) == 1:
        return ideal.copy()
    lower_to_end = np.r_[np.cumsum(minimum[::-1], dtype=np.int64)[::-1], 0]
    upper_to_end = np.r_[np.cumsum(maximum[::-1], dtype=np.int64)[::-1], 0]
    fitted = np.empty_like(ideal)
    fitted[0] = ideal[0]
    fitted[-1] = np.clip(ideal[-1], ideal[0] + lower_to_end[0], ideal[0] + upper_to_end[0])
    for i in range(1, len(ideal) - 1):
        lower = max(fitted[i - 1] + minimum[i - 1], fitted[-1] - upper_to_end[i])
        upper = min(fitted[i - 1] + maximum[i - 1], fitted[-1] - lower_to_end[i])
        fitted[i] = min(max(ideal[i], lower), upper)
    return fitted


def _fit_map(source, desired, kinds, locked, important, rate, frames, settings, trim_before,
             *, preserve_duration=False):
    source = np.asarray(source, dtype=np.int64)
    desired = np.asarray(desired, dtype=np.float64)
    trim_index = int(np.searchsorted(source, trim_before))
    if source[trim_index] != trim_before:
        trim_destination = np.interp(trim_before, source, desired)
        source = np.insert(source, trim_index, trim_before)
        desired = np.insert(desired, trim_index, trim_destination)
        important = np.insert(important, trim_index, True)
        kinds.insert(trim_index, kinds[trim_index - 1])
        locked.insert(trim_index, locked[trim_index - 1])
    desired = source + settings.tightness / 100 * (desired - source)
    if np.any(~np.isfinite(desired)) or np.max(np.abs(desired)) >= 2**61:
        raise AlignmentError("invalid_warp_map", "Requested alignment exceeds the sample index range.")
    lengths = np.diff(source)
    minimum = np.where(locked, lengths, np.ceil(lengths * settings.stretch[0])).astype(np.int64)
    # No destination interval needs to exceed the furthest desired anchor plus all source frames.
    cap = max(frames, int(np.ptp(desired)) + frames)
    maximum = np.where(locked, lengths, np.minimum(cap, np.floor(lengths * settings.stretch[1]))).astype(np.int64)
    # For a protected chain, average the desired placement of its boundaries around one rigid translation.
    fixed = minimum == maximum
    fixed_length = np.r_[0, np.cumsum(np.where(fixed, lengths, 0))]
    group_starts = np.r_[0, np.flatnonzero(~fixed) + 1]
    groups = np.cumsum(np.r_[False, ~fixed])
    weight = np.where(important, 8, 1)
    ideal = np.floor(np.add.reduceat((desired - fixed_length) * weight, group_starts)
                     / np.add.reduceat(weight, group_starts) + 0.5).astype(np.int64)
    # The shortest possible map must place the first audible sample at or after zero.
    ideal[0] = max(ideal[0], -np.sum(minimum[:trim_index]))
    if preserve_duration:
        # A pair recorded on the same timeline has a known end even when the last
        # matching articulation is early or late. Keep the end reachable without
        # violating any protected duration or local stretch bound.
        ideal[0] = np.clip(ideal[0], frames - maximum.sum(), frames - minimum.sum())
        ideal[-1] = frames - fixed_length[-1]
    mandatory = np.unique(groups[important])
    lo, hi = minimum[~fixed], maximum[~fixed]
    lower = np.r_[0, np.cumsum(lo)]
    upper = np.r_[0, np.cumsum(hi)]
    fitted = _bounded_path(ideal[mandatory], np.diff(lower[mandatory]), np.diff(upper[mandatory]))
    placed = np.empty_like(ideal)
    placed[mandatory] = fitted
    for left, right in zip(mandatory, mandatory[1:]):
        if right > left + 1:
            section = ideal[left:right + 1].copy()
            section[0], section[-1] = placed[left], placed[right]
            placed[left:right + 1] = _bounded_path(section, lo[left:right], hi[left:right])
    target = placed[groups] + fixed_length
    start = int(np.searchsorted(target, 0))
    if start and start < len(target) and target[start] > 0:
        # Trim in silence, rounding toward a remaining length with a legal sample ratio.
        kept = int(target[start])
        if not fixed[start - 1]:
            interval = int(lengths[start - 1])
            ideal_length = math.floor(kept * interval / int(target[start] - target[start - 1]) + 0.5)
            shortest = max(1, math.ceil(kept / settings.stretch[1]))
            longest = min(interval, math.floor(kept / settings.stretch[0]))
            kept = min(max(ideal_length, shortest), longest)
        cut = source[start] - kept
        start -= 1
        source[start], target[start] = cut, 0
    if start >= len(target) - 1:
        raise AlignmentError("stage_failed", "Alignment would place the entire take before time zero.")
    anchors = [Anchor(int(source[i]) / rate, int(target[i]) / rate, kinds[min(i, len(kinds) - 1)])
               for i in range(start, len(target))]
    warp = WarpMap(anchors)
    warp.frames(rate, frames)
    return warp


def _timeline(mapped, delay, times):
    if mapped is None:
        return times - delay * STEP
    source = (mapped[:, 0] + 0.5) * STEP
    delta = (mapped[:, 1] - mapped[:, 0]) * STEP
    return times + np.interp(times, source, delta)


def _edges(state):
    voiced = state >= CONSONANT
    transitions = np.flatnonzero(voiced[1:] != voiced[:-1]) + 1
    return transitions, voiced[transitions]


def _match_edges(lead, backing, mapped, delay):
    left, rising = _edges(backing.state)
    right, target_rising = _edges(lead.state)
    estimated = _timeline(mapped, delay, left * STEP)
    pairs = {}
    after = 0
    for source, want, value in zip(left, estimated, rising):
        start = max(after, np.searchsorted(right, (want - 0.085) / STEP))
        stop = np.searchsorted(right, (want + 0.085) / STEP, side="right")
        candidates = np.flatnonzero(target_rising[start:stop] == value) + start
        if candidates.size:
            match = candidates[np.argmin(abs(right[candidates] * STEP - want))]
            pairs[source] = right[match] * STEP
            after = match + 1
    return pairs


def textless_map(lead: Features, backing: Features, rate, frames, settings, check_cancelled,
                 *, preserve_duration=False):
    if not settings.tightness or not np.any(lead.state >= CONSONANT) or not np.any(backing.state >= CONSONANT):
        return identity(rate, frames)
    delay = rigid_shift(lead.energy, backing.energy)
    mapped = pyramid(lead, backing, delay, settings.protect_breaths, check_cancelled)
    labels = backing.state
    boundaries = np.flatnonzero(labels[1:] != labels[:-1]) + 1
    matches = _match_edges(lead, backing, mapped, delay)
    last = len(labels)
    grid = np.r_[0, boundaries, last]
    times = np.minimum(grid * STEP, frames / rate)
    times[-1] = frames / rate
    target = _timeline(mapped, delay, times)
    if matches:
        first, final = next(iter(matches)), next(reversed(matches))
        target[0] = matches[first] - first * STEP
        target[-1] = times[-1] + matches[final] - final * STEP
        for i, boundary in enumerate(boundaries, 1):
            target[i] = matches.get(boundary, target[i])

    source, desired, kinds, locked, important = [0], [target[0] * rate], [], [], [True]
    for index, (left, right) in enumerate(zip(grid, grid[1:])):
        state = labels[left]
        kind = ("breath", "breath", "consonant", "vowel")[state]
        quiet_edge = state == SILENCE and (left == 0 or (right == last and not preserve_duration))
        protected = (settings.protect_breaths and (state == BREATH or quiet_edge)
                     or kind == "consonant" and settings.protect_consonants)
        # Keep the coarse edge match and retain interior DTW motion in longer vowels.
        interior = np.arange(left + 18, right - 8, 18) if not protected and state != SILENCE else np.empty(0, dtype=int)
        dense = np.r_[interior, right]
        dense_times = np.minimum(dense * STEP, frames / rate)
        dense_times[-1] = times[index + 1]
        wet = _timeline(mapped, delay, dense_times)
        edge_deltas = target[index:index + 2] - _timeline(mapped, delay, times[index:index + 2])
        wet += np.interp(dense_times, times[index:index + 2], edge_deltas)
        for sec, dst, knot in zip(dense_times, wet, dense):
            frame = sample_frame(float(sec), rate)
            if frame <= source[-1]:
                continue
            source.append(frame)
            desired.append(dst * rate)
            kinds.append(kind)
            locked.append(protected)
            important.append(knot == right)
    first_sound = np.flatnonzero(backing.state != SILENCE)[0] * STEP
    return _fit_map(source, desired, kinds, locked, np.asarray(important), rate, frames, settings,
                    min(frames, sample_frame(float(first_sound), rate)), preserve_duration=preserve_duration)


def _lyric_targets(lead, backing):
    lead_lexical = [p for p in lead if p.kind != "breath"]
    back_lexical = [p for p in backing if p.kind != "breath"]
    if not back_lexical or [p.label for p in lead_lexical] != [p.label for p in back_lexical]:
        raise AlignmentError("stage_failed", "Lead and backing did not align to the same lyric units.")
    anchors = {}
    for original, match in zip(back_lexical, lead_lexical):
        anchors.setdefault(original.start, []).append(match.start)
        anchors.setdefault(original.end, []).append(match.end)
    source = np.asarray(sorted(anchors))
    target = np.asarray([np.mean(anchors[sec]) for sec in source])
    lead_breaths = [p for p in lead if p.label == "AP"]
    if not lead_breaths:
        return source, target
    midpoints = np.asarray([(p.start + p.end) / 2 for p in lead_breaths])
    matches = dict(zip(source, target))
    after = 0
    for original in (p for p in backing if p.label == "AP"):
        midpoint = (original.start + original.end) / 2
        j = np.searchsorted(source, midpoint)
        left = target[j - 1] if j else 0
        right = target[j] if j < len(target) else float("inf")
        first = max(after, np.searchsorted(midpoints, left))
        last = np.searchsorted(midpoints, right, side="right")
        if first < last:
            expected = np.interp(midpoint, source, target)
            selected = first + np.argmin(abs(midpoints[first:last] - expected))
            matched = lead_breaths[selected]
            matches.setdefault(original.start, max(left, matched.start))
            matches.setdefault(original.end, min(right, matched.end))
            after = selected + 1
    source = np.asarray(sorted(matches))
    return source, np.asarray([matches[sec] for sec in source])


def _vowel_body(start, end, features):
    guard = min(0.025, (end - start) * 0.20)
    lower, upper = start + guard, end - guard
    if features is None:
        return (lower, upper) if upper - lower >= 0.015 else None
    first, last = math.ceil(lower / STEP), math.floor(upper / STEP)
    energy = features.energy[first:last]
    if len(energy) < 3:
        return None
    movement = np.abs(np.gradient(energy))
    stable = (features.state[first:last] == VOICED) & (movement < 0.14)
    edges = np.flatnonzero(np.diff(np.r_[False, stable, False]))
    if len(edges) == 0:
        return None
    beginnings, endings = edges[::2], edges[1::2]
    longest = np.argmax(endings - beginnings)
    a, b = beginnings[longest], endings[longest]
    return ((first + a) * STEP, (first + b) * STEP) if b - a >= 3 else None


def lyrics_map(lead, backing, rate, frames, settings=Settings(), *, stationary_vowels=False, features=None,
               preserve_duration=False, timing_guide=None):
    refs, times = _lyric_targets(lead, backing)
    if timing_guide is not None:
        refs = np.asarray([p.src_sec for p in timing_guide])
        times = np.asarray([p.dst_sec for p in timing_guide])
    source, desired, kinds, locked = [0], [], [], []
    duration = frames / rate
    audible = np.flatnonzero(features.state != SILENCE) if features is not None else np.empty(0, dtype=int)
    silence_start = min(duration, (audible[-1] + 1) * STEP) if audible.size else duration
    def fitted(sec):
        return sec + np.interp(sec, refs, times - refs)

    desired.append(fitted(0) * rate)

    def interval(end, kind, protected):
        end = min(duration, end)
        if preserve_duration and kind == "breath" and protected and end == duration and silence_start < end:
            # CTC blank can include both an audible breath and recorded silence.
            # Keep the breath sample-exact and absorb the endpoint correction in silence.
            interval(silence_start, kind, True)
            protected = False
        frame = sample_frame(end, rate)
        if frame > source[-1]:
            source.append(frame)
            desired.append(fitted(frame / rate) * rate)
            kinds.append(kind)
            locked.append(protected)

    for phone in backing:
        interval(phone.start, "breath", settings.protect_breaths and stationary_vowels)
        if phone.kind == "vowel" and stationary_vowels and settings.protect_consonants:
            body = _vowel_body(phone.start, phone.end, features)
            if body is not None:
                interval(body[0], "vowel", True)
                interval(body[1], "vowel", False)
            interval(phone.end, "vowel", True)
        else:
            audible_breath = phone.kind == "breath" and (stationary_vowels or phone.label not in ("SP", "<SP>", "pau"))
            protected = (audible_breath and settings.protect_breaths
                         or phone.kind == "consonant" and settings.protect_consonants)
            interval(phone.end, phone.kind, protected)
    interval(duration, "breath", settings.protect_breaths and stationary_vowels)
    first_sound = next(p.start for p in backing if p.label not in ("SP", "<SP>", "pau"))
    if audible.size:
        first_sound = min(first_sound, audible[0] * STEP)
    return _fit_map(source, desired, kinds, locked, np.ones(len(source), dtype=bool), rate, frames, settings,
                    min(frames, sample_frame(float(first_sound), rate)), preserve_duration=preserve_duration)


def _acoustic_error(lead, backing, warp, check_cancelled):
    """Compare acoustic timbre and activity on the same backing-frame grid for every candidate."""
    src = np.asarray([k.src_sec for k in warp])
    dst = np.asarray([k.dst_sec for k in warp])
    error = np.zeros(2, dtype=np.float64)
    for start in range(0, len(backing.state), 2_048):
        check_cancelled()
        check_memory()
        stop = min(start + 2_048, len(backing.state))
        sec = (np.arange(start, stop) + 0.5) * STEP
        mapped = np.interp(sec, src, dst)
        indices = np.floor(mapped / STEP).astype(np.int64)
        present = (sec >= src[0]) & (sec <= src[-1]) & (indices < len(lead.state))
        indices = np.minimum(indices, len(lead.state) - 1)
        spectral = lead.vector[indices] * present[:, None] - backing.vector[start:stop]
        activity = lead.energy[indices] * present - backing.energy[start:stop]
        error[0] += np.sum(spectral ** 2)
        error[1] += np.sum(activity ** 2)
    return error


def ctc_map(lead_phones, backing_phones, lead, backing, rate, frames, settings, check_cancelled, *, preserve_duration):
    def fit(guide=None):
        return lyrics_map(lead_phones, backing_phones, rate, frames, settings, stationary_vowels=True,
                          features=backing, preserve_duration=preserve_duration, timing_guide=guide)

    lyrics = fit()
    original = identity(rate, frames)
    original_error = _acoustic_error(lead, backing, original, check_cancelled)
    if np.all(_acoustic_error(lead, backing, lyrics, check_cancelled) <= original_error):
        return lyrics, None
    # Forced CTC paths can exist even for incorrect words. When that path worsens
    # the acoustic match, refine its placement while retaining its protected phones.
    try:
        guide = textless_map(lead, backing, rate, frames, replace(settings, tightness=100),
                             check_cancelled, preserve_duration=preserve_duration)
    except AlignmentError as exc:
        if exc.code != "stage_failed":
            raise
    else:
        refined = fit(guide)
        refined_error = _acoustic_error(lead, backing, refined, check_cancelled)
        if np.all(refined_error <= original_error) and np.any(refined_error < original_error):
            return refined, "Acoustic timing refined an inconsistent MMS lyric path within the phone stretch bounds."
    return original, "The MMS lyric path worsened the acoustic match. The take keeps its original timing."
