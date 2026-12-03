"""Orchestrate one remake job from source bytes to atomically published exports."""

import json
import os
import shutil
import sys
import tempfile
from contextlib import nullcontext, suppress
from pathlib import Path
from time import monotonic, sleep
from uuid import uuid4

import soundfile as sf

from ..audio import SAMPLE_RATE, combine
from ..drum_to_midi import _hits
from ..models import Artifact, ModelCatalog
from ..vocal_align.runtime import stage_memory
from ..storage import SSD
from ..suno_rescue.macos import supervise
from ..vocal_align.warp import sample_frame
from .beat_analysis import reconcile_pulses, refine_attack, short_accelerations
from .grid_lock import (
    GUIDE_RATE, parse_segments, protect_guide_levels, reconcile_guides, select_grid, stretch_guide, trim_audio,
)
from .midi_extract import (
    PARTS, TimedNote, bass_part, drum_hits, drum_parts, harmonic_parts, key_from_notes, key_label, write_midi,
)
from .oneshots import extract_oneshots
from .runtime import RemakeError, StageRunner, daw_input_active
from .stem_cache import StemCache, source_digest
from .transcription import recover_bass


CATALOG = Path(__file__).resolve().parents[2] / "presets/models_daw_remake.json"
_CONTEXT_FRAMES = round(0.35 * SAMPLE_RATE)
_PERCUSSION_HITS = "perc_hits.json"
_PROGRESS = {"decode": 0.03, "roformer": 0.26, "convert": 0.32, "drumsep": 0.48,
             "beat_grid": 0.13, "harmonix": 0.51, "swiftf0": 0.62, "basic_pitch": 0.72,
             "export": 0.80, "stretch": 0.88}


def _options(options):
    if options is None:
        options = {}
    if not isinstance(options, dict):
        raise ValueError("DAW Remake options must be a JSON object.")
    meta = options.get("beat_finder") or {}
    if not isinstance(meta, dict):
        raise ValueError("beat_finder must contain a Beat Finder analysis object.")
    structure, audio = meta.get("structure", meta), meta.get("audio", {})
    if not isinstance(structure, dict) or not isinstance(audio, dict):
        raise ValueError("Beat Finder structure and audio analysis must be objects.")
    values = {k: options.get(k, structure.get(k)) for k in ("bpm", "beats", "downbeats", "segments")}
    for label in ("beats", "downbeats", "segments"):
        if values[label] is None:
            values[label] = []
        if not isinstance(values[label], (list, tuple)):
            raise ValueError(f"{label} must be an array.")
    segments = parse_segments(values["segments"])
    use_chorus = options.get("use_chorus_range", False)
    if type(use_chorus) is not bool:
        raise ValueError("use_chorus_range must be a boolean.")
    values["chorus_range"] = None
    if use_chorus:
        values["chorus_range"] = next((segment for segment in segments if segment.label.casefold() == "chorus"), None)
    key = options.get("key", audio.get("musicalKey", meta.get("musicalKey")))
    values["key"] = key_label(key) if key is not None else None
    values["scope"] = options.get("scope", "hook_loop")
    if values["scope"] not in ("hook_loop", "full_track"):
        raise ValueError("scope must be hook_loop or full_track.")
    values["title"] = options.get("track_title")
    if values["title"] is not None and (not isinstance(values["title"], str) or not values["title"].strip()):
        raise ValueError("track_title must be a nonempty string.")
    values.update({k: options.get(k) for k in ("start_sec", "end_sec", "bars", "beat_offset")})
    values["bpm_step"] = options.get("bpm_step", 0.5)
    return values


def _model_identity(model, check):
    identity = {"id": model.id, "backend": model.backend, "architecture": model.architecture}
    for name in ("weights", "config"):
        asset = getattr(model, name)
        identity[name] = asset.sha256 if isinstance(asset, Artifact) else source_digest(asset, check)
    return identity


def _predict(runner, catalog, spec, stage, resolved, source, output):
    output.mkdir()
    model = catalog.materialize(resolved)
    if model.converted is not None and not model.converted.is_file():
        converted = output / "converted.safetensors"
        runner.stage("convert", {"weights": str(model.weights), "config": str(model.config),
                                "architecture": model.model.architecture, "output": str(converted)}, output)
        converted.replace(runner.ssd.path(model.converted))
    window = spec["mdx23c_max_window_frames"] if model.model.architecture == "mdx23c" else spec["roformer_max_window_frames"]
    runner.stage(stage, {"id": model.model.id, "architecture": model.model.architecture,
                         "backend": model.model.backend, "weights": str(model.inference_weights),
                         "config": str(model.config), "input": str(source), "output": str(output),
                         "stems": None, "max_frames": window,
                         "materialize_mdx_blocks": spec["mdx23c_materialize_blocks"]}, output)
    return {path.stem: path for path in output.glob("*.wav")}


def separate_stems(runner, catalog, spec, source, output):
    """Reuse the legacy model catalog, inference windows and DrumSep drop-in policy."""
    with tempfile.TemporaryDirectory(prefix="demix-", dir=output.parent) as scratch:
        scratch = Path(scratch)
        music = _predict(runner, catalog, spec, "roformer", spec["model"], source, scratch / "music")
        drumkit = _predict(runner, catalog, spec, "drumsep", spec["drum_model"], music["drums"], scratch / "kit")
        for stem in ("vocals", "bass", "drums"):
            music[stem].rename(output / f"{stem}.wav")
        backing = [(music[name], 1) for name in ("guitar", "piano", "other") if name in music]
        if not backing:
            raise ValueError("RoFormer did not produce the harmonic stem.")
        combine(backing, output / "other.wav")

        for drum, aliases in {"kick": ("kick", "bass_drum"), "snare": ("snare", "snare_drum"),
                              "hihat": ("hh", "hihat", "hi_hat", "hi_hats", "closed_hh", "closed_hi_hat")}.items():
            parts = [(drumkit.pop(alias), 1) for alias in aliases if alias in drumkit]
            if not parts:
                raise ValueError(f"DrumSep did not produce {drum}.")
            if len(parts) == 1:
                parts[0][0].rename(output / f"{drum}.wav")
            else:
                combine(parts, output / f"{drum}.wav")
        if not drumkit:
            raise ValueError("DrumSep did not produce percussion.")
        # Preserve the GM classification of the individual tom/cymbal stems
        # before adding them to the shared percussion audio.
        percussion = sorted(hit for name, path in drumkit.items() for hit in _hits(name, path))
        (output / _PERCUSSION_HITS).write_text(json.dumps(percussion, allow_nan=False), encoding="utf-8")
        combine([(path, 1) for path in drumkit.values()], output / "perc.wav")


def _cached_percussion(stem, ssd, start, stop):
    summary = ssd.path(stem.with_name(_PERCUSSION_HITS))
    if not summary.is_file():
        return None
    with summary.open(encoding="utf-8") as file:
        # Drum-to-MIDI's centered RMS envelope can place an attack a few ms
        # before the first nonzero sample at the trimmed downbeat.
        return [(max(0.0, time - start), note, rms)
                for time, note, rms in json.load(file) if start - 0.005 <= time < stop]


def transcribe(runner, profile, clips, work):
    asset = profile["basic_pitch"]
    weights = runner.ssd.path(asset["file"])
    if not weights.is_file() or source_digest(weights, runner.check) != asset["sha256"]:
        raise RemakeError("unsupported_backend", "Install the verified Basic Pitch ONNX model with Scripts/setup_remake_deps.sh.")
    parts = []
    for model, stem in (("swiftf0", "bass"), ("basic_pitch", "other")):
        output = work / f"{model}.json"
        runner.stage(model, {"source": str(clips[stem]), "output": str(output), "weights": str(weights)}, work)
        parts.append([TimedNote(**item) for item in json.loads(output.read_text(encoding="utf-8"))])
    return parts


def _grid(runner, mix, work, options, duration, *, stems=None, emit):
    scope = options["scope"]
    beats = options["beats"]
    downbeats = options["downbeats"]
    sections = options["segments"]
    start, end = options["start_sec"], options["end_sec"]
    chorus = options["chorus_range"]
    if (scope == "hook_loop" and options["bars"] is None and start is None and end is None
            and chorus is not None and chorus.start < duration):
        # Harmonix can round the last segment up to its next frame boundary.
        start, end = chorus.start, min(chorus.end, duration)
    # Reuse the full-track separation as the input to the existing single-fold
    # analyzer. Four external stems bypass its Demucs model entirely.
    origin = options["beat_offset"]
    if stems is not None and (not (beats and (downbeats or origin is not None)) or not sections):
        with tempfile.TemporaryDirectory(prefix="harmonix-", dir=work) as directory:
            directory = Path(directory)
            input_dir = directory / "stems"
            input_dir.mkdir()
            for stem in ("vocals", "bass", "drums", "other"):
                os.link(stems[stem], input_dir / f"{stem}.wav")
            weights = runner.ssd.path("models/all-in-one-mlx")
            weights.mkdir(parents=True, exist_ok=True)
            out = directory / "analysis"
            try:
                runner.stage("harmonix", {"source": str(mix), "stems": str(input_dir),
                                          "weights": str(weights), "output": str(out)}, directory)
                analysis = json.loads((out / f"{mix.stem}.json").read_text(encoding="utf-8"))
            except RemakeError as exc:
                if exc.code != "stage_failed":
                    raise
                emit({"event": "warning", "code": "section_analysis_unavailable", "message": str(exc)})
                analysis = {}
            beats = beats or analysis.get("beats", [])
            if not downbeats and origin is None and (detected := analysis.get("downbeats")):
                first = refine_attack(mix, detected[0])
                downbeats = [first, *detected[1:]]
            sections = sections or analysis.get("segments", [])

    need_track = not beats
    verify_pulse = (stems is not None and not options["beats"] and not options["downbeats"]
                    and origin is None and options["bpm"] is None and downbeats and short_accelerations(beats))
    energy = ()
    if need_track or verify_pulse or (scope == "hook_loop" and start is None):
        result = work / "beats.json"
        runner.stage("beat_grid", {"source": str(mix), "output": str(result), "track": bool(need_track or verify_pulse),
                                  "bpm": options["bpm"], "beat_offset": options["beat_offset"]}, work)
        analysis = json.loads(result.read_text(encoding="utf-8"))
        beats = beats or analysis["beats"]
        if verify_pulse:
            beats, downbeats = reconcile_pulses(beats, downbeats, analysis["beats"])
        if not downbeats:
            downbeats = analysis["downbeats"]
        energy = analysis["energy"]
    if not beats and len(downbeats) < 2:
        emit({"event": "warning", "code": "estimated_grid",
              "message": "Beat tracking did not find a reliable grid. Using the BPM hint or 120 BPM."})
    return select_grid(duration=duration, scope=scope, beats=beats, downbeats=downbeats,
                       segments=sections, energy=energy, start_sec=start, end_sec=end,
                       **{name: options[name] for name in ("bpm", "bpm_step", "bars", "beat_offset")})


def _guides(runner, grid, clips, mix, work, output):
    instrumental = combine([(clips[part], 1) for part in ("bass", "drums", "other")], work / "instrumental.wav")
    raw = {"vocal": output / "vocal_logic_raw_bar1.wav",
           "instrumental": output / "instrumental_logic_raw_bar1.wav"}
    locked = {part: output / f"{part}_guide_bar1.wav" for part in raw}
    cli = runner.ssd.path("bin/studio-stretch-cli")
    for part, source in (("vocal", clips["vocals"]), ("instrumental", instrumental)):
        trim_audio(source, raw[part], 0, sf.info(source).duration, rate=GUIDE_RATE, check=runner.check)
    original = work / "selected-mix-48k.wav"
    trim_audio(mix, original, grid.start_sec, grid.end_sec, rate=GUIDE_RATE, check=runner.check)
    reconcile_guides(original, raw["vocal"], raw["instrumental"], runner.check)
    mapping = work / "guide-warp.json"
    grid.warp_map(sf.info(original).frames).write(mapping)
    locked_mix = work / "selected-mix-locked.wav"
    for source, destination in ((raw["vocal"], locked["vocal"]), (raw["instrumental"], locked["instrumental"]),
                                (original, locked_mix)):
        stretch_guide(cli, source, destination, mapping,
                      lambda command: runner.call(command, work, name="stretch"))
    reconcile_guides(locked_mix, locked["vocal"], locked["instrumental"], runner.check)
    protect_guide_levels((tuple(raw.values()), tuple(locked.values())), runner.check)
    return raw, locked


def _manifest(source, options, grid, key, chord_progression, midi, raw, locked, shots, cache_hit,
              output, destination, bass_hint):
    chips = []

    def chip(identifier, category, role, label, subtitle, path, daw_hint, duration, note=""):
        chips.append({
            "id": identifier, "category": category, "role": role, "label": label, "subtitle": subtitle,
            "file_path": str(destination / path.relative_to(output)), "daw_hint": daw_hint,
            "duration_sec": round(duration, 8), "note_hint": note,
        })

    chip("all_midi", "master_midi", "all_midi", "Master MIDI", "Source Tempo Map · Logic Pro",
         midi["all_midi"], "logic_pro", grid.duration)
    chip("fl_all_midi", "master_midi", "all_midi", "Master MIDI · FL Studio", f"{grid.bpm:g} BPM",
         midi["fl_all_midi"], "fl_studio", grid.flat_duration)
    for role, (_, label, _) in PARTS.items():
        chip(role, "midi", role, label, "MIDI · Bar 1.1.1", midi[role], "both", grid.duration,
             bass_hint if role == "bass_808" else "")
    for part in raw:
        role = f"{part}_bar1"
        chip(role, "audio_guide", role, f"{part.title()} Guide", f"{grid.bpm:g} BPM · 48 kHz",
             locked[part], "fl_studio", sf.info(locked[part]).duration)
        raw_role = "vocal_logic_raw" if part == "vocal" else "instrumental_bar1"
        chip(f"{part}_logic_raw", "audio_guide", raw_role, f"{part.title()} Guide · Logic Pro", "Source timing · 48 kHz",
             raw[part], "logic_pro", sf.info(raw[part]).duration)
    for shot in shots:
        chip(shot.path.stem, "oneshot", shot.role, shot.label, "One-shot · -1 dBFS",
             shot.path, "both", sf.info(shot.path).duration, shot.note_hint)
    return {
        "schema_version": 1, "track_title": options["title"] or source.stem, "source_path": str(source),
        "scope": options["scope"], "bpm": grid.bpm, "is_variable_tempo": grid.is_variable_tempo, "key": key,
        "bars_count": grid.bars_count, "downbeat_offset_sec": grid.start_sec, "chord_progression": chord_progression,
        "master_midi_path": str(destination / midi["all_midi"].name),
        "chips": chips, "cache_hit": cache_hit, "output_dir": str(destination),
    }


def _source_stat(source):
    stat = source.stat()
    return stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns


def _run(source, options, runner, work, destination, emit):
    initial = _source_stat(source)
    digest = source_digest(source, runner.check)
    mix = work / "mix.wav"
    runner.stage("decode", {"source": str(source), "output": str(mix)}, work)
    if _source_stat(source) != initial:
        raise RemakeError("invalid_request", "Source audio changed during hashing or decoding.")
    audio = sf.info(mix)
    profile = json.loads(CATALOG.read_text(encoding="utf-8"))
    catalog = ModelCatalog(runner.ssd)
    spec = profile["separation"]
    resolved = {name: catalog.resolve(spec[name]) for name in ("model", "drum_model")}
    identities = {name: _model_identity(model, runner.check) for name, model in resolved.items()}
    config = {"schema": profile["schema_version"], "profile": spec, "models": identities}
    full = config | {"window_frames": [0, audio.frames]}
    cache = StemCache(runner.ssd, runner.check)
    window_start = 0

    def build(start, stop, directory):
        separation_input = mix
        if start or stop != audio.frames:
            separation_input = work / "loop-context.wav"
            trim_audio(mix, separation_input, start / SAMPLE_RATE, stop / SAMPLE_RATE, check=runner.check)
        separate_stems(runner, catalog, spec | resolved, separation_input, directory)
        for name, model in resolved.items():
            if (isinstance(model.weights, Path) or isinstance(model.config, Path)) and (
                _model_identity(model, runner.check) != identities[name]
            ):
                raise RemakeError("stage_failed", "The custom separation model changed during inference.")

    if options["scope"] == "full_track":
        stems, hit = cache.get_or_create(digest, full, audio.frames, lambda out: build(0, audio.frames, out))
        grid = _grid(runner, mix, work, options, audio.duration, stems=stems, emit=emit)
    else:
        grid = _grid(runner, mix, work, options, audio.duration, emit=emit)
        stems = cache.lookup(digest, full, audio.frames)
        hit = stems is not None
        if stems is None:
            window_start = max(0, sample_frame(grid.start_sec, SAMPLE_RATE) - _CONTEXT_FRAMES)
            window_end = min(audio.frames, sample_frame(grid.end_sec, SAMPLE_RATE) + _CONTEXT_FRAMES)
            params = config | {"window_frames": [window_start, window_end]}
            stems, hit = cache.get_or_create(digest, params, window_end - window_start,
                                             lambda out: build(window_start, window_end, out))

    start = (sample_frame(grid.start_sec, SAMPLE_RATE) - window_start) / SAMPLE_RATE
    stop = (sample_frame(grid.end_sec, SAMPLE_RATE) - window_start) / SAMPLE_RATE
    clips_dir = work / "clips"
    clips_dir.mkdir()
    clips = {}
    for stem, path in stems.items():
        clips[stem] = clips_dir / path.name
        trim_audio(path, clips[stem], start, stop, check=runner.check)
    bass, tonal = transcribe(runner, profile, clips, work)
    bass = recover_bass(bass, tonal, mix, grid.start_sec, runner.check)
    key = options["key"] or key_from_notes(bass, tonal)
    chords, melody, progression = harmonic_parts(tonal, grid, key, bass=bass)
    bass_notes, root = bass_part(bass, grid, key)
    hits = drum_hits(clips, percussion=_cached_percussion(stems["perc"], runner.ssd, start, stop))
    parts = {"bass_808": bass_notes, "chords": chords, "melody": melody, **drum_parts(hits, grid)}
    runner.report("export")
    output = work / "publish"
    output.mkdir()
    midi = write_midi(output, grid, key, parts)
    raw, locked = _guides(runner, grid, clips, mix, work, output)
    shots = extract_oneshots(clips, hits, output / "one_shots", runner.check)
    document = _manifest(source, options, grid, key, progression, midi, raw, locked, shots, hit, output, destination, root)
    name = "remake_manifest.json"
    (output / name).write_text(json.dumps(document, indent=2, ensure_ascii=False, allow_nan=False) + "\n", encoding="utf-8")
    runner.check()
    output.rename(runner.ssd.path(destination))
    return destination / name


def run_remake(source, *, options=None, ssd=None, emit=lambda _: None, check_cancelled=lambda: None,
               supervise_disk=None, on_publish=None):
    """Return the published manifest path. A supplied SSD may already be supervised."""
    source = Path(source).expanduser().resolve(strict=True)
    if not source.is_file():
        raise ValueError("DAW Remake input must be an audio file.")
    options = _options(options)
    managed = ssd is None
    ssd = SSD.configure() if managed else ssd
    if managed:
        ssd.path(Path(sys.executable).resolve(strict=True))
        ssd.path(Path(sys.prefix).resolve(strict=True))
    supervise_disk = managed if supervise_disk is None else supervise_disk
    memory = stage_memory(RemakeError)
    with ssd.temporary_workspace(), (supervise(ssd) if supervise_disk else nullcontext()) as supervisor:
        def checkpoint():
            check_cancelled()
            try:
                if supervisor is not None:
                    supervisor.check()
                else:
                    ssd.path(".")
            except (OSError, RuntimeError, ValueError) as exc:
                raise RemakeError("ssd_unavailable", str(exc)) from exc
            memory.check()

        if daw_input_active(supervisor):
            emit({"event": "progress", "stage": "daw_remake.waiting_for_recording", "progress": 0.0})
            while daw_input_active(supervisor):
                checkpoint()
                sleep(0.15)
        emit({"event": "progress", "stage": "daw_remake.waiting_for_ssd", "progress": 0.0})
        with ssd.model_stage_lock(checkpoint):
            started = monotonic()
            progress = 0.0

            def report(stage, peak=None):
                nonlocal progress
                progress = max(progress, _PROGRESS[stage])
                event = {"event": "progress", "stage": f"daw_remake.{stage}", "progress": progress,
                         "eta_sec": (monotonic() - started) * (1 - progress) / progress}
                if peak is not None:
                    event["peak_bytes"] = peak
                emit(event)

            emit({"event": "progress", "stage": "daw_remake.preparing", "progress": 0.0})
            jobs = ssd.path("tmp/daw_remake")
            outputs = ssd.path("outputs/daw_remake")
            jobs.mkdir(parents=True, exist_ok=True)
            outputs.mkdir(parents=True, exist_ok=True)
            destination = ssd.path(outputs / str(uuid4()))
            runner = StageRunner(ssd, checkpoint, lambda: daw_input_active(supervisor), report)
            manifest = None
            try:
                with tempfile.TemporaryDirectory(prefix="remake-", dir=jobs) as directory:
                    manifest = _run(source, options, runner, Path(directory), destination, emit)
                checkpoint()
                # The terminal result commits the kit before releasing the SSD lock.
                if on_publish is not None:
                    on_publish(manifest)
            except Exception:
                if manifest is not None:
                    with suppress(OSError, ValueError):
                        shutil.rmtree(ssd.path(destination))
                raise
            return manifest
