# StudioHub Vocal Strip AUv3

Logic lists the effect as **StudioHub → Vocal Strip**. The Audio Component ID is
`aufx / STVS / STHB`. The StudioHub scheme builds and embeds both Audio Units.
Vocal Strip accepts matching mono or stereo Float32 input and output and reports a
fixed latency at a given sample rate, including in bypass. At 48 kHz the alignment
budget is 97 samples, about 2.02 ms.

## Shared files

The bundle reads the macOS App Group under
`~/Library/Group Containers/<TeamID>.com.studiohub.shared/`. The directory names
are relative to that container. Reinsert the AU after adding or renaming files so
the host gets the current selector labels.

- Put mono A1/A2 WaveNet `.nam` captures in `nam_profiles/`. The same model runs
  independently on the left and right channels. An A2 container defaults to its
  full-size model. NAM metadata sets input and output calibration against a
  +18 dBu reference at digital full scale. A file without level metadata uses
  unity calibration. Use Input Gain to change drive and Output Gain to match level.
- Put [Release 3 v1 presets](../../SPEC_V3.md#2-studiohubpresetjson) with scope
  `vocal` in `vocal_presets/<id>.json` and scope `mix` in `presets/<id>.json`.
  Select the preset by its display name. The AU uses the full v1 signal chain
  with its own input and output gains. Mixer presets can use all six EQ bands
  and the multiband compressor, effects and model saturation. Registered
  [saturation models](../../Packages/StudioVocalDSP/README.md#saturation-model-slots)
  live in `vocal_models/<id>/`. The Meter AU uses `presets/state.json`.
- Select **Manual** to use the original continuous controls. Legacy knob presets
  in `vocal_presets/` apply their listed settings to those controls. Values use
  dB for gains and percentages for the other controls. Sessions save the knobs
  and identify preset and capture selectors by their shared paths.

```json
{
  "version": 1,
  "name": "Bright Lead",
  "parameters": {
    "inputGain": 0,
    "outputGain": -1,
    "peakReduction": 42,
    "optoGain": 1.5,
    "optoMix": 70,
    "dynEQ": 50,
    "deEsser": 40,
    "transient": -12
  }
}
```

The AU prepares a saved preset or capture before the first render block. The
preset and capture selectors load their files on the control queue and publish
prepared state at block boundaries. When a preset fails validation, playback
continues with the last valid preset.

The audio render block calculates stereo phase correlation and input and output
peaks with preallocated buffers and lock-free atomics. The control queue connects
to the host through the App Group socket. It maps the shared meter segment and
falls back to the App Group file mapping when the App Sandbox denies POSIX shm
access. [Release 3 meter IPC](../../SPEC_V3.md#5-auv3-app-sandbox-и-rt-ipc)

## Validate

```sh
xcodebuild -project StudioHub.xcodeproj -scheme StudioHub -configuration Debug build
Scripts/validate_vocal_auv3.sh /path/to/StudioHub.app
```

The script verifies the extension's signature, registers that extension and runs
`auval -strict -v aufx STVS STHB`. Omit the path to validate an already registered
instance.
