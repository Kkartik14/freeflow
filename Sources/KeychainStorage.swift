import Foundation

/// Keychain-backed credential storage for the app's provider credentials.
///
/// This replaces the previous `AppSettingsStorage`, which kept active credentials as
/// plaintext JSON in Application Support and used Security.framework only to migrate old
/// items *out* of the Keychain. See `local/research/decision-gate-a.md` for the frozen
/// service names, accessibility class, and migration precedence.
enum AppCredentialStorage {
    /// The accounts that live in the Keychain, frozen at Decision Gate A.
    ///
    /// The two URL accounts are stored alongside the two secrets so that there is a single
    /// store and a single migration, and so no writable cleartext file has to survive.
    static let managedAccounts = [
        "groq_api_key",
        "transcription_api_key",
        "api_base_url",
        "transcription_api_url"
    ]

    /// Stateless; the store only carries its service name.
    private static var store: KeychainCredentialStore {
        KeychainCredentialStore.forRunningApp()
    }

    private static var legacyKeychainStore: KeychainCredentialStore {
        KeychainCredentialStore.legacyFreeFlowStore()
    }

    private static var legacySettingsFile: PlaintextCredentialFile? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        let url = appSupport
            .appendingPathComponent(AppName.displayName, isDirectory: true)
            .appendingPathComponent(".settings")
        return PlaintextCredentialFile(url: url)
    }

    /// Moves any credential still held in the plaintext settings file or the legacy
    /// FreeFlow Keychain into the frozen service. Safe to call on every launch.
    ///
    /// Callers must surface the returned failures. A silent failure here is what allowed
    /// the previous implementation to delete a user's only copy of a key.
    static func migrateLegacyCredentials() -> CredentialMigrationReport {
        CredentialMigrator(
            destination: store,
            legacyKeychain: legacyKeychainStore,
            plaintextFile: legacySettingsFile
        )
        .migrate(accounts: managedAccounts)
    }

    /// Returns `nil` when the credential is absent. Throws when storage failed, so an
    /// unreadable Keychain is never presented to the user as an empty field.
    static func load(account: String) throws -> String? {
        try store.loadNonEmpty(account: account)
    }

    static func save(_ value: String, account: String) throws {
        try store.save(value, account: account)
    }

    static func delete(account: String) throws {
        try store.delete(account: account)
    }
}
