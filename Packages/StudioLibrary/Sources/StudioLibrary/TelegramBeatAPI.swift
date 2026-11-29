import Foundation

public enum TelegramBeatSyncError: Error, Equatable {
    case invalidChannel
    case invalidToken
    case keychain(Int32)
    case alreadyRunning
    case transportFailure
    case invalidResponse
    case requestFailed(code: Int, retryAfter: Int?)
    case fileTooLarge

    var retryDelay: Duration? {
        switch self {
        case .requestFailed(code: 429, retryAfter: let delay): .seconds(max(1, delay ?? 5))
        case .transportFailure, .requestFailed(code: 500...599, retryAfter: _): .seconds(3)
        default: nil
        }
    }
}

struct TelegramResponse<Value: Decodable>: Decodable {
    private struct Parameters: Decodable {
        let retryAfter: Int?

        enum CodingKeys: String, CodingKey {
            case retryAfter = "retry_after"
        }
    }

    private let ok: Bool
    private let result: Value?
    private let errorCode: Int?
    private let description: String?
    private let parameters: Parameters?

    private enum CodingKeys: String, CodingKey {
        case ok, result, description, parameters
        case errorCode = "error_code"
    }

    static func result(from data: Data, status: Int, checkingFileSize: Bool = false) throws -> Value {
        let response = try? JSONDecoder().decode(Self.self, from: data)
        if (200..<300).contains(status), response?.ok == true, let result = response?.result {
            return result
        }
        if checkingFileSize, response?.description?.localizedCaseInsensitiveContains("file is too big") == true {
            throw TelegramBeatSyncError.fileTooLarge
        }
        if let code = response?.errorCode ?? ((200..<300).contains(status) ? nil : status) {
            throw TelegramBeatSyncError.requestFailed(code: code, retryAfter: response?.parameters?.retryAfter)
        }
        throw TelegramBeatSyncError.invalidResponse
    }
}

struct TelegramRemoteFile: Decodable, Sendable {
    let path: String?
    let size: Int64?

    private enum CodingKeys: String, CodingKey {
        case path = "file_path"
        case size = "file_size"
    }
}

protocol TelegramBeatRemote: Sendable {
    func getUpdates(credential: TelegramBotCredential, offset: Int64, timeout: Int) async throws -> [TelegramBeatUpdate]
    func getFile(credential: TelegramBotCredential, fileID: String) async throws -> TelegramRemoteFile
    func download(credential: TelegramBotCredential, path: String, to url: URL) async throws
}

struct TelegramBeatAPI: TelegramBeatRemote {
    private static let origin = URL(string: "https://api.telegram.org")!
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    func getUpdates(
        credential: TelegramBotCredential, offset: Int64, timeout: Int
    ) async throws -> [TelegramBeatUpdate] {
        try await post("getUpdates", credential: credential, body: UpdatesRequest(offset: offset, timeout: timeout))
    }

    func getFile(credential: TelegramBotCredential, fileID: String) async throws -> TelegramRemoteFile {
        try await post("getFile", credential: credential, body: ["file_id": fileID])
    }

    func download(credential: TelegramBotCredential, path: String, to url: URL) async throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw TelegramBeatSyncError.invalidResponse
        }
        let base = Self.origin.appending(component: "file").appending(component: "bot\(credential.token)")
        let remote = components.reduce(base) { $0.appending(component: String($1)) }
        let request = URLRequest(url: remote, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            let status = try statusCode(response)
            guard status == 200 else {
                throw TelegramBeatSyncError.requestFailed(code: status, retryAfter: nil)
            }
            guard response.expectedContentLength <= TelegramBeatFile.maximumSize else {
                throw TelegramBeatSyncError.fileTooLarge
            }

            try Data().write(to: url, options: .withoutOverwriting)
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            var chunk = Data(capacity: 64 * 1_024)
            var size: Int64 = 0
            for try await byte in bytes {
                size += 1
                guard size <= TelegramBeatFile.maximumSize else { throw TelegramBeatSyncError.fileTooLarge }
                chunk.append(byte)
                if chunk.count == 64 * 1_024 {
                    try Task.checkCancellation()
                    try output.write(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            guard size > 0, response.expectedContentLength < 0 || size == response.expectedContentLength else {
                throw TelegramBeatSyncError.transportFailure
            }
            try output.write(contentsOf: chunk)
            try output.synchronize()
        } catch is URLError {
            // Foundation transport errors can carry the request URL, which includes the token.
            try Task.checkCancellation()
            throw TelegramBeatSyncError.transportFailure
        }
    }

    private func post<Value: Decodable>(
        _ method: String, credential: TelegramBotCredential, body: some Encodable
    ) async throws -> Value {
        let url = Self.origin.appending(component: "bot\(credential.token)").appending(component: method)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        do {
            let (data, response) = try await session.data(for: request)
            return try TelegramResponse<Value>.result(
                from: data, status: statusCode(response), checkingFileSize: method == "getFile")
        } catch is URLError {
            try Task.checkCancellation()
            throw TelegramBeatSyncError.transportFailure
        }
    }

    private func statusCode(_ response: URLResponse) throws -> Int {
        guard let response = response as? HTTPURLResponse else { throw TelegramBeatSyncError.invalidResponse }
        return response.statusCode
    }

    private struct UpdatesRequest: Encodable {
        let offset: Int64
        let timeout: Int
        let allowedUpdates = ["channel_post"]

        enum CodingKeys: String, CodingKey {
            case offset, timeout
            case allowedUpdates = "allowed_updates"
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
