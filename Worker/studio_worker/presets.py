"""Stem Studio pipelines and their published audio files."""

from .audio import combine


PRESETS = {
    "fast-preview": "Fast Preview",
    "clean-instrumental": "Clean Instrumental",
    "studio-instrumental": "Studio Instrumental",
    "clean-acapella": "Clean Acapella",
    "full-beat-6-stem": "Full Beat 6-Stem",
    "pro-beat-drum-kit-10-stem": "Pro Beat + Drum Kit 10-Stem",
    "drum-to-midi-only": "Drum-to-MIDI Only",
}
SIX_STEMS = ("bass", "drums", "guitar", "piano", "vocals", "other")
VOCAL_MODELS = (("hyperace-v2-voc", ("vocals",)), ("viperx-1297", ("vocals",)))
INSTRUMENTAL_MODELS = (("hyperace-v2-inst", ("instrument",)), ("becruily-deux", ("instrumental",)))
INSTRUMENTAL_PRESETS = {"clean-instrumental", "studio-instrumental"}
PHASE_FIX_PRESETS = INSTRUMENTAL_PRESETS | {"clean-acapella", "pro-beat-drum-kit-10-stem"}


def average(paths, destination):
    if len(paths) == 1:
        return paths[0].rename(destination)
    return combine([(path, 1 / len(paths)) for path in paths], destination)


def render_preset(preset, render, mix, output, sw, *, keep, include_instrumental, source_is_drums, phase_fix):
    """Return the published stems and the drum track for any downstream work."""
    if preset in ("fast-preview", "full-beat-6-stem"):
        tracks, = render.predict("full_mix", (0.15, 0.99), mix, ((sw, SIX_STEMS),))
        return {stem: track.rename(output / track.name) for stem, track in tracks.items()}, None

    if phase_fix and preset in INSTRUMENTAL_PRESETS:
        fixed = render.phase_fix("instrumental", (0.15, 0.96), mix, INSTRUMENTAL_MODELS,
                                 output / "instrumental.wav")
        return {"instrumental": fixed}, None

    if preset == "clean-instrumental":
        tracks, = render.predict("vocals", (0.15, 0.96), mix, (("becruily-deux", ("vocals",)),))
        instrumental = combine([(mix, 1), (tracks["vocals"], -1)], output / "instrumental.wav")
        return {"instrumental": instrumental}, None

    if preset == "studio-instrumental":
        hyperace, becruily, scnet = render.predict("instrumental", (0.15, 0.96), mix, (
            *INSTRUMENTAL_MODELS, ("scnet-xl-ihf", ("vocals",)),
        ))
        # The four-stem SCNet has no instrumental head. Fold its estimate into
        # the average as (mix - vocals) on the same sample grid.
        instrumental = combine([
            (hyperace["instrument"], 1 / 3), (becruily["instrumental"], 1 / 3),
            (mix, 1 / 3), (scnet["vocals"], -1 / 3),
        ], output / "instrumental.wav")
        return {"instrumental": instrumental}, None

    if preset == "drum-to-midi-only":
        if source_is_drums:
            return {}, mix
        tracks, = render.predict("drums", (0.15, 0.56), mix, ((sw, ("drums",)),))
        return {}, tracks["drums"]

    acapella = preset == "clean-acapella"
    vocal_span = (0.15, 0.96 if acapella else 0.40)
    if phase_fix:
        vocals = render.phase_fix("vocals", vocal_span, mix, VOCAL_MODELS, output / "vocals.wav")
    else:
        tracks = render.predict("vocals", vocal_span, mix, VOCAL_MODELS)
        vocals = average([run["vocals"] for run in tracks], output / "vocals.wav")
    stems = {"vocals": vocals}
    if acapella:
        if include_instrumental:
            stems["instrumental"] = combine([(mix, 1), (vocals, -1)], output / "instrumental.wav")
        return stems, None

    vocal_free = combine([(mix, 1), (vocals, -1)], (output if keep else render.scratch) / "vocal_free.wav")
    instruments = ("bass", "guitar", "piano")
    sw_tracks, scnet = render.predict("drums", (0.40, 0.76), vocal_free, (
        (sw, ("drums", *instruments)), ("scnet-xl-ihf", ("drums",)),
    ))
    drums = average([sw_tracks["drums"], scnet["drums"]], render.scratch / "drums.wav")
    stems.update({stem: sw_tracks[stem].rename(output / f"{stem}.wav") for stem in instruments})
    backing = [(vocal_free, 1), (drums, -1)]
    if keep:
        stems["vocal_free"] = vocal_free
        stems["drum_free"] = combine(backing, output / "drum_free.wav")
        backing = [(stems["drum_free"], 1)]
    stems["other"] = combine(backing + [(stems[stem], -1) for stem in instruments], output / "other.wav")
    return stems, drums


def publish_drum_kit(tracks, directory):
    # The MDX23C fallback separates ride and crash. Keep the distinction for
    # MIDI detection while publishing the same five audio parts as the drop-in.
    tracks = dict(tracks)
    if "cymbals" not in tracks and {"ride", "crash"} <= tracks.keys():
        tracks["cymbals"] = combine([(tracks.pop(stem), 1) for stem in ("ride", "crash")], directory / "cymbals.wav")
    if len(tracks) != 5:
        raise ValueError(f"The 10-stem preset needs five DrumSep parts, but the model returned {len(tracks)}.")
    return {stem: path if path.parent == directory else path.rename(directory / path.name)
            for stem, path in tracks.items()}
