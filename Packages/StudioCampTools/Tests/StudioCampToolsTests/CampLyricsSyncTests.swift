import Foundation
import Network
import Testing
import Vision
@testable import StudioCampTools

@Test @MainActor func lyricsAreSavedByProjectAndBeatWithTheirPunchInLine() throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = CampLyricsProject(folder: directory, title: "Camp", beatID: "beat-1", beatTitle: "Night Shift")
    let second = CampLyricsProject(folder: directory, title: "Camp", beatID: "beat-2", beatTitle: "Night Shift")
    let session = try CampLyricsSession(project: first)

    session.setText("Интро\r\nКуплет\rПрипев")
    session.setPunchInLine(1)
    #expect(session.text == "Интро\nКуплет\nПрипев")
    #expect(session.punchInLine == 1)

    try session.openProject(second)
    #expect(session.text.isEmpty)
    #expect(session.punchInLine == nil)
    session.setText("Other beat")

    let reopened = try CampLyricsSession(project: first)
    #expect(reopened.text == "Интро\nКуплет\nПрипев")
    #expect(reopened.punchInLine == 1)
    reopened.setText("Only one line")
    try reopened.save()
    let shortened = try CampLyricsSession(project: first)
    #expect(shortened.punchInLine == nil)

    try session.openProject(first)
    #expect(session.text == "Only one line")
    let otherBeat = try CampLyricsSession(project: second)
    #expect(otherBeat.text == "Other beat")
}

@Test @MainActor func rapidEditsAutomaticallySaveTheLatestDraft() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let project = CampLyricsProject(folder: directory, title: "Camp")
    let session = try CampLyricsSession(project: project)
    let file = directory.appending(path: "CampLyrics.json")

    session.setText("Chorus\nDraft")
    session.setText("Chorus\nFinal take")
    session.setPunchInLine(1)
    #expect(!FileManager.default.fileExists(atPath: file.path))

    try await waitUntil { FileManager.default.fileExists(atPath: file.path) }
    let reopened = try CampLyricsSession(project: project)
    #expect(reopened.text == "Chorus\nFinal take")
    #expect(reopened.punchInLine == 1)
}

@Test @MainActor func projectSwitchReportsAnAutosaveFailureAndPreservesTheDraft() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let offline = directory.appending(path: "Project", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: offline, withIntermediateDirectories: false)
    let project = CampLyricsProject(folder: offline, title: "Session")
    let session = try CampLyricsSession(project: project)
    try FileManager.default.removeItem(at: offline)

    session.setText("Unsaved punch-in lyrics")
    try await waitUntil { session.saveError != nil }
    #expect(throws: (any Error).self) {
        try session.openProject(CampLyricsProject(folder: directory, title: "Other"))
    }
    #expect(session.project == project)
    #expect(session.text == "Unsaved punch-in lyrics")

    try FileManager.default.createDirectory(at: offline, withIntermediateDirectories: false)
    try session.save()
    #expect(session.saveError == nil)
    let reopened = try CampLyricsSession(project: project)
    #expect(reopened.text == session.text)
}

@Test @MainActor func unsavedLyricsFollowTheSameProjectToItsNewMountPath() throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = directory.appending(path: "Before", directoryHint: .isDirectory)
    let remounted = directory.appending(path: "After", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
    let session = try CampLyricsSession(project: .init(folder: original, title: "Camp", beatID: "beat"))
    session.setText("Intro\nUnsaved punch-in")
    session.setPunchInLine(1)
    try FileManager.default.moveItem(at: original, to: remounted)
    session.suspendProjectStorage()
    try session.resumeProjectStorage(at: remounted)

    let reopened = try CampLyricsSession(project: session.project)
    #expect(session.project.folder == remounted)
    #expect(reopened.text == "Intro\nUnsaved punch-in")
    #expect(reopened.punchInLine == 1)
}

@Test @MainActor func teleprompterServesPageAndPushesEditsToTwoClients() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let project = CampLyricsProject(folder: directory, title: "Writing Camp", beatID: "beat", beatTitle: "East Room")
    let session = try CampLyricsSession(project: project)
    session.setText("Intro\nPunch in here")
    session.setPunchInLine(1)
    try session.startSharing(using: loopback)
    defer { session.stopSharing() }
    let share = try await waitForShare(session)
    let client = makeLyricsClient()
    defer { client.invalidateAndCancel() }

    let (pageData, response) = try await client.data(from: share.url)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    let page = try #require(String(data: pageData, encoding: .utf8))
    #expect(page.contains("viewport-fit=cover"))
    #expect(page.contains("new WebSocket"))
    #expect(!page.contains("Punch in here"))

    let port = try websocketPort(in: page)
    let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/"))
    let subprotocols = ["studiohub-\(share.url.lastPathComponent)"]
    let first = client.webSocketTask(with: endpoint, protocols: subprotocols)
    let second = client.webSocketTask(with: endpoint, protocols: subprotocols)
    first.resume()
    second.resume()
    defer {
        first.cancel(with: .normalClosure, reason: nil)
        second.cancel(with: .normalClosure, reason: nil)
    }

    let initial = CampLyricsSnapshot(
        projectTitle: "Writing Camp", beatTitle: "East Room", text: "Intro\nPunch in here", punchInLine: 1
    )
    #expect(try await nextLyrics(from: first) == initial)
    #expect(try await nextLyrics(from: second) == initial)

    session.setText("Intro\nНовая строка 🎙️")
    let firstEdit = try await nextLyrics(from: first)
    #expect(firstEdit.text == "Intro\nНовая строка 🎙️")
    #expect(firstEdit.punchInLine == 1)
    #expect(try await nextLyrics(from: second) == firstEdit)

    try session.openProject(CampLyricsProject(folder: directory, title: "Next Session"))
    let switched = try await nextLyrics(from: first)
    #expect(switched.projectTitle == "Next Session")
    #expect(switched.text.isEmpty)
    #expect(switched.punchInLine == nil)
    #expect(try await nextLyrics(from: second) == switched)

    let detector = VNDetectBarcodesRequest()
    detector.symbologies = [.qr]
    try VNImageRequestHandler(cgImage: share.qrCode).perform([detector])
    #expect(detector.results?.first?.payloadStringValue == share.url.absoluteString)
}

@Test @MainActor func bothTransportsRequireTheCurrentShareLink() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let session = try CampLyricsSession(project: CampLyricsProject(folder: directory, title: "Writing Camp"))
    let client = makeLyricsClient()
    defer { client.invalidateAndCancel() }
    defer { session.stopSharing() }

    try session.startSharing(using: loopback)
    let previous = try await waitForShare(session)
    session.stopSharing()
    #expect(session.share == nil)

    try session.startSharing(using: loopback)
    let share = try await waitForShare(session)
    #expect(share.url.lastPathComponent != previous.url.lastPathComponent)

    let oldLink = share.url.deletingLastPathComponent().appending(path: previous.url.lastPathComponent)
    let (_, forbidden) = try await client.data(from: oldLink)
    #expect((forbidden as? HTTPURLResponse)?.statusCode == 404)

    let (data, _) = try await client.data(from: share.url)
    let page = try #require(String(data: data, encoding: .utf8))
    let port = try websocketPort(in: page)
    let statusLine = try await webSocketUpgradeStatus(port: port, token: previous.url.lastPathComponent)
    #expect(statusLine == "HTTP/1.1 400 Bad Request")
}

private let loopback = CampLyricsNetworkConfiguration(host: "127.0.0.1", interfaceType: .loopback, advertisesBonjour: false)

@MainActor private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock().now + .seconds(5)
    while !condition(), ContinuousClock().now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(condition())
}

@MainActor private func waitForShare(_ session: CampLyricsSession) async throws -> CampLyricsShare {
    let deadline = ContinuousClock().now + .seconds(5)
    while session.share == nil, ContinuousClock().now < deadline {
        if case .failed(let message) = session.sharing { Issue.record(Comment(rawValue: message)); break }
        try await Task.sleep(for: .milliseconds(20))
    }
    return try #require(session.share)
}

private func makeLyricsClient() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 5
    configuration.timeoutIntervalForResource = 5
    return URLSession(configuration: configuration)
}

private func websocketPort(in page: String) throws -> String {
    let match = try #require(page.firstMatch(of: /<meta name="studiohub-websocket-port" content="([0-9]+)">/))
    return String(match.1)
}

private func webSocketUpgradeStatus(port: String, token: String) async throws -> String {
    let endpoint = try #require(NWEndpoint.Port(port))
    let connection = NWConnection(host: "127.0.0.1", port: endpoint, using: .tcp)
    let key = Data(repeating: 0x3E, count: 16).base64EncodedString()
    let request = [
        "GET / HTTP/1.1", "Host: 127.0.0.1:\(port)", "Connection: Upgrade", "Upgrade: websocket",
        "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: \(key)", "Sec-WebSocket-Protocol: studiohub-\(token)", "", "",
    ].joined(separator: "\r\n")
    connection.start(queue: .global())
    let timeout = Task {
        try await Task.sleep(for: .seconds(5))
        connection.cancel()
    }
    defer {
        timeout.cancel()
        connection.cancel()
    }
    return try await withCheckedThrowingContinuation { completion in
        connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
            if let error { completion.resume(throwing: error); return }
            connection.receive(minimumIncompleteLength: 26, maximumLength: 1024) { data, _, _, error in
                if let error { completion.resume(throwing: error); return }
                guard let data else { completion.resume(throwing: LyricsTestError.unexpectedMessage); return }
                let line = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                completion.resume(returning: line)
            }
        })
    }
}

private func nextLyrics(from socket: URLSessionWebSocketTask) async throws -> CampLyricsSnapshot {
    try await withThrowingTaskGroup(of: CampLyricsSnapshot.self) { group in
        group.addTask {
            guard case .string(let text) = try await socket.receive() else { throw LyricsTestError.unexpectedMessage }
            return try JSONDecoder().decode(CampLyricsSnapshot.self, from: Data(text.utf8))
        }
        group.addTask {
            try await Task.sleep(for: .seconds(5))
            socket.cancel(with: .goingAway, reason: nil)
            throw LyricsTestError.timedOut
        }
        defer { group.cancelAll() }
        return try #require(try await group.next())
    }
}

private enum LyricsTestError: Error {
    case unexpectedMessage
    case timedOut
}
