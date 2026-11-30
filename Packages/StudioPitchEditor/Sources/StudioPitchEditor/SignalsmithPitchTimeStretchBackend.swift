import CStudioVocalDSP

/// Renders local previews and note auditions with the shared Signalsmith engine.
public struct SignalsmithPitchTimeStretchBackend: PitchTimeStretchBackend {
    public init() {}

    public func render(_ audio: PitchAudio, plan: PitchRenderPlan, outputFrames: Range<Int>) throws -> [Float] {
        guard outputFrames.lowerBound >= 0, outputFrames.upperBound <= plan.timing.outputFrameCount,
              !outputFrames.isEmpty else { throw PitchEditorError.invalidRenderRange }
        try Task.checkCancellation()

        let anchors = plan.warpMap.anchors.map { anchor in
            let kind: StudioVocalWarpKind = switch anchor.kind {
            case .breath: STUDIO_VOCAL_BREATH
            case .consonant: STUDIO_VOCAL_CONSONANT
            case .vowel: STUDIO_VOCAL_VOWEL
            }
            return StudioVocalWarpAnchor(src_sec: anchor.sourceSeconds, dst_sec: anchor.destinationSeconds, kind: kind)
        }
        let trajectory = zip(plan.pitchCurve.points, plan.controls).map { pitch, control in
            StudioVocalStretchPoint(src_sec: pitch.sourceSeconds, semitones: pitch.semitones,
                                   formant_semitones: control.formantSemitones)
        }
        let options = StudioVocalWarpOptions(
            pitch_semitones: 0, tonality_limit_hz: plan.tonalityLimitHz, formant_factor: 1, vocal_mode: plan.vocalMode
        )
        var samples = [Float](repeating: 0, count: outputFrames.count)
        let success = audio.samples.withUnsafeBufferPointer { input in
            samples.withUnsafeMutableBufferPointer { output in
                studio_vocal_warp_render(
                    audio.sampleRate, 1, options, anchors, anchors.count, trajectory, trajectory.count,
                    input.baseAddress, input.count, output.baseAddress, outputFrames.lowerBound, output.count,
                    { Task.isCancelled }
                )
            }
        }
        try Task.checkCancellation()
        guard success else { throw PitchEditorError.invalidBackendOutput }
        return samples
    }
}
