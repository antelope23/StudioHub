import Foundation

public struct BeatSection: Equatable, Sendable {
    public let segment: BeatSegment
    public let title: String

    public static func numbered(_ segments: [BeatSegment]) -> [Self] {
        let totals = segments.reduce(into: [String: Int]()) { counts, segment in
            counts[segment.label.lowercased(), default: 0] += 1
        }
        var occurrences: [String: Int] = [:]
        return segments.map { segment in
            let label = segment.label.lowercased()
            let title = segment.label.capitalized
            guard totals[label, default: 0] > 1 else { return Self(segment: segment, title: title) }
            occurrences[label, default: 0] += 1
            return Self(segment: segment, title: "\(title) \(occurrences[label, default: 0])")
        }
    }
}

extension BeatSegment {
    static func coalesced(_ segments: [Self]) -> [Self] {
        let ordered = segments.filter {
            $0.startSeconds.isFinite && $0.endSeconds.isFinite && $0.startSeconds >= 0 && $0.endSeconds > $0.startSeconds
        }.sorted { $0.startSeconds < $1.startSeconds }
        var result: [Self] = []
        for segment in ordered {
            let label = segment.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            if let previous = result.last, previous.label.caseInsensitiveCompare(label) == .orderedSame,
               segment.startSeconds <= previous.endSeconds + 0.000_001 {
                result[result.count - 1] = Self(startSeconds: previous.startSeconds,
                    endSeconds: max(previous.endSeconds, segment.endSeconds), label: previous.label)
            } else {
                result.append(Self(startSeconds: segment.startSeconds, endSeconds: segment.endSeconds, label: label))
            }
        }
        return result
    }
}
