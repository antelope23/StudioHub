import Foundation

public enum PitchEditorError: LocalizedError, Equatable, Sendable {
    case invalidAudio
    case invalidContour
    case invalidAnalysisConfiguration

    public var errorDescription: String? {
        switch self {
        case .invalidAudio:
            "Provide nonempty mono PCM audio with a valid sample rate."
        case .invalidContour:
            "The pitch contour contains invalid values or frame times."
        case .invalidAnalysisConfiguration:
            "Pitch hold must be a finite, nonnegative number of milliseconds."
        }
    }
}
