# StudioVocalDSP

The Swift package exposes the C modules in `CStudioVocalDSP` and the
`studio-stretch-cli` executable.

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
  processing. The 50 ms window and 15 ms interval scale with sample rate.
  The streaming API reports input and output latency in frames and accepts
  different input and output lengths. The offline helper compensates latency
  and flushes the last hop.

Run the tests and invoke the CLI with a time factor and a pitch shift in semitones.

```sh
swift test --package-path Packages/StudioVocalDSP
swift run --package-path Packages/StudioVocalDSP -c release studio-stretch-cli \
  input.wav output.wav --time 1.2 --semitones -2
```

The executable writes floating-point WAV at the source sample rate. It caps
decoded input and output PCM at 1 GiB combined. Use `--help` for tonality and formant
controls. Upstream revisions and licenses are in
`Sources/CStudioVocalDSP/Vendor/`.
