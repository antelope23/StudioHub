# StudioHub ML worker

From the repository root, set `STUDIOHUB_SSD_ROOT` to an existing directory on
the mounted external SSD. Use native Apple Silicon `uv` to provision Python 3.12.

```sh
export STUDIOHUB_SSD_ROOT='/Volumes/StudioSSD/StudioHub'
Scripts/setup_ssd_env.sh
Scripts/preconvert_safetensors.sh bs-roformer-sw-fp32 bs-roformer-sw-fp16 drumsep
```

The optional preconversion command verifies downloads before use and prepares
MLX safetensors on the SSD. Run it without model IDs to prepare the full
catalog. The worker also fetches missing built-in models as needed.

Place a custom checkpoint and its matching `.yaml` or `.yml` in
`$STUDIOHUB_SSD_ROOT/models/custom/`. Use `custom:<filename without extension>`
in a job. The `drumsep` model automatically picks
`BS-RoFormer-DrumSep-5stem.ckpt` when present. Provide an MLX-layout safetensors
file or a supported PyTorch checkpoint. The model configuration must specify
44.1 kHz.

## Separation protocol

Launch `Scripts/run_worker.sh`. Send one JSON object per stdin line, for example

```json
{"id":"job-1","input":"/Volumes/StudioSSD/Beats/demo.wav","output_dir":"outputs/demo","quality":"balanced"}
```

The worker emits `source`, `progress`, `warning`, `result` and `error` events
as newline-delimited JSON. Each echoes the request's `id`. Library logs go to stderr. Set
`output_dir` to an empty folder under the SSD root or omit it to generate a
unique directory under `outputs/`.

Balanced uses FP16 neural inference with four overlapping windows. Ultra uses
FP32 and eight windows, with optional `"tta":true`. DSP uses FP32 for both.
`vocal_models` and `drum_models` accept lists of catalog IDs for sequential
waveform averaging. Stems, `vocal_free.wav` and `drum_free.wav` are published
together as 44.1 kHz stereo float WAVs.

## MP3 restoration

With `ffprobe` on PATH, send `{"action":"inspect","input":"…"}` to get the
codec, bitrate and `restoration_available` before starting a job. Set
`"restore":true` to run Apollo Lew Universal on MP3s at or below 192 kbps.
`"delimit":true` adds the De-limiter for brickwalled audio. The final cleaning
stage applies invert-clean to the estimated vocal residual and rejoins the
instrumental. Use `"invert_clean":false` to keep the Apollo/Delimit result
directly. The worker exposes the restored float WAV as `restored_mix` and
warns when a lossless source is given with restoration enabled.

## Drum-to-MIDI

Set `"drum_to_midi":true` to split the drums and write `drumsep/drums.mid`
next to the component WAVs. Use `"drumsep":true` for component WAVs alone.
The worker uses the single `allin1-mlx` Harmonix fold 0 to detect BPM and the
beat grid from the separated stems in both quality modes. It verifies the
weights in the SSD cache before analysis. For long recordings, it analyzes
a 90-second excerpt and accounts for its offset. You can also pass a
measured `bpm` and an optional `beat_offset` in seconds.

MIDI exports use GM channel 10, a 1/64-note grid and peak RMS for velocity
within each stem. When DrumSep supplies combined toms or cymbals, pitch
and spectral flatness estimate the individual GM notes.

```sh
TMPDIR="$STUDIOHUB_SSD_ROOT/tmp" PYTHONDONTWRITEBYTECODE=1 \
  "$STUDIOHUB_SSD_ROOT/.venv/bin/pytest" Worker/tests -v
```
