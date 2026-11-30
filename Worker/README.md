# StudioHub ML worker

From the repository root, set `STUDIOHUB_SSD_ROOT` to an existing directory on
the mounted external SSD. Use native Apple Silicon `uv` to provision Python 3.12.

```sh
export STUDIOHUB_SSD_ROOT='/Volumes/Z Slim/StudioHub'
Scripts/setup_ssd_env.sh
Scripts/preconvert_safetensors.sh bs-roformer-sw-fp32 bs-roformer-sw-fp16 drumsep
```

The optional preconversion command verifies downloads and prepares MLX
safetensors on the SSD. Run it without model IDs to prepare the full catalog.
The worker also downloads missing built-in models when needed.

Place a custom checkpoint and its matching `.yaml` or `.yml` in
`$STUDIOHUB_SSD_ROOT/models/custom/`. Use `custom:<filename without extension>`
in a model override. The `drumsep` model automatically picks
`BS-RoFormer-DrumSep-5stem.ckpt` when present. Provide an MLX-layout safetensors
file or a supported PyTorch checkpoint and a 44.1 kHz model configuration.

## Separation protocol

Launch `Scripts/run_worker.sh` and send one JSON object per stdin line.

```json
{"id":"job-1","input":"/Volumes/Z Slim/StudioHub/Beats/demo.wav","preset":"studio-instrumental","quality":"balanced"}
```

Jobs run sequentially. Each event echoes the request `id`. Standard output
carries NDJSON, with library logs on stderr.

| Event | Contents |
| --- | --- |
| `source` | Codec, container (`format_name`), `sample_rate_hz`, `bitrate_bps`, `lossless` / `lossy` flags and Apollo Auto eligibility |
| `progress` | Stage, job fraction, optional `effect`, model position, and chunk counts and ETA when available |
| `download_progress` | `model_id`, `model_name`, `downloaded_bytes`, `total_bytes`, `speed_bps`, `eta_sec`. Missing totals and ETAs are `null` |
| `warning` | Recoverable issue with a code and message |
| `result` | Published paths, or source metadata for `inspect` |
| `error` | Terminal error message |

`output_dir` accepts an empty folder under the SSD root. With no explicit
path, the result goes to `outputs/<TrackName> [<PresetName>]`, with a numeric
suffix if the name is already taken. Published WAVs are 44.1 kHz stereo float.
Set `keep_intermediate_stems` to `true` to retain residuals when produced.

| `preset` | Pipeline and published files |
| --- | --- |
| `fast-preview` | BS-RoFormer-SW FP16, two overlapping windows, six stems |
| `clean-instrumental` | Becruily Deux vocal subtraction, `instrumental.wav` |
| `studio-instrumental` | HyperACE v2 Inst, Becruily Deux and the SCNet XL IHF instrumental residual, `avg_wave` to `instrumental.wav` |
| `clean-acapella` | HyperACE v2 Vocals and Viperx 1297, `avg_wave` to `vocals.wav`. `include_instrumental` also publishes `instrumental.wav` |
| `full-beat-6-stem` | BS-RoFormer-SW to bass, drums, guitar, piano, vocals and other |
| `pro-beat-drum-kit-10-stem` | Vocal ensemble, drum ensemble, then DrumSep. Five music stems and five drum-kit WAVs in `drumsep/`. Set `drum_to_midi` to export MIDI alongside them |
| `drum-to-midi-only` | BS-RoFormer-SW drums, DrumSep, then `drums.mid`. Set `source_is_drums` to skip the first model |
| `restore-only` | Input restoration with Apollo and/or Delimit, then `restored.wav` without stem separation or MIDI |

Balanced uses four overlapping windows and FP16 on supported models. MDX23C
uses FP32 to keep spectral inference finite. Ultra uses FP32 and eight windows,
with optional `tta`. DSP runs in FP32. Requests without `preset` still accept
`vocal_models`, `drum_models`, `drumsep` and `drum_to_midi` for the original
residual-based workflow.

## Phase Fix

Set `phase_fix` to `true` with Clean Instrumental, Studio Instrumental, Clean
Acapella or Pro Beat. The instrumental presets take STFT magnitude from HyperACE
v2 Inst and phase from Becruily Deux. Clean Acapella and Pro Beat use HyperACE
v2 Vocals for magnitude and Viperx 1297 for phase before backing subtraction.
When a reference bin is silent, it keeps the original phase. The two models
run sequentially, and the FP32 resynthesis streams aligned WAVs in blocks.
The spectral autotune cache lives on the external SSD.

## Post-FX

Fast Preview, Clean Acapella, Full Beat, Pro Beat and the legacy workflow
accept three independent booleans. Enabled stages run in this order after
separation, using the result of the previous stage.
Clean Instrumental and Studio Instrumental also accept `denoise` for their
instrumental stem.

| Flag | Output |
| --- | --- |
| `dereverb` | Dry vocals from DeReverb anvuew |
| `denoise` | Clean vocals or instrumental from DeNoise/DeBleed Gabox |
| `karaoke` | `vocals_lead.wav` and `vocals_backing.wav` from Karaoke anvuew in place of `vocals.wav` |

```json
{"input":"/Volumes/Z Slim/StudioHub/Beats/demo.wav","preset":"clean-acapella","phase_fix":true,"dereverb":true,"denoise":true,"karaoke":true}
```

## Restoration and cleanup

With `ffprobe` on PATH, send `{"action":"inspect","input":"…"}` to get the
same source metadata used by the render worker. Inspection reads file headers
while the DAW is recording. Render jobs wait or pause for the active DAW input.

| Field | Behavior |
| --- | --- |
| `apollo` | `"off"`, `"auto"` or `"on"`. Auto is the preset default and requires a lossy stream with a known bitrate of 192 kbps or lower. On uses Apollo Lew Universal on a detected lossy stream at any bitrate. Both skip lossless or unrecognized inputs. |
| `delimit` | Independent boolean, default `false`. De-limits the mix before separation, on lossy input or lossless WAV/FLAC. When both models run, Delimit follows Apollo. |
| `invert_clean` | Independent boolean, default `false`. Cleans the vocal estimate used for phase subtraction in Clean Instrumental, Pro Beat, and Clean Acapella with `include_instrumental`. |

`restoration_available` reports eligibility in Auto. Older requests can still
use `restore: true` for Auto and `restore: false` for Off. With neither field,
preset-less legacy requests default to Off. If a container has only one audio
stream and no stream bitrate, Auto uses the container bitrate as an upper bound.

```json
{"input":"/Volumes/Z Slim/StudioHub/Beats/demo.flac","preset":"restore-only","apollo":"off","delimit":true}
```

Restore Only returns the file via `restored_mix`, with empty stem maps. If both
models are bypassed, it exports the decoded WAV on the common 44.1 kHz stereo
float grid. Other named presets emit `restored_mix.wav` with
`keep_intermediate_stems` when an input restoration model ran.

## Drum-to-MIDI

Pro Beat uses Harmonix fold 0 to estimate BPM and the beat grid from the
separated stems. Drum-to-MIDI Only estimates the beat from the drum signal.
Tempo detection uses a centered excerpt for tracks longer than 90 seconds.
Clients can provide a measured `bpm` and an optional `beat_offset` in seconds.
MIDI uses GM channel 10, a 1/64-note grid and peak RMS for velocity within each
stem. Combined toms and cymbals use pitch and spectral flatness to select GM notes.

```sh
TMPDIR="$STUDIOHUB_SSD_ROOT/tmp" PYTHONDONTWRITEBYTECODE=1 \
  "$STUDIOHUB_SSD_ROOT/.venv/bin/pytest" Worker/tests -v
```
