import Foundation
@testable import StudioLibrary
import Testing

@Test func doublesTempoAtBothEdgesOfTheHalfTimeZone() throws {
    for (bpm, expected) in [(65.0, 130.0), (72.5, 145.0), (88.0, 176.0)] {
        let tempo = try #require(BeatTempo.detect(bpm: bpm, onsetDensity: 3.1, rms: 0.41, danceability: 0.56))
        #expect(tempo.isHalfTimeCandidate)
        #expect(tempo.bpm() == expected)
        #expect(tempo.bpm(useHalfSpeed: true) == bpm)
    }
}

@Test func requiresEveryHalfTimeThreshold() throws {
    let cases: [(bpm: Double, onsetDensity: Double?, rms: Double, danceability: Double)] = [
        (64.99, 4, 0.5, 0.6),
        (88.01, 4, 0.5, 0.6),
        (74, 3, 0.5, 0.6),
        (74, nil, 0.5, 0.6),
        (74, 4, 0.4, 0.6),
        (74, 4, 0.5, 0.55),
        (74, .infinity, 0.5, 0.6),
    ]
    for item in cases {
        let tempo = try #require(BeatTempo.detect(
            bpm: item.bpm, onsetDensity: item.onsetDensity, rms: item.rms, danceability: item.danceability))
        #expect(!tempo.isHalfTimeCandidate)
        #expect(tempo.bpm() == item.bpm)
    }
    #expect(BeatTempo.detect(bpm: .nan, onsetDensity: 4, rms: 0.5, danceability: 0.6) == nil)
}

@Test func dropSnapsToTheStrongestEligibleSectionDownbeat() {
    let structure = BeatStructure(bpm: 140, beats: [], downbeats: [8, 16, 24], segments: [
        BeatSegment(startSeconds: 7.8, endSeconds: 14, label: "Verse"),
        BeatSegment(startSeconds: 16.2, endSeconds: 23, label: "chorus"),
        BeatSegment(startSeconds: 24, endSeconds: 30, label: "bridge"),
    ])
    let frames = energyFrames { time in
        if (8..<10).contains(time) { return 0.08 }
        if (16..<18).contains(time) { return 0.2 }
        if time >= 24 { return 0.3 }
        return 0.01
    }
    #expect(BeatDropDetector.detect(structure: structure, subBass: frames) == 16)
}

@Test func dropRejectsSustainedBassAndOffGridSections() {
    let chorus = BeatSegment(startSeconds: 8, endSeconds: 20, label: "chorus")
    let onGrid = BeatStructure(bpm: 74, beats: [], downbeats: [8], segments: [chorus])
    let offGrid = BeatStructure(bpm: 74, beats: [], downbeats: [6, 10], segments: [chorus])

    #expect(BeatDropDetector.detect(structure: onGrid, subBass: energyFrames { _ in 0.12 }) == nil)
    #expect(BeatDropDetector.detect(structure: onGrid, subBass: energyFrames { time in
        (8.0..<8.1).contains(time) ? 0.04 : 0.01
    }) == nil)
    #expect(BeatDropDetector.detect(structure: onGrid, subBass: energyFrames { time in
        time >= 8.6 ? 0.2 : 0.01
    }) == nil)
    #expect(BeatDropDetector.detect(structure: offGrid, subBass: energyFrames { time in
        time >= 10 ? 0.2 : 0.01
    }) == nil)
}

@Test(.timeLimit(.minutes(1))) func indexerPersistsDropAndHalfSpeedSelectionAcrossReanalysis() async throws {
    try await withTestDirectory { root in
        let library = try BeatLibrary(ssdRoot: root)
        let file = root.appending(path: "triple.wav")
        try Data([0]).write(to: file)
        let (events, continuation) = AsyncStream.makeStream(of: BeatIndexEvent.self)
        defer { continuation.finish() }
        let indexer = BeatIndexer(library: library, analyzer: FixtureHalfTimeAnalyzer()) {
            continuation.yield($0)
        }

        await indexer.enqueue([file], mode: .balanced)
        var results = events.makeAsyncIterator()
        let first = try #require(await results.next())
        guard case let .indexed(track) = first else {
            Issue.record("Indexing failed: \(first)")
            return
        }
        let id = try #require(track.id)
        #expect(track.bpm == 148)
        #expect(track.tempo?.detectedBPM == 74)
        #expect(track.dropSeconds == 8)

        let halfSpeed = try #require(try await library.setHalfSpeed(true, for: id))
        #expect(halfSpeed.bpm == 74)
        #expect(halfSpeed.usesHalfSpeed)

        await indexer.enqueue([file], mode: .ultra, priority: .interactive)
        _ = try #require(await results.next())
        let stored = try #require(try await library.track(atPath: file.path))
        #expect(stored.analysisMode == .ultra)
        #expect(stored.bpm == 74)
        #expect(stored.dropSeconds == 8)
        #expect(try await library.setHalfSpeed(false, for: id)?.bpm == 148)
    }
}

private func energyFrames(_ amplitude: (Double) -> Double) -> [SubBassFrame] {
    (0..<300).map { index in
        let time = (Double(index) + 0.5) / 10
        return SubBassFrame(timeSeconds: time, rms: amplitude(time))
    }
}

private struct FixtureHalfTimeAnalyzer: BeatAnalyzing {
    func analyze(_ url: URL, mode: BeatAnalysisMode) async throws -> BeatAnalysis {
        BeatAnalysis(
            structure: BeatStructure(bpm: 74, beats: [], downbeats: [8], segments: [
                BeatSegment(startSeconds: 8.1, endSeconds: 15, label: "chorus"),
            ]),
            audio: BeatAudioAnalysis(
                durationSeconds: 30, musicalKey: nil, keyStrength: nil, bitrateKbps: nil, isClipped: false,
                onsetDensity: 4, rms: 0.5, danceability: 0.7,
                subBass: energyFrames { $0 >= 8 ? 0.12 : 0.01 }))
    }
}
