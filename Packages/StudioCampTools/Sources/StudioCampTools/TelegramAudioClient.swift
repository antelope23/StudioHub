import Foundation

struct TelegramAudioClient: Sendable {
    typealias Upload = @Sendable (URLRequest, URL) async throws -> (Data, URLResponse)

    private static let session = URLSession(configuration: .ephemeral)
    private let readToken: @Sendable () throws -> String
    private let upload: Upload

    init(readToken: @escaping @Sendable () throws -> String, upload: @escaping Upload) {
        self.readToken = readToken
        self.upload = upload
    }

    init(tokenStore: CampBounceTokenStore) {
        self.init(readToken: tokenStore.read) { request, body in
            try await Self.session.upload(for: request, fromFile: body, delegate: TelegramUploadDelegate())
        }
    }

    func sendAudio(_ audio: URL, title: String, delivery: CampBounceDelivery, bodyFile: URL) async throws -> Int64 {
        try Task.checkCancellation()
        let chatID = delivery.chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chatID.isEmpty else { throw CampBounceError.invalidChatID }
        let caption = try delivery.caption()
        let token = try CampBounceTokenStore.validated(readToken())
        guard let endpoint = URL(string: "https://api.telegram.org/bot\(token)/sendAudio") else {
            throw CampBounceError.invalidToken
        }

        let boundary = "StudioHub-\(UUID())"
        var fields = [("chat_id", chatID), ("title", title)]
        if !caption.isEmpty { fields.append(("caption", caption)) }
        try writeMultipart(to: bodyFile, audio: audio, fields: fields, boundary: boundary)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse
        do {
            try Task.checkCancellation()
            (data, response) = try await upload(request, bodyFile)
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            // URLSession errors can contain the request URL, which includes the token.
            throw CampBounceError.telegramTransport((error as? URLError)?.errorCode)
        }
        guard let http = response as? HTTPURLResponse else { throw CampBounceError.invalidTelegramResponse }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        guard (200..<300).contains(http.statusCode), reply?.ok != false else {
            throw CampBounceError.telegramRejected(httpStatus: http.statusCode, errorCode: reply?.errorCode)
        }
        guard let id = reply?.result?.messageID else { throw CampBounceError.invalidTelegramResponse }
        return id
    }

    private func writeMultipart(to url: URL, audio: URL, fields: [(String, String)], boundary: String) throws {
        let header = fields.map { name, value in
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }.joined() + "--\(boundary)\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"bounce.m4a\"\r\n"
            + "Content-Type: audio/mp4\r\n\r\n"

        try Data(header.utf8).write(to: url)
        let body = try FileHandle(forWritingTo: url)
        defer { try? body.close() }
        let source = try FileHandle(forReadingFrom: audio)
        defer { try? source.close() }
        try body.seekToEnd()
        while let chunk = try source.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try body.write(contentsOf: chunk)
        }
        try body.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    private struct Reply: Decodable {
        struct Message: Decodable {
            let messageID: Int64

            enum CodingKeys: String, CodingKey {
                case messageID = "message_id"
            }
        }

        let ok: Bool
        let result: Message?
        let errorCode: Int?

        enum CodingKeys: String, CodingKey {
            case ok, result
            case errorCode = "error_code"
        }
    }
}

private final class TelegramUploadDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
