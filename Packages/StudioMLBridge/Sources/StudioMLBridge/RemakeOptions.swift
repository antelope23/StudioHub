import Foundation

public enum RemakeHookBars: Int, CaseIterable, Sendable {
    case eight = 8
    case sixteen = 16
}

public struct RemakeSourceMetadata: Equatable, Sendable {
    public struct Segment: Encodable, Equatable, Sendable {
        public let startSeconds: Double
        public let endSeconds: Double
        public let label: String

        public init(startSeconds: Double, endSeconds: Double, label: String) {
            self.startSeconds = startSeconds
            self.endSeconds = endSeconds
            self.label = label
        }
    }

    public let title: String?
    public let bpm: Double?
    public let key: String?
    public let segments: [Segment]

    public var chorus: Segment? {
        segments.first { $0.label.caseInsensitiveCompare("chorus") == .orderedSame }
    }

    public init(title: String? = nil, bpm: Double? = nil, key: String? = nil, segments: [Segment] = []) {
        self.title = title
        self.bpm = bpm.flatMap { (30...300).contains($0) ? $0 : nil }
        self.key = key
        self.segments = segments.filter {
            $0.startSeconds.isFinite && $0.startSeconds >= 0 && $0.endSeconds.isFinite && $0.endSeconds > $0.startSeconds
        }
    }
}

public struct RemakeOptions: Encodable, Sendable {
    public let scope: RemakeScope
    public let hookBars: RemakeHookBars?
    public let metadata: RemakeSourceMetadata?

    public init(scope: RemakeScope, hookBars: RemakeHookBars? = nil, metadata: RemakeSourceMetadata? = nil) {
        self.scope = scope
        self.hookBars = scope == .hookLoop ? hookBars : nil
        self.metadata = metadata
    }

    public func encode(to encoder: any Encoder) throws {
        struct Options: Encodable {
            let scope: RemakeScope
            let bars: Int?
            let bpm: Double?
            let key: String?
            let segments: [RemakeSourceMetadata.Segment]?
            let track_title: String?
            let use_chorus_range: Bool?
        }
        let useChorus = scope == .hookLoop && hookBars == nil && metadata?.chorus != nil
        try Options(scope: scope, bars: hookBars?.rawValue, bpm: metadata?.bpm, key: metadata?.key,
                    segments: metadata?.segments, track_title: metadata?.title,
                    use_chorus_range: useChorus ? true : nil).encode(to: encoder)
    }
}
