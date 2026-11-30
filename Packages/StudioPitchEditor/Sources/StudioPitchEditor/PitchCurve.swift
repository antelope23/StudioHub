import Foundation

/// A piecewise-linear semitone offset on the original WAV timeline.
public struct PitchCurve: Codable, Equatable, Sendable {
    public struct Point: Codable, Equatable, Sendable {
        public let sourceSeconds: Double
        public let semitones: Double

        public init(sourceSeconds: Double, semitones: Double) {
            self.sourceSeconds = sourceSeconds
            self.semitones = semitones
        }

        private enum CodingKeys: String, CodingKey {
            case sourceSeconds = "src_sec"
            case semitones
        }

        public init(from decoder: Decoder) throws {
            guard try decoder.container(keyedBy: WireKey.self).allKeys.count == 2 else {
                throw PitchEditorError.invalidPitchCurve
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                sourceSeconds: try values.decode(Double.self, forKey: .sourceSeconds),
                semitones: try values.decode(Double.self, forKey: .semitones)
            )
        }
    }

    public let points: [Point]

    public init(_ points: [Point]) throws {
        guard points.first?.sourceSeconds == 0 else { throw PitchEditorError.invalidPitchCurve }
        var previous = -1.0
        for point in points {
            guard point.sourceSeconds.isFinite, point.sourceSeconds > previous, point.semitones.isFinite else {
                throw PitchEditorError.invalidPitchCurve
            }
            previous = point.sourceSeconds
        }
        self.points = points
    }

    public init(from decoder: Decoder) throws { try self.init([Point](from: decoder)) }
    public func encode(to encoder: Encoder) throws { try points.encode(to: encoder) }

    public func semitones(atSourceSeconds seconds: Double) -> Double {
        let next = points.firstIndexAfter { $0.sourceSeconds <= seconds }
        guard next > 0 else { return points[0].semitones }
        let left = points[next - 1]
        guard next < points.count else { return left.semitones }
        let right = points[next]
        let fraction = (seconds - left.sourceSeconds) / (right.sourceSeconds - left.sourceSeconds)
        return left.semitones * (1 - fraction) + right.semitones * fraction
    }
}
