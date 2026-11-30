import Foundation
@testable import StudioLibrary
import Testing

@Test(.timeLimit(.minutes(1))) func interactiveBeatsMoveAheadOfBackgroundQueue() async throws {
    try await withTestDirectory { root in
        let library = try BeatLibrary(ssdRoot: root)
        let files = try ["first.wav", "second.wav", "priority.wav", "last.wav"].map { name in
            let url = root.appending(path: name)
            try Data([0]).write(to: url)
            return url
        }
        let (events, continuation) = AsyncStream.makeStream(of: BeatIndexEvent.self)
        defer { continuation.finish() }
        let indexer = BeatIndexer(library: library, analyzer: FixtureBeatAnalyzer()) {
            continuation.yield($0)
        }
        await indexer.setRecordingActive(true)
        await indexer.enqueue(files, mode: .balanced)
        await indexer.enqueue([files[2]], mode: .ultra, priority: .interactive)
        await indexer.setRecordingActive(false)

        var iterator = events.makeAsyncIterator()
        for (file, mode) in [(files[2], BeatAnalysisMode.ultra), (files[0], .balanced),
                             (files[1], .balanced), (files[3], .balanced)] {
            let event = try #require(await iterator.next())
            guard case let .indexed(track) = event else {
                Issue.record("Expected an indexed beat, got \(event)")
                return
            }
            #expect(track.path == file.path)
            #expect(track.analysisMode == mode)
            #expect(track.bitrateKbps == 192)
            #expect(track.musicalKey == "F# minor")
            #expect(track.keyStrength == 0.83)
            #expect(track.isClipped == false)
        }
        #expect(try await library.search("prio").count == 1)
    }
}

@Test(.timeLimit(.minutes(1))) func workerIsolatesSameNameInputsAndUsesTheSelectedModel() async throws {
    try await withTestDirectory { root in
        let bin = root.appending(path: ".venv/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let python = bin.appending(path: "python")
        try Data(fixtureWorker.utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)

        let analyzer = SSDBeatAnalyzer(ssdRoot: root)
        for (folder, mode) in [("a", BeatAnalysisMode.balanced), ("b", .ultra)] {
            let parent = root.appending(path: folder)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            let file = parent.appending(path: "same name.mp3")
            try Data([0]).write(to: file)
            let analysis = try await analyzer.analyze(file, mode: mode)

            #expect(analysis.structure.bpm == 140)
            #expect(analysis.structure.downbeats == [0, 1.71, 3.43])
            #expect(analysis.structure.segments == [
                BeatSegment(startSeconds: 0, endSeconds: 4, label: "verse"),
            ])
            #expect(analysis.audio.musicalKey == "F# minor")
        }
        let traces = try String(contentsOf: root.appending(path: "runs.txt"), encoding: .utf8)
            .split(separator: "\n").map { $0.split(separator: "|") }
        try #require(traces.count == 2)
        #expect(traces.map { $0.first } == ["harmonix-fold0", "harmonix-all"])
        let jobDirectories = traces.compactMap { $0.last }
        #expect(Set(jobDirectories).count == 2)
        #expect(jobDirectories.allSatisfy { $0.hasPrefix(root.path + "/index-work/") })
        #expect(jobDirectories.allSatisfy { !FileManager.default.fileExists(atPath: String($0)) })
    }
}

@Test(.timeLimit(.minutes(1))) func stemRenderWaitsForIndexingToStopAndKeepsTheRecordingPause() async throws {
    try await withTestDirectory { root in
        let library = try BeatLibrary(ssdRoot: root)
        let file = root.appending(path: "Beat.wav")
        try Data([0]).write(to: file)
        let (starts, startSignal) = AsyncStream.makeStream(of: Int.self)
        let (events, eventSignal) = AsyncStream.makeStream(of: BeatIndexEvent.self)
        defer { startSignal.finish(); eventSignal.finish() }
        let analyzer = RecordingFixtureAnalyzer(starts: startSignal)
        let indexer = BeatIndexer(library: library, analyzer: analyzer) { eventSignal.yield($0) }
        await indexer.enqueue([file])
        var started = starts.makeAsyncIterator()
        #expect(await started.next() == 1)
        await indexer.setSeparationActive(true)
        #expect(await analyzer.didCancel)
        await indexer.setRecordingActive(true)
        await indexer.setSeparationActive(false)
        #expect(await analyzer.attempts == 1)
        await indexer.setRecordingActive(false)
        #expect(await started.next() == 2)
        var indexed = events.makeAsyncIterator()
        if case .indexed(let track) = await indexed.next() {
            #expect(track.path == file.path)
        } else {
            Issue.record("The interrupted beat should be indexed after recording")
        }
        await indexer.shutdown()
    }
}

@Test func harmonixAdapterAcceptsSingleFoldSignatureAndLiteralPaths() async throws {
    try await withTestDirectory { root in
        let fixture = try #require(Bundle.module.url(forResource: "structure_adapter_check", withExtension: "py"))
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let worker = package.appending(path: "Sources/StudioLibrary/Resources/beat_analysis.py")
        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        python.arguments = ["-I", "-B", fixture.path, worker.path]
        python.currentDirectoryURL = root
        python.standardOutput = FileHandle.standardError
        try python.run()
        python.waitUntilExit()
        #expect(python.terminationStatus == 0)
    }
}

private struct FixtureBeatAnalyzer: BeatAnalyzing {
    func analyze(_ url: URL, mode: BeatAnalysisMode) async throws -> BeatAnalysis {
        BeatAnalysis(
            structure: BeatStructure(bpm: 140, beats: [], downbeats: [], segments: []),
            audio: BeatAudioAnalysis(
                durationSeconds: 4, musicalKey: "F# minor", keyStrength: 0.83,
                bitrateKbps: 192, isClipped: false))
    }
}

private actor RecordingFixtureAnalyzer: BeatAnalyzing {
    let starts: AsyncStream<Int>.Continuation
    private(set) var attempts = 0
    private(set) var didCancel = false

    init(starts: AsyncStream<Int>.Continuation) { self.starts = starts }

    func analyze(_ url: URL, mode: BeatAnalysisMode) async throws -> BeatAnalysis {
        attempts += 1
        starts.yield(attempts)
        if attempts == 1 {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                didCancel = true
                throw error
            }
        }
        return try await FixtureBeatAnalyzer().analyze(url, mode: mode)
    }
}

private let fixtureWorker = #"""
#!/bin/sh
set -eu
shift 3
stage="$1"
audio="$2"
shift 2
case "$stage" in
    demix)
        test "$TMPDIR" -ef .
        test -f "$audio"
        test "$DEMUCS_MLX_CACHE_DIR" = "$STUDIOHUB_SSD_ROOT/models/demucs-mlx"
        mkdir stems
        ;;
    structure)
        test -d stems
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --out-dir) out="$2"; shift ;;
                --model) model="$2"; shift ;;
                --mlx-weights-dir) test "$2" = "$STUDIOHUB_SSD_ROOT/models/all-in-one-mlx"; shift ;;
                --mlx-batch-size) test "$2" = 1; shift ;;
                --stems-dir) test "$2" -ef stems; shift ;;
                --no-mlx-compile|--no-mlx-in-memory|--no-ensemble-parallel|--no-multiprocess) ;;
                *) exit 2 ;;
            esac
            shift
        done
        printf '%s|%s\n' "$model" "$TMPDIR" >> "$STUDIOHUB_SSD_ROOT/runs.txt"
        mkdir -p "$out"
        cat > "$out/same name.json" <<'JSON'
{"path":"same name.mp3","bpm":140,"beats":[0,0.43],"downbeats":[0,1.71,3.43],"segments":[{"start":0,"end":4,"label":"verse"}]}
JSON
        ;;
    audio)
        test -f "$PWD/structure/same name.json"
        printf '%s\n' '{"type":"analysis","audio":{"durationSeconds":4,"musicalKey":"F# minor","keyStrength":0.83,"bitrateKbps":192,"isClipped":false}}'
        ;;
    *) exit 2 ;;
esac
"""#
