"""Voicing and independent performance curves evaluated before conversion."""

import re
from dataclasses import dataclass

import numpy as np
from scipy.ndimage import maximum_filter1d, median_filter

from .audio import SAMPLE_RATE
from .pitch import F0_RATE, voiced_regions


@dataclass(frozen=True)
class ChoirPart:
    name: str
    pan: float
    gain_db: float
    formant_st: float
    cents: float
    vowel_ms: float
    consonant_ms: float
    semitones: int = 0
    degrees: int = 0


PRESETS = {
    "tight_doubles": (
        ChoirPart("unison_L", -.65, -2, -.3, 5, 10, 3),
        ChoirPart("unison_R", .65, -2, .35, 7, 12, 3),
        ChoirPart("octave_low", -.25, -9, -.6, 6, 10, 3, -12),
        ChoirPart("octave_high", .25, -11, .6, 7, 12, 3, 12),
    ),
    "wide_harmonies": (
        ChoirPart("unison_L", -.75, -4, -.3, 6, 12, 3),
        ChoirPart("unison_R", .75, -4, .4, 7, 13, 3),
        ChoirPart("third_L", -.95, -6, -.45, 9, 18, 4, degrees=-2),
        ChoirPart("third_R", .95, -6, .45, 8, 16, 4, degrees=2),
        ChoirPart("seventh", -.35, -10, .55, 10, 18, 4, degrees=6),
        ChoirPart("air_falsetto", .45, -12, .8, 12, 21, 4, 12),
    ),
    "gospel_choir": (
        ChoirPart("unison", 0, -4, -.3, 6, 12, 3),
        ChoirPart("unison_L", -.8, -7, -.45, 8, 17, 4),
        ChoirPart("unison_R", .8, -7, .35, 8, 18, 4),
        ChoirPart("octave_low", 0, -7, -.7, 8, 15, 4, -12),
        ChoirPart("third_L", -.85, -7, -.4, 10, 19, 4, degrees=-2),
        ChoirPart("third_R", .85, -7, .45, 10, 20, 4, degrees=2),
        ChoirPart("fifth", -.35, -8, .5, 9, 21, 5, degrees=4),
        ChoirPart("upper_choir", .4, -9, .7, 11, 23, 5, 12),
    ),
    "folk_cossack_choir": (
        ChoirPart("unison_L", -.75, -4, .45, 9, 20, 4),
        ChoirPart("bass_drone", 0, -3, -.65, 6, 16, 3, -12),
        ChoirPart("fifth_L", -.95, -7, .55, 10, 24, 5, 7),
        ChoirPart("descant_R", .9, -7, .8, 12, 25, 5, 12, 2),
        ChoirPart("unison_R", .75, -4, .5, 9, 22, 4),
        ChoirPart("fifth_R", .95, -7, .6, 11, 25, 5, 7),
        ChoirPart("descant_L", -.85, -8, .75, 12, 25, 5, 12),
        ChoirPart("chest_unison", 0, -5, .35, 8, 20, 4),
    ),
}


def choir_parts(preset, count=None):
    if not isinstance(preset, str) or preset not in PRESETS:
        raise ValueError("Unknown Voice Lab choir preset.")
    parts = PRESETS[preset]
    minimum = {"tight_doubles": 2, "folk_cossack_choir": 6}.get(preset, len(parts))
    count = minimum if count is None else count
    if type(count) is not int or not minimum <= count <= len(parts):
        raise ValueError(f"{preset} requires {minimum}–{len(parts)} layers.")
    return parts[:count]


NOTE_NAMES = {name: value for name, value in zip("CDEFGAB", (0, 2, 4, 5, 7, 9, 11), strict=True)}
SCALES = {
    "major": (0, 2, 4, 5, 7, 9, 11),
    "minor": (0, 2, 3, 5, 7, 8, 10),
    "harmonic minor": (0, 2, 3, 5, 7, 8, 11),
    "melodic minor": (0, 2, 3, 5, 7, 9, 11),
    "dorian": (0, 2, 3, 5, 7, 9, 10),
    "phrygian": (0, 1, 3, 5, 7, 8, 10),
    "mixolydian": (0, 2, 4, 5, 7, 9, 10),
}


def _tonic(root, accidental):
    return (NOTE_NAMES[root.upper()] + {"#": 1, "b": -1, "": 0}[accidental]) % 12


def _symbols(value):
    if not isinstance(value, str):
        raise ValueError("Musical key and chord symbols must be strings.")
    return value.strip().replace("♯", "#").replace("♭", "b")


def parse_key(key, scale=None):
    match = re.fullmatch(r"([A-Ga-g])([#b]?)(?:\s+([A-Za-z ]+))?", _symbols(key))
    if not match:
        raise ValueError("Use a Beat Finder key such as 'F# minor'.")
    root, accidental, embedded_scale = match.groups()
    mode = _symbols(scale if scale is not None else embedded_scale or "major").lower()
    if mode == "natural minor":
        mode = "minor"
    if mode not in SCALES:
        raise ValueError("Unsupported scale for choir harmonization.")
    return tuple(_tonic(root, accidental) + interval for interval in SCALES[mode])


@dataclass(frozen=True)
class Chord:
    start_sec: float
    tones: tuple[int, ...]


def parse_chords(chords):
    if not isinstance(chords, list):
        raise ValueError("chords must be a list of start_sec/chord objects.")
    result = []
    previous = -1.0
    for item in chords:
        if not isinstance(item, dict) or set(item) != {"start_sec", "chord"}:
            raise ValueError("A chord requires start_sec and chord.")
        time = item["start_sec"]
        if type(time) not in (float, int) or not np.isfinite(time) or time < 0 or time <= previous:
            raise ValueError("Chord start times must be nonnegative and strictly increasing.")
        label = _symbols(item["chord"])
        match = re.fullmatch(r"([A-Ga-g])([#b]?)(maj7|m7b5|mMaj7|m7|m|7|dim7|dim|aug|sus2|sus4)?(?:/[A-Ga-g][#b]?)?", label)
        if not match:
            raise ValueError(f"Unsupported chord symbol: {label}")
        root, accidental, quality = match.groups()
        intervals = {
            None: (0, 4, 7), "maj7": (0, 4, 7, 11), "7": (0, 4, 7, 10),
            "m": (0, 3, 7), "m7": (0, 3, 7, 10), "mMaj7": (0, 3, 7, 11),
            "dim": (0, 3, 6), "dim7": (0, 3, 6, 9), "m7b5": (0, 3, 6, 10),
            "aug": (0, 4, 8), "sus2": (0, 2, 7), "sus4": (0, 5, 7),
        }[quality]
        result.append(Chord(time, tuple(_tonic(root, accidental) + i for i in intervals)))
        previous = time
    return tuple(result)


def perlin(times, rate, rng):
    coordinate = times * rate
    index = coordinate.astype(int)
    offset = (coordinate - index).astype(np.float32)
    gradients = rng.uniform(-1, 1, int(index[-1]) + 2).astype(np.float32)
    smooth = offset**3 * (offset * (6 * offset - 15) + 10)
    return 2 * ((1 - smooth) * gradients[index] * offset + smooth * gradients[index + 1] * (offset - 1))


def _note_lattice(classes):
    return np.ravel(np.arange(-4, 19)[:, None] * 12 + np.array(classes))


def _nearest(notes, values):
    upper = np.searchsorted(notes, values).clip(1, len(notes) - 1)
    lower = upper - 1
    return np.where(np.abs(notes[lower] - values) <= np.abs(notes[upper] - values), lower, upper)


def layer_f0(f0, sweetspot, part, key, chords, *, seed):
    output = np.zeros_like(f0, dtype=np.float32)
    if not f0.size:
        return output
    rng = np.random.default_rng(seed)
    times = np.arange(len(f0), dtype=np.float32) / F0_RATE
    noise = part.cents * perlin(times, rng.uniform(.7, 1.25), rng)
    vibrato = .38 * part.cents * np.sin(2 * np.pi * rng.uniform(4.4, 5.8) * times + rng.uniform(0, 2 * np.pi))
    intervals = np.full(len(f0), part.semitones, dtype=np.float32)
    if part.degrees:
        if key is None:
            raise ValueError("Key/scale is required for diatonic choir parts.")
        notes = _note_lattice(key)
        for start, end in voiced_regions(f0):
            midi = median_filter(69 + 12 * np.log2(f0[start:end] / 440), size=7, mode="nearest")
            degree = _nearest(notes, midi)
            fundamental = notes[degree]
            harmony = notes[(degree + part.degrees).clip(0, len(notes) - 1)]
            for index, chord in enumerate(chords):
                chord_start = max(start, int(np.ceil(chord.start_sec * F0_RATE)))
                chord_end = end if index == len(chords) - 1 else min(end, int(np.ceil(chords[index + 1].start_sec * F0_RATE)))
                if chord_start >= chord_end or (abs(part.degrees) == 6 and len(chord.tones) < 4):
                    continue
                segment = slice(chord_start - start, chord_end - start)
                chord_notes = _note_lattice(chord.tones)
                harmony[segment] = chord_notes[_nearest(chord_notes, harmony[segment])]
            intervals[start:end] += harmony - fundamental
    for start, end in voiced_regions(f0):
        distance = np.arange(end - start, dtype=np.float32)
        sustain = np.minimum(distance, distance[::-1])
        vibrato_fade = np.clip((sustain - 3) / 12, 0, 1)
        segment = slice(start, end)
        drift = (noise[segment] + vibrato[segment] * vibrato_fade) / 100
        output[segment] = f0[segment] * np.exp2((sweetspot[segment] + intervals[segment] + drift) / 12)
    return output


def articulation(audio, f0):
    hop = SAMPLE_RATE // F0_RATE
    blocks = np.pad(audio, (0, -len(audio) % hop)).reshape(-1, hop)
    rms = np.sqrt(np.mean(blocks * blocks, axis=1))
    previous = np.r_[0, rms[:-1]]
    active = rms > max(.0008, float(rms.max()) * .025)
    onset = active & (rms > 1.9 * np.maximum(previous, .0008))
    onset = maximum_filter1d(onset, size=3)
    return np.where((f0 > 0) & ~onset, "vowel", np.where(active, "consonant", "breath"))
