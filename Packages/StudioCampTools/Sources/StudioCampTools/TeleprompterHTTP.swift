import Foundation

enum TeleprompterHTTP {
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let maximumHeaderSize = 8 * 1024
    static let maximumEditMessageSize = 1024 * 1024

    static func loadPage() throws -> String {
        guard let url = Bundle.module.url(forResource: "Teleprompter", withExtension: "html") else {
            throw CampLyricsError.teleprompterPageUnavailable
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func response(to request: Data, path: String, template: String, webSocketPort: UInt16?) -> Data? {
        guard request.count <= maximumHeaderSize else { return reply(status: "431 Request Header Fields Too Large") }
        guard let end = request.range(of: headerEnd) else { return nil }
        guard let header = String(data: request[..<end.lowerBound], encoding: .utf8),
              let line = header.components(separatedBy: "\r\n").first else { return reply(status: "400 Bad Request") }
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else {
            return reply(status: "400 Bad Request")
        }
        guard parts[0] == "GET" else { return reply(status: "405 Method Not Allowed", headers: "Allow: GET\r\n") }
        guard parts[1] == path else {
            return reply(status: "404 Not Found",
                         body: Data("Ссылка на телесуфлёр недействительна. Отсканируйте текущий QR-код в Camp Tools на Mac.".utf8),
                         headers: "Content-Type: text/plain; charset=utf-8\r\n")
        }
        guard let webSocketPort else { return reply(status: "503 Service Unavailable") }
        let html = template.replacingOccurrences(of: "__STUDIOHUB_SOCKET_PORT__", with: String(webSocketPort))
            .replacingOccurrences(of: "__STUDIOHUB_SOCKET_MAX_MESSAGE_SIZE__", with: String(maximumEditMessageSize))
        return reply(
            status: "200 OK", body: Data(html.utf8),
            headers: "Content-Type: text/html; charset=utf-8\r\n"
        )
    }

    private static func reply(status: String, body: Data = Data(), headers: String = "") -> Data {
        let header = "HTTP/1.1 \(status)\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
            + "Referrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n"
            + "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src ws:; frame-ancestors 'none'\r\n"
            + headers + "\r\n"
        var response = Data(header.utf8)
        response.append(body)
        return response
    }
}
