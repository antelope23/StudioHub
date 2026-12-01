# StudioPitchEditor

macOS 15+ Swift package for editing the pitch and timing of a mono vocal take. It uses Apple frameworks and the shared Signalsmith backend in `StudioVocalDSP`.

```swift
import StudioPitchEditor

let document = try await Task.detached(priority: .userInitiated) {
    try PitchEditorDocument.openWAV(at: vocalWAV, swiftF0JSON: contourURL)
}.value

// Create the session and view on the main actor.
let key = beatFinderKey.flatMap { PitchKey(beatFinderKey: $0) } ?? .chromatic
let session = PitchEditorSession(document: document, key: key)
let editor = PitchEditorView(session: session, ssdRoot: studioHubSSD, onNeuralBounce: submitBounce)
```

Pass `nil` for `swiftF0JSON` to run the Accelerate-backed YIN detector. SwiftF0 JSON can contain parallel `timestamps`, `pitch_hz` and `confidence` arrays from `PitchResult`, or an array of `PitchFrame` objects. Timestamps are seconds from the start of the WAV. Confidence below 0.5 clears the frame's F0 and splits the voiced region. `PitchContourAnalyzer(pitchHoldMilliseconds:)` controls how long a pitch change must persist before it becomes a new note. The default is 45 ms. [SwiftF0 API](https://github.com/lars76/swift-f0#api-reference) · [YIN paper](https://doi.org/10.1121/1.1458024).

Drag a note vertically to transpose. Hold Option for continuous pitch. Drag an edge to adjust timing. Adjacent notes share an edge. Snap to Key applies to the selection or to all unlocked notes when there is no selection. The trace follows the measured F0 through the current pitch and timing changes.

## Preview and bounce contracts

- `PitchTimeStretchBackend` receives validated source-time pitch and formant curves and the absolute destination frame range to render. `PitchRenderEngine()` uses `SignalsmithPitchTimeStretchBackend()` by default. Hosts can also pass it explicitly with `PitchRenderEngine(backend:)` or choose `LocalPitchPreviewBackend()` for pitch-synchronous overlap-add. Analysis, rendering and file export run outside audio callbacks.
- The `WarpMap` JSON is the Release 3 anchor array. `sampleMap(sampleRate:sourceFrameCount:)` validates the shared half-up rounding rules, trims and leading silence. The map's final destination anchor gives the exact full render length. `PitchCurve` is the source-time semitone trajectory passed to the backend and to the Worker.
- For a voiced shift above two semitones in either direction, HQ Neural Bounce stages an unchanged WAV copy, target F0, pitch trajectory and warp map together on the supplied SSD under `tmp/pitch_editor/<id>/`. The target F0 keeps the source timestamps and confidence. Formant and gain controls apply to local preview.
- `NeuralPitchBounceRequest.ndjsonLine()` encodes the V3 `pitch_editor` request with `options.pitch_curve`, `options.warp_map`, `options.modified_f0` and, when selected, the normalized `options.key`. The integration callback can submit the request and own the staged directory through job completion.

From the repository root, run `swift test --package-path Packages/StudioPitchEditor`.
