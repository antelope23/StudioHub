# StudioVocalDSP

The Swift package exposes the C modules in `CStudioVocalDSP` and the
`studio-stretch-cli` and `studio-preset-render-cli` executables.

- `StudioVocalDSP.h` exposes a mono/stereo vocal strip, automation ramps, white-box
  preset slots and a phase correlometer. Processing order is input gain, 24 dB/oct
  high-pass at 80 Hz, NAM, 3:1 dynamic EQ at 3.5 kHz (Q 2), de-essing at
  4–6 kHz and 8–11 kHz, stereo-linked optical compression, 1.5–6 kHz transient
  shaping, 220 Hz side high-pass and output gain. Bypass uses the same alignment
  delay as the processed signal. Prepare the state and load files on a control
  thread. Give each state a single render producer.
- `StudioVocalNAM.h` exposes NeuralAmpModelerCore 0.6.0 for mono A1/A2 WaveNet
  captures, including Full and Lite submodels in A2 containers. A band-limited
  streaming converter handles different capture and host rates. Models without a
  declared rate use 48 kHz. Model rates are 32–384 kHz and host rates are
  8–384 kHz, in integer Hz. The loader validates the dimensions and weights and
  accepts captures up to 16 MiB with at most 32,768 samples of lookback.
  Conditioned, grouped, gated and FiLM WaveNets and post-stack heads are outside
  the supported set.
- RTNeural runs a compact LSTM at a fixed control rate for optical attack and
  program-dependent recovery. Its coefficients model an optical envelope with
  a fast and a slow release. The model uses analytic calibration and needs no
  external weight files.
- `StudioVocalStretch.h` exposes Signalsmith Stretch for joint mono/stereo
  processing. The streaming API reports both latency values in frames and
  accepts different input and output lengths. The offline renderer follows a
  [Release 3 WarpMap](../../SPEC_V3.md#3-studio-stretch-cli-и-warpmap) with continuous
  state and compensates both latency values. It also accepts a source-time
  pitch and formant trajectory for Pitch Editor previews.
- `StudioVocalPreset.h` validates the full
  [Release 3 v1 preset](../../SPEC_V3.md#2-studiohubpresetjson) and prepares the
  same chain for Vocal Strip AU and the reference renderer. Each dynamic
  section links stereo gain reduction. The multiband compressor uses
  phase-compensated Linkwitz–Riley fourth-order crossovers.

Run the tests and render with the Release 3 flags.

```sh
swift test --package-path Packages/StudioVocalDSP
swift run --package-path Packages/StudioVocalDSP -c release studio-stretch-cli \
  --input input.wav --output output.wav --warp-map anchors.json --vocal-mode \
  --pitch-semitones -2 --formant-factor 1.1 --tonality-limit 8000
swift run --package-path Packages/StudioVocalDSP -c release studio-preset-render-cli \
  --input input.wav --preset reference-fit.json --output rendered.wav
```

Stretch also accepts the original positional form with a duration factor.

```sh
swift run --package-path Packages/StudioVocalDSP -c release studio-stretch-cli \
  input.wav output.wav --time 1.2 --semitones -2
```

Both commands write 32-bit float WAV at the input rate and channel count. Use a
fresh output path. The preset renderer compensates the fixed AU latency and
includes the preset’s tail. Core Audio must be able to represent each PCM buffer
on its own. StudioHub's Worker monitors the combined physical footprint during
job renders.

### Saturation model slots

Each registered folder has `manifest.json` with `id`, `mode`, `sample_rate_hz`,
`artifact`, `sha256`, `license` and `license_tier`. Put the artifact alongside
the manifest. Vocal Strip uses `vocal_models/<id>/` in App Group. Set
`STUDIOHUB_SSD_ROOT` for the offline renderer to use
`models/vocal_strip_rt/<id>/` on the SSD. The artifact must match the declared
SHA-256 and sample rate.

`nam_a2` accepts native-rate NAM A2 WaveNet weights. A compatible A2 container
uses its last, full-size submodel. `rtneural_s4d` loads a single-feature causal
S4D kernel with up to 64 complex modes and an independent state per audio channel.
Export one feature’s `log_dt`, direct term `D`, and coefficient vectors
`log_A_real`, `A_imag` and complex `C` to the JSON format below. Use `linear`
or `tanh` for the output activation. The loader checks that the modes are
stable and within a 12-second decay budget. [S4D kernel](https://github.com/state-spaces/s4/blob/main/models/s4/s4d.py)

```json
{
  "format": "s4d-kernel-v1",
  "log_dt": -5.298317366548036,
  "direct": 0.4,
  "activation": "tanh",
  "modes": [
    {"log_a_real": 0.6931471805599453, "a_imag": 0.3, "c_real": 0.8, "c_imag": -0.1}
  ]
}
```

Upstream revisions and licenses are in `Sources/CStudioVocalDSP/Vendor/`.
