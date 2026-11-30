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
- Put version 1 JSON files in `vocal_presets/`. A preset changes the listed knobs.
  Values use dB for gain and percentages for the other controls. Names are
  case-sensitive. Sessions save the knobs and look up both selectors by filename.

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

The saved capture is prepared before a render pass begins. Capture changes
are prepared on the control queue even with the editor closed. The profile
selector is a non-real-time parameter because it can initiate a file load.
The audio path fades between the aligned dry and model signals when a profile
becomes ready. The stereo phase meter reads a bounded mailbox from an auxiliary
thread that joins the host workgroup provided by the render context observer.
The observer transfers a Mach send right on context changes, which involves
the kernel's IPC-space lock. The audio render block uses preallocated buffers
and atomics. Workgroup join and leave run on the meter thread.

## Validate

```sh
xcodebuild -project StudioHub.xcodeproj -scheme StudioHub -configuration Debug build
Scripts/validate_vocal_auv3.sh /path/to/StudioHub.app
```

The script verifies the extension's signature, registers that extension and runs
`auval -strict -v aufx STVS STHB`. Omit the path to validate an already registered
instance.
