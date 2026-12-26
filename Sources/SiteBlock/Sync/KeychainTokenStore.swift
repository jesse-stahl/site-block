import Foundation
import Security
import SiteBlockCore

/// Keeps the nell sync refresh token in the login keychain. The device password itself is never stored.
final class KeychainTokenStore: TokenStoring {

    private let service = "today.siteblock.sync"
    private let account = "refresh-token"

    func load() -> String? {
        var query = base()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ token: String?) throws {
        SecItemDelete(base() as CFDictionary)
        guard let token else { return }
        var query = base()
        query[kSecValueData as String] = Data(token.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw SyncError.auth("couldn't save the sign-in to the keychain (\(status))") }
    }

    private func base() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
}
