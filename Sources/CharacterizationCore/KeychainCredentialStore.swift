import Foundation
import Security

/// Generic-password Keychain storage for one service.
///
/// Service names are frozen in `local/research/decision-gate-a.md`. They are deliberately
/// derived from neither `AppName.displayName` nor the running bundle identifier, so that
/// neither the Milestone 2 rename nor the bundle-identifier change migrates secrets twice.
final class KeychainCredentialStore: CredentialStore {
    /// Frozen at Decision Gate A. The `v1` suffix versions the item format.
    static let productionService = "com.kartikgupta.voiceaction.credentials.v1"
    static let developmentService = "com.kartikgupta.voiceaction.dev.credentials.v1"

    private let service: String

    init(service: String) {
        self.service = service
    }

    /// Selects the development service for development builds so they cannot read or
    /// overwrite production credentials. Before the Keychain move that separation came
    /// from the `FreeFlow Dev` Application Support directory.
    static func forRunningApp(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> KeychainCredentialStore {
        let isDevelopmentBuild = bundleIdentifier?.hasSuffix(".dev") ?? false
        return KeychainCredentialStore(service: isDevelopmentBuild ? developmentService : productionService)
    }

    /// The legacy FreeFlow store, read only as a migration source. FreeFlow wrote items
    /// under its own bundle identifier.
    static func legacyFreeFlowStore(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> KeychainCredentialStore {
        KeychainCredentialStore(service: bundleIdentifier ?? "com.zachlatta.freeflow")
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    func load(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            guard let data = result as? Data else {
                throw CredentialStoreError.undecodableValue(account: account)
            }
            guard let value = String(data: data, encoding: .utf8) else {
                throw CredentialStoreError.undecodableValue(account: account)
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw CredentialStoreError.readFailed(account: account, status: status)
        }
    }

    func save(_ value: String, account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw CredentialStoreError.undecodableValue(account: account)
        }

        let query = baseQuery(account: account)
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )

        switch updateStatus {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            var insert = query
            insert[kSecValueData as String] = data
            // Inert on the legacy file keychain, which is the only keychain available to
            // this app: `kSecAttrAccessible` is a data protection keychain attribute and is
            // not stored here (verified — the attribute reads back nil). Items are instead
            // protected by the login keychain's lock state and their ACL. The attribute is
            // set anyway so the item carries the intended policy if the app ever gains the
            // entitlement needed for `kSecUseDataProtectionKeychain`, which currently fails
            // with errSecMissingEntitlement. See `local/research/decision-gate-a.md`.
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw CredentialStoreError.writeFailed(account: account, status: addStatus)
            }
        default:
            throw CredentialStoreError.writeFailed(account: account, status: updateStatus)
        }

        // Migration deletes its source only after this readback succeeds. The previous
        // plaintext implementation swallowed write failures and deleted the source anyway.
        guard let storedValue = try load(account: account), storedValue == value else {
            throw CredentialStoreError.readbackFailed(account: account)
        }
    }

    func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.deleteFailed(account: account, status: status)
        }
    }
}
