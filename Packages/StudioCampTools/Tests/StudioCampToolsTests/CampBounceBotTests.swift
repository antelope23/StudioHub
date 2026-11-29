import AVFoundation
import Foundation
import Testing
@testable import StudioCampTools

@Test func bounceMustKeepItsSizeModificationTimeAndIdentity() {
    let start = ContinuousClock().now
    let url = URL(fileURLWithPath: "/Bounces/Camp.wav")
    let originalTime = Date(timeIntervalSince1970: 10)
    var stability = BounceStability(quietPeriod: .seconds(2))

    let empty = BounceFile(url: url, size: 0, modifiedAt: originalTime, inode: 1)
    let growing = BounceFile(url: url, size: 100, modifiedAt: originalTime, inode: 1)
    let rewritten = BounceFile(url: url, size: 100, modifiedAt: originalTime + 1, inode: 1)
    let replaced = BounceFile(url: url, size: 100, modifiedAt: originalTime + 1, inode: 2)

    let observations: [(Int, BounceFile?, Bool)] = [
        (0, empty, false), (3, empty, false), (4, growing, false),
        (5, rewritten, false), (6, replaced, false), (7, replaced, false),
        (8, replaced, true), (9, nil, false), (10, replaced, false),
    ]
    for (second, file, expected) in observations {
        let ready = stability.observe(file, at: start + .seconds(second))
        #expect(ready == expected, "Unexpected readiness at second \(second)")
    }
}

@Test @MainActor func fseventsDetectsNewWAVAndDebouncesItsReplacement() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let watcher = BounceFolderWatcher(folder: directory, quietPeriod: .milliseconds(150))
    try watcher.start()
    defer { watcher.stop() }

    let ignored = directory.appending(path: "later.mp3")
    let bounce = directory.appending(path: "New Bounce.WAV")
    try Data([1, 2, 3]).write(to: bounce)
    try Data([4]).write(to: ignored)
    #expect(throws: CampBounceError.bounceStillWriting) { try watcher.latestStable() }
    try await waitForBounce(watcher, size: 3)
    #expect(watcher.ready?.url.lastPathComponent == bounce.lastPathComponent)

    try Data([5, 6, 7, 8]).write(to: bounce, options: .atomic)
    try await waitForBounce(watcher, size: 4)
    #expect(watcher.ready?.size == 4)
}

@MainActor private func waitForBounce(_ watcher: BounceFolderWatcher, size: Int64) async throws {
    let deadline = ContinuousClock().now + .seconds(5)
    while watcher.ready?.size != size, ContinuousClock().now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(watcher.ready?.size == size)
}

@Test(arguments: [1, 2]) func systemEncoderProducesPlayableAAC(channels: Int) async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appending(path: "Camp Mix.wav")
    let output = directory.appending(path: "Camp Mix.m4a")
    try writeWAV(to: input, channels: channels)

    try await AACBounceEncoder().convert(input, to: output)

    let audio = try AVAudioFile(forReading: output)
    #expect(audio.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
    #expect(audio.fileFormat.channelCount == channels)
    #expect(audio.length >= 11_000)
    let size = try #require(BounceFile.read(at: output)?.size)
    #expect(size > 0 && size < AACBounceEncoder.uploadLimit)
}

@Test func encoderRetriesWhenAudioIsAtTheTelegramLimit() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appending(path: "Long.wav")
    let output = directory.appending(path: "Long.m4a")
    try writeWAV(to: input, channels: 2)
    let rates = EncodingRates()
    let encoder = AACBounceEncoder { _, output, rate in
        await rates.record(rate)
        try Data([1]).write(to: output)
        if rate == 320_000 {
            let file = try FileHandle(forWritingTo: output)
            defer { try? file.close() }
            try file.truncate(atOffset: UInt64(AACBounceEncoder.uploadLimit))
        }
    }

    try await encoder.convert(input, to: output)

    #expect(await rates.values == [320_000, 256_000])
    #expect(BounceFile.read(at: output)?.size == 1)
}

@Test func telegramSendAudioUploadsMetadataAndReturnsMessageID() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let audio = directory.appending(path: "Mix.m4a")
    try Data("sample-audio".utf8).write(to: audio)
    let fixtureToken = "42:fixture"
    let client = TelegramAudioClient(readToken: { fixtureToken }) { request, body in
        let url = try #require(request.url)
        #expect(url.scheme == "https")
        #expect(url.host == "api.telegram.org")
        #expect(url.path == "/bot\(fixtureToken)/sendAudio")
        #expect(request.httpMethod == "POST")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        let boundary = try #require(contentType.components(separatedBy: "boundary=").last)
        let multipart = try String(contentsOf: body, encoding: .utf8)
        #expect(multipart.contains("name=\"chat_id\"\r\n\r\n-123\r\n"))
        #expect(multipart.contains("name=\"title\"\r\n\r\nДубль 2\r\n"))
        #expect(multipart.contains("140.5 BPM · F♯m · -10.2 LUFS\nВторой куплет"))
        #expect(multipart.contains("name=\"audio\"; filename=\"bounce.m4a\"\r\nContent-Type: audio/mp4"))
        #expect(multipart.hasSuffix("sample-audio\r\n--\(boundary)--\r\n"))
        return (Data(#"{"ok":true,"result":{"message_id":73}}"#.utf8), try httpResponse(url, status: 200))
    }
    let delivery = CampBounceDelivery(
        chatID: "-123",
        metadata: CampBounceMetadata(bpm: 140.5, key: "F♯m", lufs: -10.2),
        note: "Второй куплет"
    )

    let messageID = try await client.sendAudio(
        audio, title: "Дубль 2", delivery: delivery, bodyFile: directory.appending(path: "body")
    )

    #expect(messageID == 73)
}

@Test func telegramAPIErrorDoesNotExposeResponseOrToken() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let audio = directory.appending(path: "Mix.m4a")
    try Data([1]).write(to: audio)
    let client = TelegramAudioClient(readToken: { "42:fixture" }) { request, _ in
        let url = try #require(request.url)
        return (
            Data(#"{"ok":false,"error_code":429,"description":"42:fixture"}"#.utf8),
            try httpResponse(url, status: 429)
        )
    }

    await #expect(throws: CampBounceError.telegramRejected(httpStatus: 429, errorCode: 429)) {
        try await client.sendAudio(
            audio, title: "Mix", delivery: CampBounceDelivery(chatID: "-123"),
            bodyFile: directory.appending(path: "body")
        )
    }
}

@Test func missingKeychainTokenStopsBeforeUpload() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = TelegramAudioClient(readToken: { throw CampBounceError.tokenMissing }) { _, _ in
        Issue.record("Telegram upload ran without a Keychain token")
        throw CampBounceError.tokenMissing
    }
    let body = directory.appending(path: "body")
    await #expect(throws: CampBounceError.tokenMissing) {
        try await client.sendAudio(
            directory.appending(path: "Mix.m4a"), title: "Mix",
            delivery: CampBounceDelivery(chatID: "-123"), bodyFile: body
        )
    }
    #expect(!FileManager.default.fileExists(atPath: body.path))
}

@Test @MainActor func changingWAVDuringEncodingIsNeverSent() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appending(path: "Mix.wav")
    try writeWAV(to: input, channels: 2)
    let bot = CampBounceBot(
        watcher: BounceFolderWatcher(folder: directory, quietPeriod: .zero),
        encoder: AACBounceEncoder { input, output, _ in
            try Data([2, 3]).write(to: input)
            try Data([4]).write(to: output)
        },
        telegram: TelegramAudioClient(readToken: { "42:fixture" }) { _, _ in
            Issue.record("Telegram upload ran for a WAV that changed during encoding")
            throw CampBounceError.bounceChanged
        },
        temporaryDirectory: directory
    )
    try bot.start()
    defer { bot.stop() }

    await #expect(throws: CampBounceError.bounceChanged) {
        try await bot.sendLatest(CampBounceDelivery(chatID: "-123"))
    }
    bot.stop()
    try await waitForActivity {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["Mix.wav"]
    }
}

@Test @MainActor func botPreparesStableBounceAndReusesItForManualSend() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appending(path: "Mix.wav")
    try writeWAV(to: input, channels: 2)
    let activity = BounceActivity()
    let bot = CampBounceBot(
        watcher: BounceFolderWatcher(folder: directory, quietPeriod: .zero),
        encoder: AACBounceEncoder { _, output, _ in
            try Data("prepared-audio".utf8).write(to: output)
            await activity.didEncode()
        },
        telegram: TelegramAudioClient(readToken: { "42:fixture" }) { request, body in
            await activity.didUpload()
            let multipart = try String(contentsOf: body, encoding: .utf8)
            #expect(multipart.contains("prepared-audio"))
            #expect(multipart.contains("140 BPM · F# minor · -14.5 LUFS"))
            let url = try #require(request.url)
            return (Data(#"{"ok":true,"result":{"message_id":97}}"#.utf8), try httpResponse(url, status: 200))
        },
        temporaryDirectory: directory,
        analyzeBounce: { source in
            #expect(source == input)
            return .init(bpm: 140, key: "F# minor", lufs: -14.5)
        }
    )
    try bot.start()
    defer { bot.stop() }

    try await waitForActivity { await activity.encodes == 1 }
    #expect(await activity.uploads == 0)
    let delivery = CampBounceDelivery(chatID: "-123", metadata: .init(bpm: 99, key: "C major", lufs: -20))
    let receipt = try await bot.sendLatest(delivery)
    #expect(receipt.messageID == 97)
    #expect(receipt.bounce.lastPathComponent == "Mix.wav")
    #expect(await activity.encodes == 1)
    #expect(await activity.uploads == 1)
}

@Test @MainActor func stoppingBotCancelsAnInFlightUpload() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeWAV(to: directory.appending(path: "Mix.wav"), channels: 2)
    let activity = BounceActivity()
    let bot = CampBounceBot(
        watcher: BounceFolderWatcher(folder: directory, quietPeriod: .zero),
        encoder: AACBounceEncoder { _, output, _ in try Data([1]).write(to: output) },
        telegram: TelegramAudioClient(readToken: { "42:fixture" }) { request, _ in
            await activity.didUpload()
            try await Task.sleep(for: .seconds(3))
            let url = try #require(request.url)
            return (Data(#"{"ok":true,"result":{"message_id":97}}"#.utf8), try httpResponse(url, status: 200))
        },
        temporaryDirectory: directory
    )
    try bot.start()
    let send = Task { try await bot.sendLatest(CampBounceDelivery(chatID: "-123")) }
    defer {
        bot.stop()
        send.cancel()
    }

    try await waitForActivity { await activity.uploads == 1 }
    bot.stop()

    await #expect(throws: CancellationError.self) { try await send.value }
}

private func waitForActivity(_ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock().now + .seconds(2)
    while !(await condition()), ContinuousClock().now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(await condition())
}

private actor BounceActivity {
    private(set) var encodes = 0
    private(set) var uploads = 0

    func didEncode() { encodes += 1 }
    func didUpload() { uploads += 1 }
}

func makeCampTestDirectory() throws -> URL {
    let package = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let directory = package.appending(path: ".build/test-tmp/CampTests-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func writeWAV(to url: URL, channels: Int) throws {
    let format = try #require(AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 48_000,
        channels: AVAudioChannelCount(channels), interleaved: true
    ))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12_000))
    buffer.frameLength = buffer.frameCapacity
    let samples = try #require(buffer.int16ChannelData).pointee
    for frame in 0..<Int(buffer.frameLength) {
        let sample = Int16(4_000 * sin(2 * .pi * 440 * Double(frame) / format.sampleRate))
        for channel in 0..<channels {
            samples[frame * channels + channel] = sample
        }
    }
    let file = try AVAudioFile(
        forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true
    )
    try file.write(from: buffer)
}

private func httpResponse(_ url: URL, status: Int) throws -> HTTPURLResponse {
    try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
}

private actor EncodingRates {
    private(set) var values: [Int] = []

    func record(_ rate: Int) {
        values.append(rate)
    }
}
