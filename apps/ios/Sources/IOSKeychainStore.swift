import Foundation
import Security

/// Secure iOS Keychain store (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) for paired
/// Tailscale/localhost host URL and bearer pairing token. Zero plaintext credentials ever enter `UserDefaults`.
final class IOSKeychainStore {
    struct StoredCredentials: Equatable, Sendable {
        let hostURL: URL
        let token: String?
    }

    private let service: String

    private enum Account {
        static let hostURL = "paired_host_url"
        static let bearerToken = "paired_host_token"
    }

    init(service: String = "sh.superspace.ios.host") {
        self.service = service
    }

    func loadCredentials() -> StoredCredentials? {
        guard let rawURL = readString(account: Account.hostURL)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty,
              let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        let token = readString(account: Account.bearerToken)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return StoredCredentials(
            hostURL: url,
            token: (token?.isEmpty == false) ? token : nil
        )
    }

    @discardableResult
    func saveCredentials(hostURL: URL, token: String?) -> Bool {
        let savedURL = writeString(hostURL.absoluteString, account: Account.hostURL)
        let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedToken.isEmpty {
            deleteItem(account: Account.bearerToken)
            return savedURL
        }
        let savedToken = writeString(trimmedToken, account: Account.bearerToken)
        return savedURL && savedToken
    }

    func clearCredentials() {
        deleteItem(account: Account.hostURL)
        deleteItem(account: Account.bearerToken)
    }

    func loadToken(forOrigin origin: String) -> String? {
        let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return readString(account: "origin_token:\(trimmed)")
    }

    @discardableResult
    func saveToken(_ token: String, forOrigin origin: String) -> Bool {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !trimmedToken.isEmpty else { return false }
        return writeString(trimmedToken, account: "origin_token:\(trimmedOrigin)")
    }

    // MARK: - Keychain Primitives

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private func readString(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private func writeString(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query = baseQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            for (k, v) in attributes {
                addQuery[k] = v
            }
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private func deleteItem(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}
