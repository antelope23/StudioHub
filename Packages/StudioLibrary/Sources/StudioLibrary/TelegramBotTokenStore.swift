import Foundation
import Security

public struct TelegramBotTokenStore: Sendable {
    public static let service = "com.studiohub.library.telegram"
    public let account: String

    public init(account: String = "beat-sync") {
        self.account = account
    }

    public func save(_ token: String) throws {
        let credential = try TelegramBotCredential(token)
        let value: [String: Any] = [kSecValueData as String: Data(credential.token.utf8)]
        let status = SecItemAdd(query.merging(value) { _, new in new } as CFDictionary, nil)
        let result = status == errSecDuplicateItem
            ? SecItemUpdate(query as CFDictionary, value as CFDictionary)
            : status
        guard result == errSecSuccess else { throw TelegramBeatSyncError.keychain(result) }
    }

    func credential() throws -> TelegramBotCredential {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess else { throw TelegramBeatSyncError.keychain(status) }
        guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            throw TelegramBeatSyncError.invalidToken
        }
        return try TelegramBotCredential(token)
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }
}

struct TelegramBotCredential: Sendable {
    let id: Int64
    let token: String

    init(_ value: String) throws {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].utf8.allSatisfy({ (48...57).contains($0) }),
              let id = Int64(parts[0]), id > 0,
              parts[1].utf8.allSatisfy({
                  switch $0 {
                  case 45, 48...57, 65...90, 95, 97...122: true
                  default: false
                  }
              })
        else { throw TelegramBeatSyncError.invalidToken }
        self.id = id
        self.token = token
    }
}
