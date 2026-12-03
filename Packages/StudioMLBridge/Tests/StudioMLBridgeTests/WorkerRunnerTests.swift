import Darwin
import Foundation
@testable import StudioMLBridge
import Testing

@Test(.timeLimit(.minutes(1))) func cancellationLetsAStoppedProcessGroupHandleSIGTERM() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        IFS= read -r request
        trap 'wait "$child"; exit 0' TERM
        (
            trap 'printf "terminated" > "$1/term"; exit 0' TERM
            printf '%s\n' '{"id":"job","event":"progress","stage":"vocals","progress":0.15}'
            for i in {1..60}; do /bin/sleep 0.15; done
        ) &
        child=$!
        wait "$child"
        """#)
    let job = try await bridge.start(fixture.renderRequest)
    var updates = job.updates.makeAsyncIterator()
    #expect(try await updates.next() == .running)
    try await expectProgress(&updates)

    bridge.setDAWRecordingActive(true)
    #expect(try await updates.next() == .pausedForRecording)
    let start = ContinuousClock.now
    job.cancel()
    #expect(try await updates.next() == .cancelling)
    await #expect(throws: CancellationError.self) { try await updates.next() }

    #expect(start.duration(to: .now) < .seconds(3))
    #expect(try String(contentsOf: fixture.directory.appendingPathComponent("term"), encoding: .utf8) == "terminated")
}

@Test(.timeLimit(.minutes(1))) func cancellationKillsAStubbornChildAfterThreeSecondsEvenIfTheLeaderExits() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        IFS= read -r request
        trap 'exit 0' TERM
        /bin/bash -c '
            trap "" TERM
            printf "{\"id\":\"job\",\"event\":\"progress\",\"stage\":\"vocals\",\"progress\":0.15,\"model\":\"%s\"}\n" "$$"
            exec >/dev/null 2>&1
            /bin/sleep 7
            printf "survived" > "$1/survived"
        ' bash "$1" &
        wait
        """#)
    let job = try await bridge.start(fixture.request)
    var updates = job.updates.makeAsyncIterator()
    #expect(try await updates.next() == .running)
    let progress = try await expectProgress(&updates)
    let child = try #require(progress.model.flatMap(pid_t.init))

    let start = ContinuousClock.now
    job.cancel()
    #expect(try await updates.next() == .cancelling)
    await #expect(throws: CancellationError.self) { try await updates.next() }
    #expect(start.duration(to: .now) >= .milliseconds(2900))
    #expect(start.duration(to: .now) < .seconds(6))
    let reapDeadline = ContinuousClock.now + .seconds(1)
    while kill(child, 0) == 0, ContinuousClock.now < reapDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(kill(child, 0) == -1)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("survived").path))
}

@Test(.timeLimit(.minutes(1))) func losingTheDiskCancelsTheRenderAndRejectsNewJobs() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        IFS= read -r request
        trap 'printf "terminated" > "$1/term"; exit 0' TERM
        printf '%s\n' '{"id":"job","event":"progress","stage":"vocals","progress":0.15}'
        for i in {1..40}; do /bin/sleep 0.15; done
        """#)
    var diskUpdates = await bridge.ssdStatuses().makeAsyncIterator()
    #expect(await diskUpdates.next() == .online(rootURL: fixture.directory))
    let job = try await bridge.start(fixture.request)
    var updates = job.updates.makeAsyncIterator()
    #expect(try await updates.next() == .running)
    try await expectProgress(&updates)
    await #expect(throws: StudioMLBridgeError.busy) { try await bridge.start(fixture.request) }
    #expect(!bridge.queue.sync { bridge.allowsSSDUnmount("disk6s1") })

    bridge.queue.sync { bridge.disappearSSD("disk6s1") }
    #expect(await diskUpdates.next() == .offline)
    #expect(await bridge.ssdStatus == .offline)
    #expect(try await updates.next() == .cancelling)
    await #expect(throws: StudioMLBridgeError.ssdOffline) { try await updates.next() }
    #expect(try String(contentsOf: fixture.directory.appendingPathComponent("term"), encoding: .utf8) == "terminated")
    await #expect(throws: StudioMLBridgeError.ssdOffline) { try await bridge.start(fixture.request) }
}

@Test(.timeLimit(.minutes(1))) func recordingDefersLaunchAndRunnerDrainsStderrBeforeReturningTheFinalLine() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        IFS= read -r request
        printf '%s' "$request" > "$1/request"
        /usr/bin/yes 'diagnostic noise' | /usr/bin/head -c 262144 >&2
        printf '%s' '{"id":"job","event":"result","progress":1.0,"output_dir":"restored","quality":"balanced","source":{"codec":"mp3","bitrate_bps":128000,"lossless":false,"restoration_available":true},"stems":{},"drum_stems":{},"restored_mix":"restored/restored.wav"}'
        """#)
    bridge.setDAWRecordingActive(true)
    let job = try await bridge.start(fixture.renderRequest)
    var updates = job.updates.makeAsyncIterator()
    #expect(try await updates.next() == .pausedForRecording)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("request").path))
    #expect(bridge.queue.sync { bridge.allowsSSDUnmount("disk6s1") })

    bridge.setDAWRecordingActive(false)
    #expect(try await updates.next() == .running)
    guard case .event(let event)? = try await updates.next(),
          case .result(.separation(let result)) = event.payload else {
        Issue.record("Expected the complete final render result")
        return
    }
    #expect(result.source?.bitrateBPS == 128_000)
    #expect(result.restoredMix == "restored/restored.wav")
    #expect(try await updates.next() == nil)
    let requestData = try Data(contentsOf: fixture.directory.appendingPathComponent("request"))
    let request = try #require(JSONSerialization.jsonObject(with: requestData) as? [String: Any])
    #expect(request["action"] as? String == "separate")
    #expect(request["input"] as? String == fixture.request.input.path)
    #expect(bridge.queue.sync { bridge.allowsSSDUnmount("disk6s1") })
    let log = fixture.directory.appendingPathComponent("diagnostics.log")
    try await StudioDiagnostics.export(to: log)
    let diagnostics = try String(contentsOf: log, encoding: .utf8)
    #expect(diagnostics.contains("[MLWorker] Job job published 1 WAV files"))
}

@Test(.timeLimit(.minutes(1))) func sourceInspectionCanRunWhileRecording() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        IFS= read -r request
        printf '%s\n' '{"id":"job","event":"result","source":{"codec":"mp3","bitrate_bps":128000,"lossless":false,"restoration_available":true}}'
        """#)
    bridge.setDAWRecordingActive(true)
    let job = try await bridge.start(fixture.request)
    defer { job.cancel() }
    var updates = job.updates.makeAsyncIterator()
    let first = try await updates.next()
    try #require(first == .running)
    guard case .event(let event)? = try await updates.next(),
          case .result(.inspection(let result)) = event.payload else {
        Issue.record("Expected source metadata during recording")
        return
    }
    #expect(result.bitrateBPS == 128_000)
    #expect(try await updates.next() == nil)
}

@Test func cacheCleanupCannotRunWithADeferredRender() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: "exit 1")
    bridge.setDAWRecordingActive(true)
    let job = try await bridge.start(fixture.renderRequest)
    defer { job.cancel() }
    var updates = job.updates.makeAsyncIterator()
    #expect(try await updates.next() == .pausedForRecording)

    await #expect(throws: StudioMLBridgeError.busy) { try await bridge.cleanTempCache() }
}

@Test(.timeLimit(.minutes(1))) func recordingPausesAndResumesChildProcessesDuringRender() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        IFS= read -r request
        (
            printf '%s\n' '{"id":"job","event":"progress","stage":"vocals","progress":0.15}'
            for i in {1..60}; do
                if [[ -f "$1/go" ]]; then
                    printf "worked" > "$1/worked"
                    exit 0
                fi
                /bin/sleep 0.10
            done
            exit 1
        ) &
        wait "$!" || exit $?
        printf '%s\n' '{"id":"job","event":"result","progress":1.0,"source":{"codec":"mp3","bitrate_bps":128000,"lossless":false,"restoration_available":true}}'
        """#)
    let job = try await bridge.start(fixture.renderRequest)
    var updates = job.updates.makeAsyncIterator()
    #expect(try await updates.next() == .running)
    try await expectProgress(&updates)
    bridge.setDAWRecordingActive(true)
    #expect(try await updates.next() == .pausedForRecording)
    try Data().write(to: fixture.directory.appendingPathComponent("go"))
    try await Task.sleep(for: .milliseconds(250))
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("worked").path))
    #expect(!bridge.queue.sync { bridge.allowsSSDUnmount("disk6s1") })

    bridge.setDAWRecordingActive(false)
    #expect(try await updates.next() == .running)
    guard case .event(let event)? = try await updates.next(),
          case .result = event.payload else {
        Issue.record("Expected a result after resuming the worker")
        return
    }
    #expect(try await updates.next() == nil)
    #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("worked").path))
}

@Test(.timeLimit(.minutes(1))) func workerStartupErrorUsesTheProtocolEvenWithoutARequestID() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        printf 'interpreter missing\n' >&2
        printf '%s\n' '{"event":"error","id":null,"message":"SSD setup failed"}'
        exit 1
        """#)
    let job = try await bridge.start(fixture.request)
    var updates = job.updates.makeAsyncIterator()
    #expect(try await updates.next() == .running)
    guard case .event(let event)? = try await updates.next() else {
        Issue.record("Expected a protocol error event")
        return
    }
    #expect(event.payload == .error("SSD setup failed"))
    await #expect(throws: StudioMLBridgeError.workerError("SSD setup failed\ninterpreter missing")) { try await updates.next() }
}

@Test(.timeLimit(.minutes(1))) func v3RequestDeferredByRecordingUsesCurrentLicenseMode() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        IFS= read -r request
        printf '%s' "$request" > "$1/request"
        printf '%s\n' '{"id":"job","action":"v3","module":"creative_ai","event":"error","code":"license_tier_blocked","message":"SAM-Audio is restricted."}'
        exit 1
        """#)
    bridge.setDAWRecordingActive(true)
    let job = try await bridge.start(WorkerV3Request(
        input: fixture.request.input, operation: .creativeAI(.init(operation: .samAudio, prompt: "snare")),
        id: "job"
    ))
    var updates = job.updates.makeAsyncIterator()
    #expect(try await updates.next() == .pausedForRecording)
    bridge.setCommercialSafeOnly(true)
    bridge.setDAWRecordingActive(false)
    #expect(try await updates.next() == .running)
    guard case .event(let event)? = try await updates.next() else {
        Issue.record("Expected the terminal V3 license error")
        return
    }
    #expect(event.errorCode == "license_tier_blocked")
    await #expect(throws: StudioMLBridgeError.v3WorkerError(code: "license_tier_blocked", message: "SAM-Audio is restricted.")) {
        try await updates.next()
    }
    let requestData = try Data(contentsOf: fixture.directory.appendingPathComponent("request"))
    let request = try #require(JSONSerialization.jsonObject(with: requestData) as? [String: Any])
    #expect(request["commercial_safe_only"] as? Bool == true)
}

@discardableResult
private func expectProgress(
    _ updates: inout AsyncThrowingStream<WorkerJobUpdate, Error>.Iterator
) async throws -> WorkerProgress {
    guard case .event(let event)? = try await updates.next(), case .progress(let progress) = event.payload else {
        Issue.record("Expected the first stage event")
        throw CancellationError()
    }
    #expect(progress.stage == .vocals)
    return progress
}

@Test(.timeLimit(.minutes(1))) func remakeBuildCancellationWaitsForWorkerExitAndReleasesAdmission() async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let bridge = fixture.bridge(script: #"""
        IFS= read -r request
        trap '/bin/sleep 0.1; touch "$1/finished"; exit 0' TERM
        printf '%s\n' '{"id":"job","action":"v3","module":"daw_remake","event":"progress","stage":"daw_remake.swiftf0","progress":0.6,"eta_sec":12}'
        while true; do /bin/sleep 0.1; done
        """#)
    let progress = AsyncStream<Double>.makeStream()
    let render = Task {
        try await bridge.buildRemake(input: fixture.request.input, options: .init(scope: .hookLoop), id: "job") { update in
            if case .event(let event) = update, case .v3Progress(let value) = event.payload {
                progress.continuation.yield(value.etaSeconds ?? 0)
                progress.continuation.finish()
            }
        }
    }
    var updates = progress.stream.makeAsyncIterator()
    #expect(await updates.next() == 12)
    await #expect(throws: StudioMLBridgeError.busy) { try await bridge.start(fixture.renderRequest) }
    render.cancel()
    await #expect(throws: CancellationError.self) { try await render.value }
    #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("finished").path))
    #expect(bridge.queue.sync { bridge.allowsSSDUnmount("disk6s1") })
}

@Test(arguments: [true, false]) func remakeBuildValidatesManifestAndKitFiles(insideKit: Bool) async throws {
    let fixture = try WorkerFixture()
    defer { fixture.remove() }
    let directory = fixture.directory.appending(path: "outputs/daw_remake/kit", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let master = directory.appending(path: "Master_ALL.mid")
    let chip = (insideKit ? directory : fixture.directory).appending(path: "vocal_guide_bar1.wav")
    for file in [master, chip] { try Data().write(to: file) }
    let manifest = RemakeManifest(
        trackTitle: "Луп", sourcePath: fixture.request.input.path, scope: .hookLoop, bpm: 142,
        isVariableTempo: true, key: "G minor", barsCount: 8, downbeatOffsetSec: 2,
        chordProgression: [], masterMIDIPath: master.path,
        chips: [.init(id: "vocal_bar1", category: .audioGuide, role: .vocalBar1, label: "Вокал",
                      subtitle: "WAV", filePath: chip.path, dawHint: .flStudio)], cacheHit: true, outputDir: directory.path
    )
    let manifestURL = directory.appending(path: "remake_manifest.json")
    try JSONEncoder().encode(manifest).write(to: manifestURL)
    let response: [String: Any] = [
        "id": "job", "action": "v3", "module": "daw_remake", "event": "result", "progress": 1,
        "output_dir": directory.path, "manifest_path": manifestURL.path,
        "artifacts": [["role": "remake_manifest", "path": manifestURL.path, "media_type": "application/json"]],
    ]
    try JSONSerialization.data(withJSONObject: response).write(to: fixture.directory.appending(path: "result.json"))
    let bridge = fixture.bridge(script: #"IFS= read -r request; cat "$1/result.json""#)
    if insideKit {
        let result = try await bridge.buildRemake(input: fixture.request.input, options: .init(scope: .hookLoop), id: "job")
        #expect(result == manifest)
    } else {
        await #expect(throws: StudioMLBridgeError.invalidProtocol("V3 artifact is outside the published SSD job.")) {
            try await bridge.buildRemake(input: fixture.request.input, options: .init(scope: .hookLoop), id: "job")
        }
    }
}

private struct WorkerFixture {
    let directory: URL

    var request: WorkerRequest {
        .inspect(input: directory.appendingPathComponent("audio.wav"), id: "job")
    }

    var renderRequest: WorkerRequest { .separate(input: request.input, id: "job") }

    init() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        directory = package.appendingPathComponent(".build/worker-tests/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func bridge(script: String) -> StudioMLBridge {
        let directory = self.directory
        let bridge = StudioMLBridge { _ in
            WorkerCommand(
                executable: URL(fileURLWithPath: "/bin/bash"),
                arguments: ["-c", script, "worker-test", directory.path],
                directory: directory
            )
        }
        bridge.queue.sync {
            bridge.observeSSD(.init(deviceName: "disk6s1", wholeDiskNames: ["disk6"], isMounted: true, rootURL: directory))
        }
        return bridge
    }
}
