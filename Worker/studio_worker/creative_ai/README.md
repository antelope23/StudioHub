# Creative AI stages

T3.8 can call `studio_worker.creative_ai.run(request, ctx)` with the V3 request
and job context. The context admits each profile through `run_stage` and
publishes the returned WAVs from its work directory. The `CreativeError.code`
field carries the V3 error code.

- `vocal_to_bgm` accepts `prompt`, optional `bpm`, Beat Finder `key` or
  `keyscale`, `lyrics` and `seed`. A dry hook up to 30 seconds drives the
  Turbo cover. The 5 Hz planner uses the lyrics as arrangement context.
  `background_music.wav` is stereo float32 at 44.1 kHz and matches the hook
  duration. Turbo's cover conditioning guides timing and harmony.
- `sam_audio` accepts `prompt` and optional `mode` (`isolate` or `remove`).
  It writes `target.wav` and `residual.wav` at 48 kHz float32, preserving the
  input's channel count. The `separated_audio` artifact selects the target
  for isolation and the residual for removal. The worker subtracts the
  crossfaded target from the source so both files reconstruct the mix.
  If either solo would overload, one stereo-linked adjustment preserves
  the sum across the recording. The SAM License puts this
  checkpoint in the V3 Personal/Camp tier.

## SSD runtime

Use the versions in `Worker/presets/models_creative.json`. To provision the
creative runtime separately from the existing worker dependencies, run this
from the repository root in Bash with `STUDIOHUB_SSD_ROOT` set.

```bash
source Scripts/ssd_env.sh
ssd_prepare
creative_venv="$STUDIOHUB_SSD_ROOT/.creative-venv"
uv --no-config venv --relocatable --python "$STUDIOHUB_SSD_ROOT/.venv/bin/python" "$creative_venv"
uv --no-config pip install --link-mode copy --python "$creative_venv/bin/python" \
  'mlx==0.32.5' 'soundfile>=0.13' 'sentencepiece>=0.2.0' \
  'git+https://github.com/Blaizzy/mlx-audio.git@1e8264a487dd74d4ea327a8250c071558a7cd8f4'
export STUDIOHUB_CREATIVE_PYTHON="$creative_venv/bin/python"
PYTHONPATH="$PWD/Worker" "$STUDIOHUB_CREATIVE_PYTHON" -B -m studio_worker.creative_ai.assets mlx
```

`Scripts/setup_audio_cpp.sh --download-models` builds the optional CLI with
Xcode Metal tools and CMake and caches the pinned GGUFs. The flag accepts model
IDs to select a subset. Existing CLI installations can populate the cache with
`PYTHONPATH="$PWD/Worker" "$STUDIOHUB_SSD_ROOT/.venv/bin/python" -B -m studio_worker.creative_ai.assets metal`.
Use `audio_cpp_bridge(ctx, operation=…, model_id=…, input_path=…, output_path=…)`.
Voice conversion callers stage the reference as `ctx.work_dir / "reference.wav"`.
The caller can try the next admitted backend after `unsupported_backend`.

## Profile measurements

Stages clear caches from 7 GB of live combined physical footprint. The watchdog
stops a stage on critical macOS pressure or combined footprint above 8.5 GB
for at least 300 ms. Set `STUDIOHUB_CREATIVE_PROFILE=1` to report physical and
MLX peaks to stderr.
The `audio.cpp` build and all five pinned GGUF packages were checked on M1 Pro
16 GB, macOS 26.7.3. These 2.5-second mono renders completed on Metal.

| Profile | Input | Peak physical bytes |
| --- | --- | ---: |
| `audio-cpp-apollo-metal` | 44.1 kHz | 169,657,112 |
| `audio-cpp-mossformer2-se-metal` | 48 kHz | 292,127,584 |
