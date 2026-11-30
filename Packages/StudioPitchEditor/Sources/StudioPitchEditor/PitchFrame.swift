import Foundation

public struct PitchFrame: Codable, Equatable, Sendable {
    public let time: Double
    public let f0Hz: Double
    public let confidence: Double

    public init(time: Double, f0Hz: Double, confidence: Double) {
        self.time = time
        self.f0Hz = confidence < 0.5 ? 0 : f0Hz
        self.confidence = confidence
    }

    public var isVoiced: Bool { confidence >= 0.5 && f0Hz.isFinite && f0Hz > 0 }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            time: try values.decode(Double.self, forKey: .time),
            f0Hz: try values.decode(Double.self, forKey: .f0Hz),
            confidence: try values.decode(Double.self, forKey: .confidence)
        )
    }

    var midiPitch: Double { 69 + 12 * (log2(f0Hz) - log2(440)) }
}
