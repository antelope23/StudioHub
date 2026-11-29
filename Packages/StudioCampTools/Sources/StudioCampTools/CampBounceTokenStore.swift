import Foundation
import Security

/// Stores a Telegram bot credential as a generic password in the macOS Keychain.
public struct CampBounceTokenStore: Sendable {
    private let account: String
    private let service: String

    public init(account: String = "default", service: String = "com.studiohub.camp-bounce.telegram") {
        self.account = account
        self.service = service
    }

    public func save(_ token: String) throws {
        let data = Data(try Self.validated(token).utf8)
        let query = query
        let values = [kSecValueData as String: data] as CFDictionary
        var status = SecItemUpdate(query as CFDictionary, values)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, values)
            }
        }
        guard status == errSecSuccess else { throw CampBounceError.keychain(status) }
    }

    public func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CampBounceError.keychain(status)
        }
    }

    func read() throws -> String {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { throw CampBounceError.tokenMissing }
        guard status == errSecSuccess else { throw CampBounceError.keychain(status) }
        guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            throw CampBounceError.invalidToken
        }
        return try Self.validated(token)
    }

    static func validated(_ input: String) throws -> String {
        let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.wholeMatch(of: /[0-9]+:[a-zA-Z0-9_-]+/) != nil else {
            throw CampBounceError.invalidToken
        }
        return token
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
