# Voice Lab

The Release 3 Worker can call `studio_worker.voice_lab.run(request, ctx)` with the
request and context in `SPEC_V3.md`. Voice Lab returns pending `role`, `path` and
`media_type` records under the job directory. The host owns recording pause,
SSD removal, cancellation, NDJSON result events and publication to `outputs/v3/`.
The Release 3 router and dependency setup are part of T3.8.

## Request and exports

```json
{
  "id": "vocal-take-1",
  "action": "v3",
  "module": "voice_lab",
  "input": "/Volumes/Studio/StudioHub/verse.wav",
  "commercial_safe_only": true,
  "options": {
    "model_id": "soulx-singer-svc",
    "reference": "/Volumes/Studio/StudioHub/reference.wav",
    "choir_preset": "folk_cossack_choir",
    "key": "F# minor",
    "chords": [{"start_sec": 0, "chord": "F#m"}, {"start_sec": 2.5, "chord": "Dmaj7"}],
    "layer_count": 6,
    "render_mix": true,
    "apply_studio_post_dsp": true
  }
}
```

| Preset | Layers |
| --- | --- |
| `tight_doubles` | 2–4 rap doubles, with optional octaves |
| `wide_harmonies` | 6 R&B voices, with thirds, a seventh and air falsetto |
| `gospel_choir` | 8 gospel and pop voices |
| `folk_cossack_choir` | 6–8 folk voices, with bass octave, open fifths and descant |

- Set `key` to a Beat Finder label such as `F# minor` or supply tonic and `scale`
  separately. Diatonic parts require a key. Chord changes use seconds from the
  beginning of the lead. Omitting `choir_preset` converts one lead.
- An optional `voices` array supplies sources in part order, cycling through the
  array for additional parts. Use a reference WAV path, an RVC voice ID, or an
  object with `model_id` and `reference` or `voice_id`. RVC also accepts a 48 kHz
  `.pth` inside `models/rvc_voices/`.
- `f0_backend` defaults to `swiftf0`. Select `rmvpe` for rough or polyphonic stems.
  `chunk_seconds` defaults to 10 and accepts integer values through 15.
  `seed` controls the repeatable, independent pitch and timing variation.
- `seed-vc` accepts `few_shot_inputs` with 60–300 seconds of dry WAVs and
  `few_shot_steps` from 100 to 300, default 200. It adapts the Seed-VC acoustic
  output head through `train.py` using precomputed features and applies the
  resulting checkpoint to this job.
- Each dry voice is a mono IEEE float32 WAV at 48 kHz, named `voice_01.wav`
  onward, starting at frame zero. `voice_layers.json` maps parts such as
  `bass_drone` and `descant_R` to their files, pan and levels.
- Dry tracks and the final bus use a −1 dBTP ceiling after time warping and
  optional processing. Excess peaks attenuate the whole export with one gain
  across channels. The meter checks sample peaks and 4× interpolated peaks.
- Register matching chooses an octave for each continuous voiced phrase.
  SoulX uses its trained 20-cent F0 categories and pads the Whisper log-mel
  features with zeros. Where separately synthesized chunks overlap, the
  worker selects a 40 ms Hann crossfade on the shared timeline and corrects
  opposing polarity at the splice.
- `render_mix` adds `voice_mix.wav`. It defaults to true for a single voice
  or when post-processing is requested. Choir mixes use backing de-essing,
  a 220 Hz side high-pass and a phase check above +0.5. `apply_studio_post_dsp`
  adds presence control, transient shaping and split-band de-essing to the mix.
  `blend_source_air` adds part of the source above 11 kHz when the register
  matches. `post_preset` applies a StudioHubPresetJSON v1 through the native CLI.

Signalsmith uses `bin/studio-stretch-cli` when available. The fallback uses
waveform-similarity overlap-add and float32 spectral envelope shifting. Both
follow the same WarpMap and dry export grid. A detected reverb tail emits a warning.

## SSD profiles

Use the Release 3 `.venv` on the external SSD. Voice Lab uses the bundled
SwiftF0 ONNX model and fetches revision-pinned assets for other models as they
are needed. The worker emits NDJSON download progress and records the physical
and accelerator memory measured by successful Python stages in
`models/voice_lab/measurements/`. Batch size is one with active memory limits
from the first run.

Optional stage overrides remain under
`models/voice_lab/profiles/<profile_id>/manifest.json`. Use a profile to select
your own verified assets or adapter. Measure the complete stage at the
declared shape, including working buffers and optimizer state where applicable.

| Field | Value |
| --- | --- |
| `schema_version`, `model_id`, `stage`, `backend` | Version 1 and the stage identity |
| `shape` | `chunk_seconds`, `sample_rate_hz` for the input WAV, `batch_size` equal to 1 |
| `measured_on` | `device` equal to `Apple M1 Pro`, `unified_memory_bytes` equal to `17179869184`, `macos_version` equal to `26.7.3` |
| `peak_footprint_bytes`, `peak_gpu_bytes` | Measured peak physical footprint and GPU bytes, recorded separately |
| `memory_budget_bytes`, `gpu_budget_bytes` | Optional metadata from older profile manifests |
| `license`, `license_tier`, `license_url`, `revision` | Exact license and provenance for the stage |
| `files` | Map from each file role to `path` relative to SSD root, `sha256`, `revision`, `license`, `license_tier`, `license_url` |

Profile IDs use `<model_id>.<stage>.<backend>`. RVC content inserts the
lowercased encoder. Its acoustic stage inserts the voice ID, and the vocoder
stage inserts the lowercased vocoder and voice ID. For example, `camp` uses
`rvc-mlx-48k.content.contentvec.mlx`, `rvc-mlx-48k.acoustic.camp.mlx`, and
`rvc-mlx-48k.vocoder.refinegan.camp.mlx`.
The measured reference envelope must cover prompts up to 10 seconds. Voice Lab
clears caches from 7 GB of live combined physical footprint. The watchdog stops
a stage on critical macOS pressure or combined footprint above 8.5 GB for at
least 300 ms. Python UniverSR can retry allocation failures with 6-second and
then 4-second inference windows while keeping the original output sample grid.

| Built-in driver | Required file roles |
| --- | --- |
| `swiftf0.pitch.onnx_cpu` | `weights` for `model.onnx` bundled with the pinned installed SwiftF0 package |
| `rmvpe.pitch.pytorch_cpu` | `weights` for the local `rmvpe-infer` checkpoint. The upstream default weight has unpublished terms and belongs to the personal tier |
| Whisper `content` for YingMusic, Seed-VC and SoulX | `weights`, `config`, `features` in the local Transformers Whisper package |
| YingMusic and Seed-VC `speaker` | `source` ZIP with the upstream Python modules, `weights` for CAMPPlus |
| YingMusic and Seed-VC `acoustic` and Seed `train` | `source` ZIP, `weights`, `config` for the upstream 44.1 kHz F0-conditioned model |
| YingMusic and Seed-VC `vocoder` | `source` ZIP, `weights` and `config` for the local BigVGAN v2 package |
| SoulX `acoustic` and `vocoder` | `source` ZIP, `weights` for `model-svc.pt`, and `config` for 24 kHz SVC |
| RVC `content.contentvec.mlx` | `source` ZIP with the MLX RVC modules, `weights` for converted ContentVec |
| RVC `content.spin.pytorch_mps` or `pytorch_cpu` | `weights` and `config` from the compatible local WavLM SPIN package |
| RVC `acoustic` | `source` ZIP with the RVC-MLX modules and weights converter, `voice` for the exact `.pth`, `index` if retrieval is enabled |
| RVC `vocoder` | `voice` for the same `.pth`. TITAN also uses the RVC-MLX `source` ZIP |
| `universr.universr.pytorch_mps` or `pytorch_cpu` | `weights` and `config` from the local UniverSR package |
| `universr.universr.audio_cpp` | `executable` for SSD `bin/audio-cli`, F32 GGUF `weights` |

The Voice Lab adapters use the public inference components and site packages in
the SSD `.venv`. Source ZIPs must expose the upstream modules at their original
Python import paths. Model profiles may use `driver: "adapter"` and a pinned
`adapter` file for other verified backends. Its `load(job, torch, device)`
returns a single-item function. Each call takes its named `input`, `output` and
stage-specific paths. F0 writes an NPZ with `f0`, `confidence` and `time_sec`.
Content writes an NPZ with `source` and, for reference-based converters,
`reference`. Speaker and acoustic stages write float32 NPY arrays. RVC acoustic
writes a float32 NPZ with `latent` and `style`. Vocoder and UniverSR stages write
padded mono float32 WAVs at `output_rate` and `frames`.
Adapters execute in a single child process and use only local assets.

The model gate holds `tmp/studiohub-model.lock` through child exit. A caller
can expose its descriptor as `ctx.stage_lock_fd` inside `run_stage`. Voice Lab
also coordinates with the Release 2 lock. On MPS the child sets a positive
allocator cap before loading weights and runs Torch stages with autocast off.
The parent checks full process footprint. SoulX and Seed-VC can render single
leads through the SSD `audio-cli`. Choir and Pitch Editor use the split Python
stages to apply each part’s F0 curve. Native UniverSR runs once per 5.984 s
window with a two-second Hann overlap. A failed native stage emits a warning and restarts
through Python. [AudioCPP UniverSR](https://github.com/0xShug0/audio.cpp/blob/main/docs/models/universr.md)
[AudioCPP SoulX](https://github.com/0xShug0/audio.cpp/blob/main/docs/models/soulx_singer.md)

Drop a 48 kHz F0-conditioned ContentVec `.pth` into `models/rvc_voices/` and
select it in Voice Lab. A matching `.index` beside it enables retrieval. A
manifest can supply the known vocal range and a compatible custom encoder.
A manifest-based RVC voice lives in `models/rvc_voices/<voice_id>/`. Its `manifest.json`
contains `artifact` (a `.pth` filename), `sha256`, `sample_rate_hz` (48000),
`vocoder` (`RefineGAN` or `TITAN`), `encoder` (`ContentVec` or `SPIN`),
`f0_range_hz` (10th and 90th percentiles), and its license and provenance.
An optional retrieval `index` filename requires `index_sha256`. The selected
encoder must match the voice. TITAN uses its compatible HiFi-GAN NSF generator.
RefineGAN uses the Applio decoder geometry. Both consume the same 100 Hz F0 grid.

## RefineGAN attribution

The FP32 MLX adapter follows the [Applio RefineGAN generator](https://github.com/IAHispano/Applio/blob/main/rvc/lib/algorithm/generators/refinegan.py).

```text
MIT License

Copyright (c) 2026 AI Hispano

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
