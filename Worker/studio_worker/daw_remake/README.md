# DAW Remake

From the repository root, use the existing StudioHub SSD worker environment.

```sh
export STUDIOHUB_SSD_ROOT='/Volumes/Z Slim/StudioHub'
Scripts/setup_remake_deps.sh
cd Worker
"$STUDIOHUB_SSD_ROOT/.venv/bin/python" -B -m studio_worker.worker
```

Send one JSON request on stdin.

```json
{"action":"v3","module":"daw_remake","id":"remake-1","input":"/Volumes/Z Slim/StudioHub/Beats/Reference.wav","options":{"scope":"hook_loop"}}
```

The terminal NDJSON result includes `manifest_path`. The manifest and exports
are published together under `outputs/daw_remake/<job_uuid>/`. The Python
entry point `run_remake(source, options=...)` returns the same manifest path.
`python -B -m studio_worker.daw_remake` also accepts the same request as a
standalone entry point. In an already-supervised job, pass the caller's SSD
and cancellation check.

## Options

- `scope` defaults to `hook_loop`, which uses 4/4. Supply `start_sec` and
  `end_sec` together to snap both to the nearest complete bar boundaries.
  Automatic selection prefers labeled choruses and drops, then ranks complete
  bars by energy. With no bar-count hint, a long labeled chorus can use 16 bars
  and energy selection uses up to 8. Set `bars` to 8 or 16 to select a length
  explicitly.
- `full_track` retains all audio after the first downbeat, including a partial
  final bar. The single-fold Harmonix model supplies missing structure using
  the cached music stems.
- Supply `beat_finder` with `structure` (`beats`, `downbeats`, `segments`,
  `bpm`) and optional `audio.musicalKey`. Inline `beats`, `downbeats`,
  `segments`, `bpm` and `key` also work. Segment times use seconds in the
  original source. Both Harmonix `start` / `end` and Swift `startSeconds` /
  `endSeconds` are accepted. `beat_offset` anchors the grid when downbeats
  are unavailable. `bpm` serves as a tracking hint. In automatic hook mode,
  `use_chorus_range` selects the first labeled chorus and clips its end to the
  decoded source duration before snapping to bars.
- `bpm_step` is 0.5 by default. Set it to 1 for integer FL Studio tempos.
  `track_title` overrides the display name in the manifest.

## Import

- Logic Pro. Open `Master_ALL_…mid` as a MIDI project to import the tempo map
  and markers. Place the two `*_logic_raw_bar1.wav` guides at 1.1.1 with
  Flex & Follow off. [Apple MIDI import guide](https://support.apple.com/guide/logicpro/lgcpdf6a3851/mac)
- FL Studio. Import `Master_FL_…mid` with the time signatures and tempo
  option, then place the two `*_guide_bar1.wav` files at the start without
  stretching them again. If importing multiple channels, the six parts use
  distinct MIDI channels. [FL Studio MIDI Import tool](https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/automation_midiimport.htm)

Each master has a conductor and six instrument tracks. Hi-Hat and Perc share
one track in the master and have their own files among the seven individual
parts. The individual parts use the current DAW project's tempo. WAV guides
and one-shots are 48 kHz float. Kick one-shots include pitch when it can be
measured.

## Storage and memory

The stem cache uses source SHA-256, separation profile, resolved model
fingerprints and exact source-frame bounds. A full-track bundle can serve
multiple hook selections. A cache miss for a hook separates the selected bars
with 350 ms of context on each available side.

The whole job holds the shared StudioHub model lock through publication.
Each model stage runs in a fresh process and clears caches from 7 GB of combined
physical footprint. The parent stops the stage on critical macOS pressure or
combined footprint above 8.5 GB for at least 300 ms. NDJSON progress includes an estimated
`eta_sec` and the measured `peak_bytes` of finished stages. The native stretch
CLI is required for nonidentity maps.
Basic Pitch runs the pinned ONNX graph directly in ONNX Runtime. [Spotify Basic Pitch](https://github.com/spotify/basic-pitch/tree/9991303bba609a3b93089d13ec80d1d495083596)
