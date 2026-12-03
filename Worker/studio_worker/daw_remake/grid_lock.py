"""Scope selection and a shared musical grid for untouched and stretched audio."""

import math
import shutil
from bisect import bisect_left
from dataclasses import dataclass

import numpy as np
import soundfile as sf

from ..audio import BLOCK_FRAMES
from ..vocal_align.warp import Anchor, WarpMap, sample_frame


GUIDE_RATE = 48_000
BEATS_PER_BAR = 4
HOOK_LABELS = {"chorus", "hook", "drop", "refrain"}


@dataclass(frozen=True)
class Segment:
    start: float
    end: float
    label: str


@dataclass(frozen=True)
class GridLock:
    start_sec: float
    end_sec: float
    beat_times: tuple[float, ...]  # Seconds relative to the selected downbeat.
    bpm: float
    markers: tuple[tuple[str, float], ...]

    @property
    def duration(self):
        return self.end_sec - self.start_sec

    def beat_at(self, seconds):
        return _beat_at(self.beat_times, seconds)

    def seconds_at(self, beat):
        index = min(int(beat), len(self.beat_times) - 2)
        first, last = self.beat_times[index:index + 2]
        return first + (beat - index) * (last - first)

    @property
    def beats_count(self):
        return self.beat_at(self.duration)

    @property
    def bars_count(self):
        return math.ceil(self.beats_count / BEATS_PER_BAR - 1e-8)

    @property
    def flat_duration(self):
        return self.beats_count * 60 / self.bpm

    @property
    def is_variable_tempo(self):
        intervals = np.diff(self.beat_times)
        return bool(np.ptp(intervals) > max(0.003, np.median(intervals) * 0.008))

    def warp_map(self, input_frames=None):
        # The trimmed/resampled WAV may differ from the analytic endpoint by a sample.
        actual = self.duration if input_frames is None else input_frames / GUIDE_RATE
        end_frame = sample_frame(actual, GUIDE_RATE)
        anchors = [Anchor(0.0, 0.0, "consonant")]
        limit = sample_frame(self.flat_duration, GUIDE_RATE)
        for index, seconds in enumerate(self.beat_times[1:], 1):
            target = index * 60 / self.bpm
            if sample_frame(seconds, GUIDE_RATE) >= end_frame or sample_frame(target, GUIDE_RATE) >= limit:
                break
            anchors.append(Anchor(seconds, target, "consonant"))
        anchors.append(Anchor(actual, self.flat_duration, "consonant"))
        return WarpMap(anchors)


def _seconds(value, name):
    if type(value) not in (int, float) or not 0 <= value < math.inf:
        raise ValueError(f"{name} must be a finite nonnegative number.")
    return float(value)


def parse_segments(segments):
    result = []
    for segment in segments:
        if not isinstance(segment, dict):
            raise ValueError("Each Beat Finder segment must be an object.")
        start = _seconds(segment.get("start", segment.get("startSeconds", segment.get("start_sec"))), "segment start")
        end = _seconds(segment.get("end", segment.get("endSeconds", segment.get("end_sec"))), "segment end")
        label = segment.get("label")
        if end < start or not isinstance(label, str) or not label.strip():
            raise ValueError("A segment needs an ordered interval and a label.")
        if end > start and label.casefold() not in ("start", "end"):
            result.append(Segment(start, end, label.strip()))
    return sorted(result, key=lambda segment: segment.start)


def _times(values, label, duration):
    result = [_seconds(value, label) for value in values]
    if any(b <= a for a, b in zip(result, result[1:])):
        raise ValueError(f"{label} must be strictly increasing.")
    return [min(value, duration) for value in result if value <= duration + 1e-8]


def _nearest(times, target):
    index = min(bisect_left(times, target), len(times) - 1)
    if index and abs(times[index - 1] - target) < abs(times[index] - target):
        return index - 1
    return index


def _beat_at(times, seconds):
    index = bisect_left(times, seconds)
    if index == 0:
        return 0.0
    if index == len(times):
        return float(index - 1)
    first, last = times[index - 1:index + 1]
    return index - 1 + (seconds - first) / (last - first)


def _meter_grid(beats, downbeats, duration, bpm, beat_offset):
    if bpm is not None and not 30 <= _seconds(bpm, "bpm") <= 300:
        raise ValueError("bpm must be between 30 and 300.")
    pulses = _times(beats, "beats", duration)
    bars = _times(downbeats, "downbeats", duration)
    if beat_offset is not None and not bars:
        bars = [_seconds(beat_offset, "beat_offset")]
    origin = bars[0] if bars else pulses[0] if pulses else 0.0
    if origin >= duration:
        raise ValueError("The first downbeat must fall inside the source.")
    step = 60 / (bpm or 120)
    if len(pulses) >= 2:
        step = float(np.median(np.diff(pulses)))
    elif len(bars) >= 2:
        step = float(np.median(np.diff(bars))) / BEATS_PER_BAR
    if not 0.18 <= step <= 2.1:
        raise ValueError("The detected beat intervals are outside the supported tempo range.")
    grid = [origin]
    if pulses:
        nearest = _nearest(pulses, origin)
        if abs(pulses[nearest] - origin) < min(0.12, step * 0.3):
            pulses = pulses[nearest + 1:]
        else:
            pulses = [value for value in pulses if value - origin >= step * 0.45]

    # Reconcile measured beats with authoritative bar boundaries. When tracking
    # missed a beat in a bar, insert it without moving the surrounding anchors.
    for boundary in bars[1:]:
        span = boundary - grid[-1]
        if span < 0.4:
            continue
        tolerance = min(step * 0.29, 0.13)
        nearby = pulses[bisect_left(pulses, grid[-1] + tolerance):bisect_left(pulses, boundary - tolerance)]
        measured_count = len(nearby) + 1
        if measured_count % BEATS_PER_BAR == 0:
            grid.extend(nearby)
        else:
            count = BEATS_PER_BAR * max(1, round(span / (BEATS_PER_BAR * step)))
            for index in range(1, count):
                expected = boundary - span * (count - index) / count
                candidate = nearby[_nearest(nearby, expected)] if nearby else expected
                grid.append(candidate if abs(candidate - expected) < tolerance else expected)
        grid.append(boundary)
        pulses = [t for t in pulses if t > boundary + tolerance]

    for pulse in pulses:
        distance = pulse - grid[-1]
        if distance < 0.16:
            continue
        count = max(1, round(distance / step)) if distance > step * 1.65 else 1
        previous = grid[-1]
        grid.extend(previous + distance * i / count for i in range(1, count + 1))
    if len(grid) >= 2:
        step = float(np.median(np.diff(grid[-9:])))
    while grid[-1] < duration - 1e-8:
        grid.append(grid[-1] + step)
    if len(grid) < 2:
        grid.append(origin + step)
    return grid


def _hook(grid, duration, sections, start_sec, end_sec, bars, energy, hop):
    downbeats = [time for time in grid[::BEATS_PER_BAR] if time <= duration + 1e-8]
    if len(downbeats) < 2:
        raise ValueError("The source has fewer than four beats. Use full_track for a partial bar.")
    last = len(downbeats) - 1
    if start_sec is not None:
        start = _seconds(start_sec, "start_sec")
        end = _seconds(end_sec, "end_sec")
        if not start < end <= duration + 1e-8:
            raise ValueError("start_sec and end_sec must define a range inside the source.")
        index = min(_nearest(downbeats, start), last - 1)
        return index, max(index + 1, _nearest(downbeats, end))

    power = np.asarray(energy, dtype=float)
    prefix = np.r_[0.0, np.cumsum(power)]

    def level(start, end):
        indices = np.clip(np.round(np.array([downbeats[start], downbeats[end]]) / hop).astype(int), 0, len(power))
        first, stop = indices
        return (prefix[stop] - prefix[first]) / max(1, stop - first)

    candidates = []
    for section in sections:
        if section.label.casefold() not in HOOK_LABELS:
            continue
        first, stop = _nearest(downbeats, section.start), _nearest(downbeats, section.end)
        length = bars or (16 if stop - first >= 16 else 8)
        if stop - first >= min(length, last):
            candidates.extend((i, i + min(length, last)) for i in range(first, stop - min(length, last) + 1))
    if not candidates:
        length = min(last, bars or 8)
        candidates = [(i, i + length) for i in range(last - length + 1)]
    return max(candidates, key=lambda bounds: level(*bounds))


def select_grid(*, duration, scope="hook_loop", beats=(), downbeats=(), segments=(), bpm=None,
                bpm_step=0.5, start_sec=None, end_sec=None, bars=None, beat_offset=None, energy=(), energy_hop_sec=0.01):
    """Snap a selection to 4/4 bar boundaries and preserve the original beat times."""
    duration = _seconds(duration, "duration")
    if duration <= 0 or scope not in ("full_track", "hook_loop"):
        raise ValueError("Expected audio and scope hook_loop or full_track.")
    if (start_sec is None) != (end_sec is None) or (scope == "full_track" and start_sec is not None):
        raise ValueError("start_sec and end_sec must both be provided and require hook_loop.")
    if bpm_step not in (0.5, 1) or bars not in (None, 8, 16):
        raise ValueError("bpm_step must be 0.5 or 1, and bars must be 8 or 16.")
    grid = _meter_grid(beats, downbeats, duration, bpm, beat_offset)
    sections = parse_segments(segments)
    if scope == "hook_loop":
        first, last = _hook(grid, duration, sections, start_sec, end_sec, bars, energy, energy_hop_sec)
        lo, hi = first * BEATS_PER_BAR, last * BEATS_PER_BAR
        grid = grid[lo:hi + 1]
        stop = min(duration, grid[-1])
    else:
        stop = duration
    start = grid[0]
    relative = tuple(time - start for time in grid)
    average_bpm = 60 * _beat_at(relative, stop - start) / (stop - start)
    rounded = math.floor(average_bpm / bpm_step + 0.5) * float(bpm_step)
    markers = []
    for section in sections:
        if section.end > start and section.start < stop:
            offset = max(0, section.start - start)
            nearest = _nearest(relative, offset)
            beat = float(nearest) if abs(relative[nearest] - offset) <= 0.07 else _beat_at(relative, offset)
            if beat < _beat_at(relative, stop - start):
                label = "Chorus" if section.label.casefold() in HOOK_LABELS else section.label.title()
                markers.append((label, beat))
    markers = tuple(dict.fromkeys(markers))
    if not markers:
        markers = (("Hook" if scope == "hook_loop" else "Intro", 0.0),)
    return GridLock(start, stop, relative, rounded, markers)


def trim_audio(source, destination, start_sec, end_sec, *, rate=None, check=lambda: None):
    """Sample-accurate trim. Stream rate conversion only when the export needs it."""
    import soxr

    with sf.SoundFile(source) as original:
        native = original.samplerate
        rate = native if rate is None else rate
        start = sample_frame(start_sec, native)
        stop = min(original.frames, sample_frame(end_sec, native))
        if not start < stop:
            raise ValueError("The selected audio range is empty.")
        converter = soxr.ResampleStream(native, rate, original.channels, dtype="float32", quality="HQ") if rate != native else None
        original.seek(start)
        expected = sample_frame((stop - start) / native, rate)
        with sf.SoundFile(destination, "w", samplerate=rate, channels=original.channels, subtype="FLOAT") as output:
            while original.tell() < stop:
                check()
                block = original.read(min(BLOCK_FRAMES, stop - original.tell()), dtype="float32", always_2d=True)
                if not len(block) or not np.isfinite(block).all():
                    raise ValueError(f"Truncated or non-finite WAV: {source}")
                if converter:
                    block = converter.resample_chunk(block, last=original.tell() == stop)
                output.write(block[:expected - output.tell()])
            if output.tell() != expected:
                raise ValueError("The trimmed guide does not have the requested frame count.")


def stretch_guide(cli, source, output, mapping, run):
    info = sf.info(source)
    if info.samplerate != GUIDE_RATE:
        raise ValueError("Grid Lock requires 48 kHz guide input.")
    source_frames, target_frames = WarpMap.read(mapping).frames(GUIDE_RATE, info.frames)
    if source_frames[-1] == info.frames and np.array_equal(source_frames, target_frames):
        shutil.copyfile(source, output)
    else:
        run([str(cli), "--input", str(source), "--output", str(output), "--warp-map", str(mapping)])
    rendered = sf.info(output)
    if (rendered.frames, rendered.samplerate, rendered.channels, rendered.subtype) != (
        target_frames[-1], GUIDE_RATE, info.channels, "FLOAT",
    ):
        raise ValueError("studio-stretch-cli returned an invalid guide.")


def reconcile_guides(mix_path, vocal_path, backing_path, check):
    """Reconstruct phase-incoherent estimates against the selected original mix."""
    from scipy.fft import irfft, rfft

    with sf.SoundFile(mix_path) as mix, sf.SoundFile(vocal_path, "r+") as voice, sf.SoundFile(backing_path, "r+") as backing:
        streams = (mix, voice, backing)
        if any((s.frames, s.channels, s.samplerate) != (mix.frames, mix.channels, GUIDE_RATE) for s in streams):
            raise ValueError("Source and guide stems must share the same 48 kHz timeline.")
        cross = np.zeros(mix.channels)
        original_power = np.zeros_like(cross)
        estimate_power = np.zeros_like(cross)
        for original in mix.blocks(blocksize=BLOCK_FRAMES, dtype="float32", always_2d=True):
            check()
            estimate = voice.read(len(original), dtype="float32", always_2d=True)
            estimate += backing.read(len(original), dtype="float32", always_2d=True)
            cross += np.sum(estimate * original, axis=0, dtype=np.float64)
            original_power += np.sum(original * original, axis=0, dtype=np.float64)
            estimate_power += np.sum(estimate * estimate, axis=0, dtype=np.float64)
        residual = original_power + estimate_power - 2 * cross
        incoherent = (cross < 0.95 * np.sqrt(original_power * estimate_power)) | (original_power == 0) | (estimate_power == 0)
        if not np.any(incoherent & (residual > 0.01 * original_power)):
            return

        # A sine window with 50% overlap has unit squared-window overlap.
        # Each batch has one hop of context on both sides. Retain the original
        # left context before overwriting either estimate in place.
        hop = 1024
        window = np.sin(np.pi * (np.arange(2 * hop) + 0.5) / (2 * hop)).astype("float32")
        previous = [np.zeros((hop, mix.channels), dtype="float32") for _ in streams]
        for start in range(0, mix.frames, 64 * hop):
            check()
            count = min(64 * hop, mix.frames - start)
            block_size = math.ceil(count / hop) * hop
            spectra = []
            for index, stream in enumerate(streams):
                stream.seek(start)
                data = stream.read(block_size + hop, dtype="float32", always_2d=True)
                padded = np.zeros((block_size + 2 * hop, mix.channels), dtype="float32")
                padded[:hop] = previous[index]
                padded[hop:hop + len(data)] = data
                previous[index] = padded[block_size:block_size + hop].copy()
                frames = np.lib.stride_tricks.sliding_window_view(padded, 2 * hop, axis=0)[::hop]
                spectra.append(rfft(frames * window, axis=-1))
                if index == 0:
                    original = data[:count]
            music, vocals, instrumental = spectra
            vocal_power = (np.abs(vocals) ** 2).sum(axis=1, keepdims=True)
            total = vocal_power + (np.abs(instrumental) ** 2).sum(axis=1, keepdims=True)
            # One soft mask for both channels preserves the original stereo
            # image. Unidentified bins remain in the accompaniment.
            mask = vocal_power / np.maximum(total, 1e-20)
            separated = irfft(music * mask, axis=-1) * window
            joined = separated[:-1, :, hop:] + separated[1:, :, :hop]
            vocal = joined.transpose(0, 2, 1).reshape(-1, mix.channels)[:count]
            voice.seek(start)
            voice.write(vocal)
            backing.seek(start)
            backing.write(original - vocal)


def protect_guide_levels(pairs, check):
    """Keep both stems and their summed playback within headroom using one gain."""
    peak = 0.0
    for vocal, instrumental in pairs:
        with sf.SoundFile(vocal) as voice, sf.SoundFile(instrumental) as backing:
            if (voice.frames, voice.channels) != (backing.frames, backing.channels):
                raise ValueError("Guide stems have different lengths or channel counts.")
            for block in voice.blocks(blocksize=BLOCK_FRAMES, dtype="float32", always_2d=True):
                check()
                other = backing.read(len(block), dtype="float32", always_2d=True)
                for signal in (block, other, block + other):
                    level = float(np.max(np.abs(signal)))
                    if not math.isfinite(level):
                        raise ValueError("Non-finite samples in the rendered guides.")
                    peak = max(peak, level)
    ceiling = 10 ** (-1 / 20)
    if peak <= ceiling:
        return
    gain = ceiling / peak
    for pair in pairs:
        for path in pair:
            with sf.SoundFile(path, "r+") as stream:
                while stream.tell() < stream.frames:
                    check()
                    start = stream.tell()
                    block = stream.read(BLOCK_FRAMES, dtype="float32", always_2d=True)
                    stream.seek(start)
                    stream.write(block * gain)
