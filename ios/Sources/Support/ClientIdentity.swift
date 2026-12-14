import Foundation
import Security
import UIKit
import os

/// Identity the server sees in `AUTH`: a display name and a 16-byte id that is stable for the
/// life of the install.
///
/// The id lives in the Keychain because it has to survive app updates (UserDefaults does too,
/// but a Keychain item with `AfterFirstUnlock` is the idiomatic home for "a secret the app
/// owns"). `UserDefaults` is the fallback for the rare device where `SecItemAdd` fails — a
/// wiped id costs nothing worse than the server forgetting this client.
struct ClientIdentity {

    /// Exactly 16 bytes, as `ControlServer.kt` reads `bytes(16)` without a length prefix.
    let id: Data

    /// What the Android side shows in its own UI. `UIDevice.current.name` is the user's device
    /// name; on iOS 16+ it returns a generic "iPhone" unless the app has the entitlement, which
    /// is fine — the server only uses it as a label.
    let name: String

    private static let keychainService = "com.f0n3.client"
    private static let keychainAccount = "clientId"
    private static let defaultsKey = "com.f0n3.clientId"

    init() {
        self.id = ClientIdentity.loadOrCreateId()
        self.name = UIDevice.current.name
    }

    // MARK: - Persistence

    private static func loadOrCreateId() -> Data {
        if let stored = readKeychain(), stored.count == 16 { return stored }
        if let stored = UserDefaults.standard.data(forKey: defaultsKey), stored.count == 16 {
            // The Keychain lost it (or was never written): put it back so the next launch is
            // fast, then carry on with the value the server already knows.
            _ = writeKeychain(stored)
            return stored
        }
        var fresh = Data(count: 16)
        let generated = fresh.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            return SecRandomCopyBytes(kSecRandomDefault, 16, base) == errSecSuccess
        }
        // SecRandomCopyBytes failing is effectively impossible; a UUID still gives 16 usable
        // bytes rather than leaving the id empty.
        if !generated {
            let uuid = UUID().uuid
            fresh = withUnsafeBytes(of: uuid) { Data($0) }
        }
        if !writeKeychain(fresh) {
            UserDefaults.standard.set(fresh, forKey: defaultsKey)
        }
        return fresh
    }

    private static func readKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    @discardableResult
    private static func writeKeychain(_ data: Data) -> Bool {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(identity as CFDictionary)

        var attributes = identity
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess {
            Log.net.error("keychain write failed: \(status, privacy: .public)")
        }
        return status == errSecSuccess
    }
}
