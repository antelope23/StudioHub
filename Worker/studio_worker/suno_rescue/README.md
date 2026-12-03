# Suno Rescue

Suno Rescue runs in the StudioHub Python environment on the external SSD. It
writes aligned 48 kHz WAV files. A request can specify `wav_bits: 24` for PCM.
The default is 32-bit floating point.

| `mode` | Processing | Output |
| --- | --- | --- |
| `suno-spectral-rescue` (default) | BS-RoFormer Karaoke, BS-RoFormer DeReverb, optional DeEffect, Apollo Vocal, UniverSR | Stereo `lead_rescued.wav`, `backing_vocals.wav`, `instrumental.wav` |
| `dry-lead-extract` | BS-RoFormer Karaoke, BS-RoFormer DeReverb, optional DeEffect | Mono `vocals_lead.wav` for Voice Lab |
| `dry-rap-speech-rescue` | MossFormer2 SE 48K MLX, optional UniverSR | Mono `vocals.wav` |

For a full mix, the first two modes isolate the full vocal bus with StudioHub's
existing Viperx 1297 checkpoint before splitting lead from backing. The
instrumental is the original mix minus the vocal bus on the 48 kHz export grid. The backing is the vocal bus minus
the Karaoke lead. Spectral Rescue applies restoration to the lead. Pass
`source_is_vocals: true` for a pre-separated vocal track, yielding lead and
backing in Spectral Rescue. The exporter measures 4× intersample peaks after
resampling, then applies the same constant gain to all stems if a peak exceeds
−1 dBTP. This preserves relative stem levels in both float and PCM exports.

- When `input_sr` is omitted, Spectral Rescue preserves upper-band vocal attacks
  that rise above the local noise floor in both the dry lead and the UniverSR
  prediction. Both stereo channels share the same blend.
- Set `input_sr` to `24000` for De-Sand 12 kHz or `16000` for Heavy De-Sand 8 kHz.
  UniverSR synthesizes the upper band up to the 24 kHz Nyquist limit using
  four midpoint steps and CFG 1.5. Audio is low-pass filtered and resampled
  before the model receives it.
- Set `deeffect: true` to apply gilliaan DeEffect after DeReverb. The checkpoint
  is published under CC BY-NC-SA 4.0. Checkpoint terms are recorded in
  [models_suno_rescue.json](../../presets/models_suno_rescue.json).
- Dry Rap / Speech Rescue requires `content: "dry_rap"` or `content: "speech"`.
  It scans for sustained pitched notes before starting MossFormer2. This
  check is heuristic. Use Spectral Rescue or Dry Lead Extract for singing.
  Add `universr: true` to extend the bandwidth after speech enhancement.
- The optional `output_dir` must be empty or available on the SSD.
  Otherwise the result goes to `outputs/<TrackName> [<Mode>]` on the SSD,
  with a numbered suffix for collisions.

## Python environment

Dry Lead Extract uses the standard dependencies in `Worker/requirements.txt`.
Spectral Rescue also needs UniverSR, and the speech mode needs the `mlx-audio`
MossFormer2 adapter. The following commands prepare a separate environment
for all three modes on the SSD. Run them from the repository root after
provisioning the standard StudioHub environment.

```bash
export STUDIOHUB_SSD_ROOT='/Volumes/Z Slim/StudioHub'
source Scripts/ssd_env.sh
ssd_prepare
rescue_venv="$STUDIOHUB_SSD_ROOT/.venv-suno-rescue"
uv venv --python "$STUDIOHUB_SSD_ROOT/.venv/bin/python" "$rescue_venv"
uv --no-config pip install --index-url https://pypi.org/simple/ --python "$rescue_venv/bin/python" \
  -r Worker/requirements.txt 'torch==2.11.0' 'torchaudio==2.11.0' 'torchvision==0.26.0' \
  'torchdiffeq==0.2.5' 'timm==1.0.31' 'mlx-audio==0.6.8'
uv --no-config pip install --no-deps --python "$rescue_venv/bin/python" \
  'universr @ git+https://github.com/woongzip1/UniverSR.git@d8636623fe0c0704296239c1d3d3c5b911ecb2e0'
```

## API and NDJSON

`studio_worker.suno_rescue.run_suno_rescue(request, progress_cb)` takes a
request dict and a callback accepting event dicts, or `None`. It emits progress,
download and warning events and returns the same fields as its terminal
`result` event. Failures propagate as exceptions. The CLI turns them into
terminal `error` events and keeps library output on stderr.

```bash
cd Worker
"$rescue_venv/bin/python" -B -m studio_worker.suno_rescue <<'JSON'
{"id":"demo","input":"/Volumes/Z Slim/StudioHub/demo.wav","mode":"suno-spectral-rescue","input_sr":16000,"wav_bits":24}
JSON
```

Each model runs batch-one in a child process, with a 10-second window and a
2-second Hann crossfade. Apollo runs each stereo channel serially through the
same checkpoint with a 4-second crossfade. RoFormer uses FP16 network layers
and FP32 spectral transforms. Its learned RMS normalization accumulates power
in FP32 and applies the checkpoint's per-feature gain once. The Python UniverSR stage runs in FP32 on CPU. It computes the
largest ConvNeXt activations and conditioning projection in tiles while
keeping each chunk's full spectrogram and global normalization.
UniverSR can take several minutes per 10 seconds of mono input on an M1 Pro.
A failed MLX RoFormer can restart with the same checkpoint via pymss on CPU
under the same memory supervision.

The V3 worker runs Apollo on MLX in FP32. It prefers a rights-holder-authorized
Lew Vocal v2 checkpoint with both pinned files installed on the SSD. If those
files are absent or fail verification, it uses the original Apollo checkpoint
by JusperLee under CC BY-SA 4.0. V3 can run MossFormer2 and UniverSR through
audio.cpp with bounded Metal windows. Native UniverSR receives one 5.984-second
window at a time (561 iSTFT hops at 48 kHz), with a 2-second Hann crossfade
between predictions. A memory retry uses 4-second windows. If the CLI fails or its WAV is invalid,
the worker emits a warning and restarts the entire model stage in Python.

The worker clears caches from 7 GB of live combined physical footprint.
Apollo and UniverSR can retry allocation failures with 6-second and then
4-second windows. The watchdog stops a stage on critical macOS pressure or
combined footprint above 8.5 GB for at least 300 ms. Standalone results report
`peak_memory_bytes` for the worker and its largest completed model stage. On normal
completion and handled failures, the child releases model references, clears
both accelerator caches and exits. The SSD uses the shared inference lock.
The standalone worker monitors Disk Arbitration and Logic input activity.
