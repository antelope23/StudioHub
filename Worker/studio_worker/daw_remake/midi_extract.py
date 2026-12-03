"""Convert transcriptions into clean parts and write synchronized DAW MIDI."""

import math
import re
from bisect import bisect_left
from collections import Counter
from dataclasses import dataclass

import mido
import numpy as np
import soundfile as sf

from ..drum_to_midi import GRID_TICKS, TICKS_PER_BEAT, _hits


DRUMS = {"kick_midi": "kick", "snare_midi": "snare", "hihat_midi": "hihat", "perc_midi": "perc"}
PARTS = {
    "bass_808": ("808_Bass", "808 Bass", 0),
    "chords": ("Chords", "Chords", 1),
    "melody": ("Top_Melody", "Top Melody", 2),
    "kick_midi": ("Kick", "Kick", 9),
    "snare_midi": ("Snare", "Snare", 9),
    "hihat_midi": ("HiHat", "Hi-Hat", 9),
    "perc_midi": ("Perc", "Perc", 9),
}
PITCH_CLASSES = ("C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B")
SCALES = {"major": (0, 2, 4, 5, 7, 9, 11), "minor": (0, 2, 3, 5, 7, 8, 10)}
KEY_PROFILES = {
    "major": (6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88),
    "minor": (6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17),
}
TRIADS = {(0, 4, 7): "", (0, 3, 7): "m", (0, 3, 6): "dim", (0, 4, 8): "aug",
          (0, 2, 7): "sus2", (0, 5, 7): "sus4"}


@dataclass(frozen=True)
class TimedNote:
    start: float
    end: float
    pitch: int
    velocity: int


@dataclass(frozen=True)
class BeatNote:
    start: float
    end: float
    pitch: int
    velocity: int


def pitch_label(pitch):
    return f"{PITCH_CLASSES[pitch % 12]}{pitch // 12 - 1}"


def pitch_hz(pitch):
    return 440 * 2 ** ((pitch - 69) / 12)


def note_hint(pitch, frequency=None):
    hz = pitch_hz(pitch) if frequency is None else frequency
    return f"{pitch_label(pitch)} · {round(hz)} Hz"


def parse_key(key):
    if not isinstance(key, str):
        raise ValueError("key must name a major or minor key.")
    match = re.fullmatch(r"([A-Ga-g])([#b♯♭]?)\s*(major|minor|maj|min|m|M)?", key.strip())
    if not match:
        raise ValueError("key must name a major or minor key, for example G# minor.")
    tonic = PITCH_CLASSES.index(match[1].upper()) + {"#": 1, "♯": 1, "b": -1, "♭": -1, "": 0}[match[2]]
    return tonic % 12, "minor" if match[3] in ("m", "min", "minor") else "major"


def key_label(key):
    tonic, mode = parse_key(key)
    return f"{PITCH_CLASSES[tonic]} {mode}"


def key_from_notes(bass, other):
    histogram = np.zeros(12)
    roots = np.zeros(12)
    for notes, target, min_length in ((bass, roots, 0.07), (other, histogram, 0.08)):
        for note in notes:
            weight = min(2, note.end - note.start) * note.velocity / 127
            if note.end - note.start + 1e-8 >= min_length:
                target[note.pitch % 12] += weight
    if not (histogram.any() or roots.any()):
        return "Unknown"
    if roots.any():
        roots /= roots.sum()
        histogram += roots * max(1.0, histogram.sum() * 0.45)
    histogram /= histogram.sum()
    tonic, mode = max(
        ((tonic, mode) for mode in KEY_PROFILES for tonic in range(12)),
        key=lambda key: float(histogram @ np.roll(KEY_PROFILES[key[1]], key[0])) + 0.55 * roots[key[0]],
    )
    return f"{PITCH_CLASSES[tonic]} {mode}"


def _scale(key):
    if key == "Unknown":
        return set(range(12))
    tonic, mode = parse_key(key)
    return {(tonic + interval) % 12 for interval in SCALES[mode]}


def _quantize(beat, step):
    return math.floor(beat / step + 0.5) * step


def _merge_weak_octaves(notes, grid):
    """Join a sustained pitch briefly fragmented by a weaker octave estimate."""
    result = []
    for following in notes:
        if len(result) >= 2:
            before, spike = result[-2:]
            duration = grid.seconds_at(spike.end) - grid.seconds_at(spike.start)
            if (following.pitch == before.pitch and abs(spike.pitch - before.pitch) == 12
                    and duration <= 0.160 and spike.velocity <= 0.8 * min(before.velocity, following.velocity)
                    and abs(before.end - spike.start) < 1e-6 and abs(spike.end - following.start) < 1e-6
                    and min(before.end - before.start, following.end - following.start) > spike.end - spike.start):
                result[-2:] = [BeatNote(before.start, following.end, before.pitch,
                                        max(before.velocity, following.velocity))]
                continue
        result.append(following)
    return result


def bass_part(notes, grid, key):
    scale = _scale(key)
    pitched = []
    end = grid.beats_count
    for note in sorted(notes, key=lambda n: n.start):
        if min(note.end, grid.duration) - max(note.start, 0) + 1e-8 < 0.07:
            continue
        pitch = min((midi for midi in range(max(0, note.pitch - 2), min(127, note.pitch + 2) + 1)
                     if midi % 12 in scale), key=lambda midi: abs(midi - note.pitch))
        start = _quantize(grid.beat_at(max(0, note.start)), 0.25)
        stop = min(end, max(start + 0.25, _quantize(grid.beat_at(note.end), 0.25)))
        if stop > start and grid.seconds_at(stop) - grid.seconds_at(start) >= 0.025:
            pitched.append(BeatNote(start, stop, pitch, note.velocity))
    # A bass patch should never receive two simultaneous notes after rounding.
    parts = []
    for note in pitched:
        if parts and note.start < parts[-1].end:
            before = parts.pop()
            if note.start > before.start:
                parts.append(BeatNote(before.start, note.start, before.pitch, before.velocity))
            elif note.velocity < before.velocity:
                parts.append(before)
                continue
        parts.append(note)
    parts = _merge_weak_octaves(parts, grid)
    weight = Counter()
    for note in parts:
        weight[note.pitch] += (note.end - note.start) * note.velocity
    root = note_hint(weight.most_common(1)[0][0]) if weight else ""
    return parts, root


def _chord(active, start, stop, tonic):
    weight = {}
    for note in active:
        overlap = min(stop, note.end) - max(start, note.start)
        if overlap >= 0.58 * (stop - start):
            score = overlap * (0.6 + note.velocity / 318)
            if note.pitch not in weight or score > weight[note.pitch][0]:
                weight[note.pitch] = score, note.velocity
    return _match_chord(weight, stop - start, tonic)


def _match_chord(weight, duration, tonic):
    pitches = sorted(weight)
    if len(pitches) < 3:
        return None

    # A higher sustained note can belong to the melody. Prefer the lowest actual
    # voicing that accounts for three strongly supported pitch classes.
    by_class = {}
    for pitch in pitches:
        by_class.setdefault(pitch % 12, pitch)
    candidates = []
    for root in by_class:
        for intervals, suffix in TRIADS.items():
            classes = {(root + interval) % 12 for interval in intervals}
            if classes <= by_class.keys():
                voicing = tuple(sorted(by_class[pitch] for pitch in classes))
                score = sum(weight[p][0] for p in voicing) / duration
                score += 0.16 * (root == voicing[0] % 12) + 0.09 * (root == tonic)
                score -= 0.015 * sum(pitches.index(p) for p in voicing)
                score -= 0.12 * (suffix.startswith("sus") or suffix == "aug")
                candidates.append((score, PITCH_CLASSES[root] + suffix, voicing))
    if not candidates:
        return None
    _, symbol, voicing = max(candidates)
    return symbol, voicing, round(np.mean([weight[p][1] for p in voicing]))


def _arpeggio(active, start, stop, tonic):
    """Recognize a repeated broken triad when its notes do not overlap."""
    weights = {}
    attacks = set()
    for note in active:
        overlap = min(stop, note.end) - max(start, note.start)
        if overlap <= 0:
            continue
        attacks.add(max(start, note.start))
        total, velocity = weights.get(note.pitch, (0.0, 0))
        weights[note.pitch] = (total + overlap * note.velocity / 127, max(velocity, note.velocity))
    if len(attacks) < 4:
        return None
    classes = Counter()
    for pitch, (weight, _) in weights.items():
        classes[pitch % 12] += weight
    total = sum(classes.values())
    supported = {pc for pc, weight in classes.items() if weight >= total * 0.12}
    if len(supported) != 3 or sum(classes[pc] for pc in supported) < 0.85 * total:
        return None
    voicing = {}
    for pc in supported:
        strongest = max((pitch for pitch in weights if pitch % 12 == pc), key=lambda pitch: weights[pitch])
        voicing[strongest] = weights[strongest]
    return _match_chord(voicing, stop - start, tonic)


def _melody_cell(active, start, stop, exclude, melody):
    lines = [n for n in active if n.pitch not in exclude]
    borders = sorted({start, stop} | {t for n in lines for t in (n.start, n.end) if start < t < stop})
    for left, right in zip(borders, borders[1:]):
        top = max((n for n in lines if n.start < right and n.end > left),
                  key=lambda n: (n.pitch, n.velocity), default=None)
        if top is None:
            continue
        if melody and melody[-1].pitch == top.pitch and abs(melody[-1].end - left) < 1e-8:
            previous = melody.pop()
            melody.append(BeatNote(previous.start, right, top.pitch, max(previous.velocity, top.velocity)))
        else:
            melody.append(BeatNote(left, right, top.pitch, top.velocity))


def _melodic_line(notes, grid):
    """Choose a continuous sequence of measured pitches across detector gaps."""
    if not notes:
        return []
    starts = [grid.seconds_at(n.start) for n in notes]
    ends = [grid.seconds_at(n.end) for n in notes]
    scores, parents = [], []
    first_recent, best_earlier = 0, -1
    for i, note in enumerate(notes):
        # A rest of a second permits an independent phrase in any register.
        while first_recent < i and ends[first_recent] <= starts[i] - 1.0:
            if best_earlier < 0 or scores[first_recent] > scores[best_earlier]:
                best_earlier = first_recent
            first_recent += 1
        parent = best_earlier
        score = 0.0 if parent < 0 else scores[parent]
        for j in range(first_recent, i):
            leap = max(0, abs(note.pitch - notes[j].pitch) - 7)
            gap = max(0, starts[i] - ends[j])
            candidate = scores[j] - leap * 0.035 * (1.0 - gap)
            if candidate > score:
                parent, score = j, candidate
        # A sustained note or series of confident notes supports a genuine
        # register change. An isolated, weak harmonic rarely pays for two jumps.
        support = min(1.0, ends[i] - starts[i]) * (0.5 + note.velocity / 127)
        scores.append(score + support)
        parents.append(parent)
    index = max(range(len(notes)), key=scores.__getitem__)
    line = []
    while index >= 0:
        line.append(notes[index])
        index = parents[index]
    return line[::-1]


def _bass_dyad(low_notes, upper_notes, start, stop):
    # A bass root and one clearly overlapping upper tone establish an
    # interval, but cannot justify filling in an absent third or fifth.
    symbols = {3: "m(no5)", 4: "(no5)", 7: "5"}
    evidence = {}
    for low in low_notes:
        for high in upper_notes:
            interval = (high.pitch - low.pitch) % 12
            overlap = min(stop, low.end, high.end) - max(start, low.start, high.start)
            if interval in symbols and overlap >= 0.30 * (stop - start):
                notes = (low.pitch, high.pitch)
                result = (overlap, PITCH_CLASSES[low.pitch % 12] + symbols[interval], notes,
                          round((low.velocity + high.velocity) / 2))
                if notes not in evidence or overlap > evidence[notes][0]:
                    evidence[notes] = result
    ranked = sorted(evidence.values(), reverse=True)
    if not ranked or len(ranked) > 1 and ranked[0][0] < 1.25 * ranked[1][0]:
        return None
    return ranked[0][1:]


def harmonic_parts(notes, grid, key, *, bass=()):
    scale = _scale(key)
    tonic = None if key == "Unknown" else parse_key(key)[0]
    cleaned = sorted(
        (BeatNote(grid.beat_at(n.start), grid.beat_at(n.end), n.pitch, n.velocity)
         for n in notes if n.pitch >= 43 and n.pitch % 12 in scale
         and min(n.end, grid.duration) - max(n.start, 0) + 1e-8 >= 0.08),
        key=lambda n: n.start,
    )
    blocks = []
    melody = []
    active = []
    index = 0
    roots = sorted((BeatNote(grid.beat_at(n.start), grid.beat_at(n.end), n.pitch, n.velocity)
                    for n in bass if n.pitch < 45 and n.end - n.start >= 0.12), key=lambda n: n.start)
    bass_index = 0
    active_roots = []
    end = grid.beats_count
    for beat in range(math.ceil(end - 1e-8)):
        stop = min(beat + 1, end)
        active = [n for n in active if n.end > beat]
        if beat % 4 == 0:
            bar_end = min(beat + 4, end)
            last = bisect_left(cleaned, bar_end, lo=index, key=lambda n: n.start)
            arpeggio = _arpeggio(active + cleaned[index:last], beat, bar_end, tonic)
            chord_classes = {p % 12 for p in arpeggio[1]} if arpeggio else set()
        while index < len(cleaned) and cleaned[index].start < stop:
            active.append(cleaned[index])
            index += 1
        active_roots = [n for n in active_roots if n.end > beat]
        while bass_index < len(roots) and roots[bass_index].start < stop:
            active_roots.append(roots[bass_index])
            bass_index += 1
        found = _chord(active, beat, stop, tonic)
        exclude = found[1] if found else ()
        if found is None and arpeggio and any(n.pitch % 12 in chord_classes for n in active):
            found = arpeggio
        if found is None and active_roots:
            found = _bass_dyad(active_roots, active, beat, stop)
        if grid.seconds_at(stop) - grid.seconds_at(beat) < 0.08:
            found = None
        if found is not None:
            symbol, voicing, velocity = found
            if beat % 4 and blocks and blocks[-1][1] == beat and blocks[-1][2:4] == (symbol, voicing):
                previous = blocks.pop()
                blocks.append((previous[0], stop, symbol, voicing, max(velocity, previous[4])))
            else:
                blocks.append((beat, stop, symbol, voicing, velocity))
        _melody_cell(active, beat, stop, exclude, melody)

    chords = [BeatNote(start, stop, pitch, velocity) for start, stop, _, voicing, velocity in blocks
              for pitch in voicing]
    progression = [{"bar": start // 4 + 1, "beat": start % 4 + 1, "chord": symbol,
                    "duration_beats": float(stop - start)}
                   for start, stop, symbol, _, _ in blocks]
    melody = [note for note in melody if grid.seconds_at(note.end) - grid.seconds_at(note.start) + 1e-8 >= 0.08]
    return chords, _melodic_line(_merge_weak_octaves(melody, grid), grid), progression


def _kick_attacks(path, events):
    # A kick tail can beat against a leaking 808. The short onset detector
    # sees individual ripples; compare energy over several sub-bass cycles.
    accepted = []
    with sf.SoundFile(path) as audio:
        width = max(1, round(0.045 * audio.samplerate))
        click = max(1, round(0.008 * audio.samplerate))
        for event in events:
            frame = round(event[0] * audio.samplerate)
            begin = max(0, frame - width)
            audio.seek(begin)
            data = audio.read(frame - begin + width, dtype="float32", always_2d=True)
            power = np.mean(data ** 2, axis=1)
            before, after = power[:frame - begin], power[frame - begin:]
            if len(after) < click:
                continue
            if (len(before) < click or after.mean() >= 2.0 * before.mean()
                    or after[:click].mean() >= 8.0 * before[-click:].mean()):
                accepted.append(event)
    return accepted


def drum_hits(stems, *, percussion=None):
    hits = {stem: _hits(stem, stems[stem]) for stem in ("kick", "snare", "hihat")}
    hits["perc"] = _hits("perc", stems["perc"]) if percussion is None else percussion
    # Gate bleed before MIDI velocity normalization. Use a separate relative
    # threshold for each GM note so a strong tom cannot silence a quieter ride.
    for stem, events in hits.items():
        peaks = {}
        for _, note, rms in events:
            peaks[note] = max(peaks.get(note, 0), rms)
        hits[stem] = [hit for hit in events if hit[2] >= max(0.006, 0.08 * peaks[hit[1]])]
    hits["kick"] = _kick_attacks(stems["kick"], hits["kick"])
    return hits


def drum_parts(hits, grid):
    parts = {}
    step = GRID_TICKS / TICKS_PER_BEAT
    for role, stem in DRUMS.items():
        events = hits[stem]
        max_rms = max((rms for _, _, rms in events), default=1.0)
        velocities = {}
        for sec, note, rms in events:
            beat = _quantize(grid.beat_at(sec), step)
            if beat >= grid.beats_count:
                continue
            velocity = max(1, min(127, round(127 * math.sqrt(rms / max_rms))))
            velocities[beat, note] = max(velocity, velocities.get((beat, note), 0))
        parts[role] = []
        next_attack = {}
        for (beat, note), velocity in sorted(velocities.items(), reverse=True):
            if grid.duration - grid.seconds_at(beat) < 0.025:
                continue
            # Keep fine onset quantization for rolls, with a usable pad gate
            # up to a 32nd note. Release before retriggering the same GM note.
            stop = min(beat + 0.125, next_attack.get(note, grid.beats_count))
            parts[role].append(BeatNote(beat, stop, note, velocity))
            next_attack[note] = beat
        parts[role].reverse()
    return parts


def _tick(beat):
    return round(beat * TICKS_PER_BEAT)


def _track(midi, name, notes, channel, grid):
    track = midi.add_track(name)
    events = []
    end = _tick(grid.beats_count)
    for note in notes:
        start = min(end, _tick(note.start))
        stop = min(end, max(start + 1, _tick(note.end)))
        if stop > start:
            events += [(start, True, note.pitch, note.velocity), (stop, False, note.pitch, 0)]
    previous = 0
    for tick, attack, pitch, velocity in sorted(events):
        track.append(mido.Message("note_on" if attack else "note_off", channel=channel, note=pitch,
                                  velocity=velocity, time=tick - previous))
        previous = tick
    track.append(mido.MetaMessage("end_of_track", time=end - previous))
    return track


def _master(path, grid, parts, *, constant):
    midi = mido.MidiFile(type=1, ticks_per_beat=TICKS_PER_BEAT)
    conductor = midi.add_track("Tempo Map")
    conductor.append(mido.MetaMessage("time_signature", numerator=4, denominator=4))
    tempos = []
    if constant:
        tempos.append((0, mido.MetaMessage("set_tempo", tempo=mido.bpm2tempo(grid.bpm))))
    else:
        previous_tempo = None
        for beat, (first, last) in enumerate(zip(grid.beat_times, grid.beat_times[1:])):
            # Round absolute times before differencing so quantization does not accumulate.
            tempo = round(last * 1_000_000) - round(first * 1_000_000)
            if tempo != previous_tempo and beat < grid.beats_count:
                tempos.append((_tick(beat), mido.MetaMessage("set_tempo", tempo=tempo)))
            previous_tempo = tempo
    markers = [(_tick(beat), mido.MetaMessage("marker", text=label.encode("latin-1", "replace").decode("latin-1")))
               for label, beat in grid.markers]
    previous = 0
    for tick, event in sorted(tempos + markers, key=lambda pair: pair[0]):
        event.time = tick - previous
        conductor.append(event)
        previous = tick
    conductor.append(mido.MetaMessage("end_of_track", time=_tick(grid.beats_count) - previous))
    for role, (_, name, channel) in PARTS.items():
        if role == "perc_midi":
            continue
        # FL's multi-channel import groups events by MIDI channel.
        if constant:
            channel = {"snare_midi": 3, "hihat_midi": 4}.get(role, channel)
        if role == "hihat_midi":
            _track(midi, "Hi-Hat / Perc", [*parts[role], *parts["perc_midi"]], channel, grid)
        else:
            _track(midi, name, parts[role], channel, grid)
    midi.save(path)


def write_midi(directory, grid, key, parts):
    key_tag = "Unknown"
    if key != key_tag:
        tonic, mode = parse_key(key)
        key_tag = PITCH_CLASSES[tonic] + ("m" if mode == "minor" else "")
    tag = f"{grid.bpm:g}bpm_{key_tag}"
    exports = {"all_midi": directory / f"Master_ALL_{tag}.mid", "fl_all_midi": directory / f"Master_FL_{tag}.mid"}
    _master(exports["all_midi"], grid, parts, constant=False)
    _master(exports["fl_all_midi"], grid, parts, constant=True)
    for role, (filename, name, channel) in PARTS.items():
        # A part can be dragged into either established project grid without tempo changes.
        midi = mido.MidiFile(type=0, ticks_per_beat=TICKS_PER_BEAT)
        _track(midi, name, parts[role], channel, grid)
        exports[role] = directory / f"{filename}.mid"
        midi.save(exports[role])
    return exports
