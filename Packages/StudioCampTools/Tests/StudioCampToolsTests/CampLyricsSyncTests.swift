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
    try session.save()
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

    let initial = try await nextLyrics(from: first)
    #expect(initial.projectTitle == "Writing Camp")
    #expect(initial.text == "Intro\nPunch in here")
    #expect(initial.saveState == .saved)
    #expect(try await nextLyrics(from: second) == initial)

    session.setText("Intro\nНовая строка 🎙️")
    let firstEdit = try await nextLyrics(from: first)
    #expect(firstEdit.text == "Intro\nНовая строка 🎙️")
    #expect(firstEdit.revision != initial.revision)
    #expect(firstEdit.projectID == initial.projectID)
    #expect(try await nextLyrics(from: second).revision == firstEdit.revision)

    try await sendLyrics("Правка с телефона", at: firstEdit.revision, to: first)
    let reply = try await nextEditReply(from: first)
    #expect(reply.accepted == true)
    #expect(session.text == "Правка с телефона")
    let fromPhone = try await nextLyrics(from: second) { $0.revision == reply.snapshot.revision }
    #expect(fromPhone.text == session.text)

    try session.openProject(CampLyricsProject(folder: directory, title: "Next Session"))
    let switched = try await nextLyrics(from: first) { $0.projectID != initial.projectID }
    #expect(switched.projectTitle == "Next Session")
    #expect(switched.text.isEmpty)
    #expect(try await nextLyrics(from: second) { $0.projectID != initial.projectID } == switched)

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
    let (explanation, forbidden) = try await client.data(from: oldLink)
    #expect((forbidden as? HTTPURLResponse)?.statusCode == 404)
    #expect(String(decoding: explanation, as: UTF8.self).contains("QR-код"))

    let (data, _) = try await client.data(from: share.url)
    let page = try #require(String(data: data, encoding: .utf8))
    let port = try websocketPort(in: page)
    let statusLine = try await webSocketUpgradeStatus(port: port, token: previous.url.lastPathComponent)
    #expect(statusLine == "HTTP/1.1 400 Bad Request")
}

@Test @MainActor func phoneEditsAreSavedAndStaleRevisionsCannotReplaceNewerLyrics() async throws {
    let directory = try makeCampTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let project = CampLyricsProject(folder: directory, title: "Кэмп")
    let session = try CampLyricsSession(project: project)
    let client = makeLyricsClient()
    defer { client.invalidateAndCancel() }
    try session.startSharing(using: loopback)
    defer { session.stopSharing() }

    let share = try await waitForShare(session)
    let (page, _) = try await client.data(from: share.url)
    let port = try websocketPort(in: String(decoding: page, as: UTF8.self))
    let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/"))
    let socket = client.webSocketTask(with: endpoint, protocols: ["studiohub-\(share.url.lastPathComponent)"])
    socket.resume()
    defer { socket.cancel(with: .normalClosure, reason: nil) }

    let initial = try await nextLyrics(from: socket)
    let lyrics = "[Куплет]\n" + String(repeating: "Строка для дубля 🎙️\n", count: 300)
    try await sendLyrics(lyrics, at: initial.revision, to: socket)
    let reply = try await nextEditReply(from: socket)
    #expect(reply.accepted == true)
    #expect(session.text == lyrics)

    let saved = try await nextLyrics(from: socket) { $0.revision == reply.snapshot.revision && $0.saveState == .saved }
    #expect(saved.text == lyrics)
    #expect(try CampLyricsDraft.load(for: project).text == lyrics)
    session.setText("[Припев]\nНовый вариант с Mac")
    try await sendLyrics("Правка из устаревшей вкладки", at: initial.revision, to: socket)
    let conflict = try await nextEditReply(from: socket)
    #expect(conflict.accepted == false)
    #expect(conflict.snapshot.text == "[Припев]\nНовый вариант с Mac")
    #expect(session.text == "[Припев]\nНовый вариант с Mac")

    try session.openProject(.init(folder: directory, title: "Следующая сессия", beatID: "next"))
    try await sendLyrics("Текст из предыдущей сессии", at: conflict.snapshot.revision, to: socket)
    let switched = try await nextEditReply(from: socket)
    #expect(switched.accepted == false)
    #expect(session.text.isEmpty)
    #expect(try CampLyricsDraft.load(for: project).text == "[Припев]\nНовый вариант с Mac")
}

private func sendLyrics(_ text: String, at revision: UUID, to socket: URLSessionWebSocketTask) async throws {
    let data = try JSONEncoder().encode(CampLyricsEdit(revision: revision, text: text))
    try await socket.send(.string(String(decoding: data, as: UTF8.self)))
}

private func nextEditReply(from socket: URLSessionWebSocketTask) async throws -> CampLyricsUpdate {
    try await nextUpdate(from: socket) { $0.accepted != nil }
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

private func nextLyrics(
    from socket: URLSessionWebSocketTask, where matches: @Sendable (CampLyricsSnapshot) -> Bool = { _ in true }
) async throws -> CampLyricsSnapshot {
    try await nextUpdate(from: socket) { matches($0.snapshot) }.snapshot
}

private func nextUpdate(
    from socket: URLSessionWebSocketTask, where matches: @Sendable (CampLyricsUpdate) -> Bool
) async throws -> CampLyricsUpdate {
    for _ in 0..<8 {
        let update = try await readUpdate(from: socket)
        if matches(update) { return update }
    }
    throw LyricsTestError.unexpectedMessage
}

private func readUpdate(from socket: URLSessionWebSocketTask) async throws -> CampLyricsUpdate {
    try await withThrowingTaskGroup(of: CampLyricsUpdate.self) { group in
        group.addTask {
            guard case .string(let text) = try await socket.receive() else { throw LyricsTestError.unexpectedMessage }
            return try JSONDecoder().decode(CampLyricsUpdate.self, from: Data(text.utf8))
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
