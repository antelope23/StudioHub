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

The worker emits `progress`, `result` and `error` events as newline-delimited
JSON. Each echoes the request's `id`. Library logs go to stderr. Set
`output_dir` to an empty folder under the SSD root or omit it to generate a
unique directory under `outputs/`.

Balanced uses FP16 neural inference with four overlapping windows. Ultra uses
FP32 and eight windows, with optional `"tta":true`. DSP uses FP32 for both.
`vocal_models` and `drum_models` accept lists of catalog IDs for sequential
waveform averaging. Stems, `vocal_free.wav` and `drum_free.wav` are published
together as 44.1 kHz stereo float WAVs.

```sh
TMPDIR="$STUDIOHUB_SSD_ROOT/tmp" PYTHONDONTWRITEBYTECODE=1 \
  "$STUDIOHUB_SSD_ROOT/.venv/bin/pytest" Worker/tests -v
```
