# StudioAudioCapture

Merge [AudioCaptureUsageDescription.plist](AudioCaptureUsageDescription.plist)
into the host application's Info.plist before calling `ProcessTapEngine.start()`.
macOS uses the host application's description when it asks for system audio
recording permission.

Start the engine with `try await engine.start()` and use `await engine.status()`
to inspect reconnects, sample-rate verification and the zero-stream watchdog.
The watchdog reports missing PCM and sustained silence separately. An active
audio process can still produce silence after granting permission.

The host can read `meteringSnapshot()` on its display cadence and use
`liveMusicSnapshot()` for key and BPM. Select the EDMA or BGATE profile when
initializing the engine. Their profile weights were digitized from Figure 2
of [Faraldo, Jordà and Herrera (AES 2017)](https://mtg.upf.edu/system/files/publications/aes_FARALDO_cameraReady.pdf).

`exportShadowPlay()` writes up to 60 seconds of stereo Float32 WAV to the
external SSD specified by `STUDIOHUB_SSD_ROOT`. The host can pass an explicit
external SSD directory instead. Retain the registration returned by
`registerShadowPlayHotKey()` to enable global **⌘⇧S** export.

Create a `DAWRecordingMonitor(setMLJobsPaused:)` with the background ML worker
scheduler's pause callback, then call `await monitor.start()`. The monitor runs
independently of the tap. It releases the recording pause when the DAW closes
its active inputs or when the host stops the monitor. The default bundle IDs
cover the installed variants of Logic Pro, and callers can supply other DAW
bundle IDs. Core Audio reports input I/O, so a track with input monitoring
enabled also holds the pause.
