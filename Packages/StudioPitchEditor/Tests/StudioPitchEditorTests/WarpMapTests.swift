import Foundation
import Testing
import StudioPitchEditor

struct WarpMapTests {
    @Test func specMapRoundTripsAndHasIdenticalTimingAtSupportedRates() throws {
        let json = """
        [
          {"src_sec":0,"dst_sec":0,"kind":"consonant"},
          {"src_sec":0.09,"dst_sec":0.09,"kind":"vowel"},
          {"src_sec":2.70,"dst_sec":2.55,"kind":"breath"},
          {"src_sec":3,"dst_sec":2.85,"kind":"breath"}
        ]
        """
        let map = try JSONDecoder().decode(WarpMap.self, from: Data(json.utf8))
        let encoded = try JSONEncoder().encode(map)
        let firstObject = try #require((JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])?.first)
        #expect(Set(firstObject.keys) == ["src_sec", "dst_sec", "kind"])
        #expect(try JSONDecoder().decode(WarpMap.self, from: encoded) == map)
        for rate in [44_100.0, 48_000.0, 96_000.0] {
            let timing = try map.sampleMap(sampleRate: rate, sourceFrameCount: Int(3 * rate))
            #expect(timing.outputFrameCount == Int((2.85 * rate).rounded()))
            let breath = try #require(timing.destinationFrame(atSourceFrame: (2.70 * rate).rounded()))
            #expect(abs(breath - (2.55 * rate).rounded()) < 1e-8)
            let middle = try #require(timing.sourceFrame(atDestinationFrame: (breath + Double(timing.outputFrameCount)) / 2))
            #expect(abs(middle - 2.85 * rate) < 1e-8)
        }
    }

    @Test func mapPreservesLeadingSilenceTrimsAndRoundsHalfUp() throws {
        let map = try WarpMap([
            .init(sourceSeconds: 0.00025, destinationSeconds: 0.00025, kind: .consonant),
            .init(sourceSeconds: 0.00075, destinationSeconds: 0.00125, kind: .consonant),
        ])
        let timing = try map.sampleMap(sampleRate: 10_000, sourceFrameCount: 10)
        #expect(timing.outputFrameCount == 13)
        #expect(timing.sourceFrame(atDestinationFrame: 2) == nil)
        #expect(timing.sourceFrame(atDestinationFrame: 3) == 3)
        #expect(timing.destinationFrame(atSourceFrame: 0) == nil)
    }

    @Test func rejectsNoncanonicalAndCollapsedAnchors() throws {
        for json in [
            #"[{"src_sec":0,"dst_sec":0,"kind":"vowel","extra":0},{"src_sec":1,"dst_sec":1,"kind":"vowel"}]"#,
            #"[{"src_sec":0,"dst_sec":1,"kind":"vowel"},{"src_sec":1,"dst_sec":0,"kind":"vowel"}]"#,
            #"[{"src_sec":0,"dst_sec":0,"kind":"vowel"},{"src_sec":1,"dst_sec":1,"kind":"breath"}]"#,
        ] {
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(WarpMap.self, from: Data(json.utf8))
            }
        }
        let map = try WarpMap([
            .init(sourceSeconds: 0, destinationSeconds: 0, kind: .breath),
            .init(sourceSeconds: 0.000001, destinationSeconds: 0.1, kind: .breath),
        ])
        #expect(throws: PitchEditorError.invalidWarpMap) {
            try map.sampleMap(sampleRate: 48_000, sourceFrameCount: 48_000)
        }
    }

    @Test func shiftCurveIsLinearOnSourceTimeAndHoldsLastValue() throws {
        let curve = try PitchCurve([
            .init(sourceSeconds: 0, semitones: 0), .init(sourceSeconds: 0.4, semitones: -2),
        ])
        #expect(curve.semitones(atSourceSeconds: 0.2) == -1)
        #expect(curve.semitones(atSourceSeconds: 1.5) == -2)
        #expect(throws: PitchEditorError.invalidPitchCurve) {
            try PitchCurve([.init(sourceSeconds: 1, semitones: 0)])
        }
    }
}
