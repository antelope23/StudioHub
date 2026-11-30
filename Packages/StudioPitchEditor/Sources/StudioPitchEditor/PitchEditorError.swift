import Foundation

public enum PitchEditorError: LocalizedError, Equatable, Sendable {
    case invalidAudio
    case invalidContour
    case invalidAnalysisConfiguration
    case invalidWarpMap
    case invalidPitchCurve
    case invalidRenderRange
    case invalidBackendOutput
    case previewPlaybackFailed
    case neuralBounceNotNeeded
    case missingSourceWAV
    case sourceWAVChanged
    case invalidBounceLocation

    public var errorDescription: String? {
        switch self {
        case .invalidAudio:
            "Provide nonempty mono PCM audio with a valid sample rate."
        case .invalidContour:
            "The pitch contour contains invalid values or frame times."
        case .invalidAnalysisConfiguration:
            "Pitch hold must be a finite, nonnegative number of milliseconds."
        case .invalidWarpMap:
            "The warp map must have increasing source and destination anchors on the sample grid."
        case .invalidPitchCurve:
            "The pitch curve must start at zero and contain finite values on the source timeline."
        case .invalidRenderRange:
            "The preview range or render settings are invalid for this clip."
        case .invalidBackendOutput:
            "The preview backend returned invalid audio or an unexpected number of frames."
        case .previewPlaybackFailed:
            "The audio output could not start preview playback."
        case .neuralBounceNotNeeded:
            "HQ Neural Bounce is available for shifts greater than two semitones."
        case .missingSourceWAV:
            "Open the original WAV before exporting an HQ Neural Bounce."
        case .sourceWAVChanged:
            "The original WAV changed. Reopen the take before exporting."
        case .invalidBounceLocation:
            "The bounce files must be staged on the configured StudioHub SSD."
        }
    }
}
