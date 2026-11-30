import Foundation

/// The Release 3 wire format is a bare JSON array of source/destination anchors.
public struct WarpMap: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case vowel, consonant, breath }

    public struct Anchor: Codable, Equatable, Sendable {
        public let sourceSeconds: Double
        public let destinationSeconds: Double
        public let kind: Kind

        public init(sourceSeconds: Double, destinationSeconds: Double, kind: Kind) {
            self.sourceSeconds = sourceSeconds
            self.destinationSeconds = destinationSeconds
            self.kind = kind
        }

        private enum CodingKeys: String, CodingKey {
            case sourceSeconds = "src_sec"
            case destinationSeconds = "dst_sec"
            case kind
        }

        public init(from decoder: Decoder) throws {
            guard try decoder.container(keyedBy: WireKey.self).allKeys.count == 3 else {
                throw PitchEditorError.invalidWarpMap
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                sourceSeconds: try values.decode(Double.self, forKey: .sourceSeconds),
                destinationSeconds: try values.decode(Double.self, forKey: .destinationSeconds),
                kind: try values.decode(Kind.self, forKey: .kind)
            )
        }
    }

    public struct SampleAnchor: Equatable, Sendable {
        public let sourceFrame: Int
        public let destinationFrame: Int
        public let kind: Kind
    }

    public struct SampleMap: Equatable, Sendable {
        public let anchors: [SampleAnchor]
        public var outputFrameCount: Int { anchors[anchors.count - 1].destinationFrame }

        /// Returns nil outside the mapped source interval, including leading output silence.
        public func sourceFrame(atDestinationFrame frame: Double) -> Double? {
            interpolate(frame, on: \.destinationFrame, returning: \.sourceFrame)
        }

        public func destinationFrame(atSourceFrame frame: Double) -> Double? {
            interpolate(frame, on: \.sourceFrame, returning: \.destinationFrame)
        }

        private func interpolate(
            _ frame: Double, on axis: KeyPath<SampleAnchor, Int>, returning result: KeyPath<SampleAnchor, Int>
        ) -> Double? {
            guard frame >= Double(anchors[0][keyPath: axis]),
                  frame <= Double(anchors[anchors.count - 1][keyPath: axis]) else { return nil }
            let next = anchors.firstIndexAfter { Double($0[keyPath: axis]) <= frame }
            let left = anchors[next - 1]
            guard next < anchors.count else { return Double(left[keyPath: result]) }
            let right = anchors[next]
            let fraction = (frame - Double(left[keyPath: axis])) / Double(right[keyPath: axis] - left[keyPath: axis])
            return Double(left[keyPath: result]) + fraction * Double(right[keyPath: result] - left[keyPath: result])
        }
    }

    public let anchors: [Anchor]

    public init(_ anchors: [Anchor]) throws {
        guard anchors.count >= 2, anchors[anchors.count - 2].kind == anchors[anchors.count - 1].kind else {
            throw PitchEditorError.invalidWarpMap
        }
        var previousSource = -1.0
        var previousDestination = -1.0
        for anchor in anchors {
            guard anchor.sourceSeconds.isFinite, anchor.destinationSeconds.isFinite,
                  anchor.sourceSeconds >= 0, anchor.destinationSeconds >= 0,
                  anchor.sourceSeconds > previousSource, anchor.destinationSeconds > previousDestination else {
                throw PitchEditorError.invalidWarpMap
            }
            previousSource = anchor.sourceSeconds
            previousDestination = anchor.destinationSeconds
        }
        self.anchors = anchors
    }

    public init(from decoder: Decoder) throws {
        try self.init([Anchor](from: decoder))
    }

    public func encode(to encoder: Encoder) throws {
        try anchors.encode(to: encoder)
    }

    public func sampleMap(sampleRate: Double, sourceFrameCount: Int) throws -> SampleMap {
        guard sampleRate.isFinite, sampleRate > 0, sourceFrameCount > 0 else {
            throw PitchEditorError.invalidWarpMap
        }
        let duration = Double(sourceFrameCount) / sampleRate
        var sampleAnchors: [SampleAnchor] = []
        sampleAnchors.reserveCapacity(anchors.count)
        for anchor in anchors {
            guard anchor.sourceSeconds <= duration,
                  let src = sampleFrame(at: anchor.sourceSeconds, sampleRate: sampleRate),
                  let dst = sampleFrame(at: anchor.destinationSeconds, sampleRate: sampleRate),
                  src <= sourceFrameCount,
                  src > (sampleAnchors.last?.sourceFrame ?? -1),
                  dst > (sampleAnchors.last?.destinationFrame ?? -1) else {
                throw PitchEditorError.invalidWarpMap
            }
            sampleAnchors.append(SampleAnchor(sourceFrame: src, destinationFrame: dst, kind: anchor.kind))
        }
        return SampleMap(anchors: sampleAnchors)
    }
}

func sampleFrame(at seconds: Double, sampleRate: Double) -> Int? {
    Int(exactly: (seconds * sampleRate).rounded(.toNearestOrAwayFromZero))
}

struct WireKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init?(intValue: Int) { return nil }
    init(stringValue: String) { self.stringValue = stringValue }
}

extension RandomAccessCollection where Index == Int {
    /// Binary search over the true prefix of a sorted collection.
    func firstIndexAfter(_ isInPrefix: (Element) -> Bool) -> Int {
        var lower = startIndex
        var upper = endIndex
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if isInPrefix(self[mid]) { lower = mid + 1 } else { upper = mid }
        }
        return lower
    }
}
