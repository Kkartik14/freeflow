import Foundation

enum PlaintextCredentialFileError: LocalizedError, Equatable {
    case unreadable(path: String, message: String)
    case corrupt(path: String)
    case writeFailed(path: String, message: String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let path, let message):
            return "Could not read the legacy settings file at \(path): \(message)"
        case .corrupt(let path):
            return "The legacy settings file at \(path) is not valid credential JSON and was preserved for inspection."
        case .writeFailed(let path, let message):
            return "Could not rewrite the legacy settings file at \(path): \(message)"
        }
    }
}

/// The pre-Keychain plaintext `.settings` JSON, read only as a migration source.
///
/// Nothing writes new credentials here. The only mutation is removing entries that have
/// been durably migrated into the Keychain, so secrets do not remain on disk in cleartext.
struct PlaintextCredentialFile {
    /// The global marker the old implementation wrote into the same dictionary as the
    /// credentials. It gated migration for *every* account, so once any one account was
    /// examined the rest could never migrate. It is never treated as a credential.
    static let legacyMigrationMarkerKey = "keychain_migration_done"

    let url: URL

    init(url: URL) {
        self.url = url
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// Returns the stored credentials, excluding the legacy marker.
    ///
    /// A missing file is not an error. A file that exists but cannot be read or parsed
    /// throws, and is left untouched on disk for inspection.
    func loadAll() throws -> [String: String] {
        guard exists else { return [:] }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PlaintextCredentialFileError.unreadable(
                path: url.path,
                message: error.localizedDescription
            )
        }

        guard let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw PlaintextCredentialFileError.corrupt(path: url.path)
        }

        var credentials = decoded
        credentials.removeValue(forKey: Self.legacyMigrationMarkerKey)
        return credentials
    }

    /// Removes the named accounts. Deletes the file outright once no credential remains,
    /// rather than leaving an empty cleartext file and its legacy marker behind.
    ///
    /// Callers must only invoke this after the destination store has verified its readback.
    func removeAccounts(_ accounts: Set<String>) throws {
        guard exists else { return }

        let remaining = try loadAll().filter { !accounts.contains($0.key) }

        guard !remaining.isEmpty else {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                throw PlaintextCredentialFileError.writeFailed(
                    path: url.path,
                    message: error.localizedDescription
                )
            }
            return
        }

        try write(remaining)
    }

    /// Writes owner-only from creation.
    ///
    /// The previous implementation wrote atomically and only then applied `0600`, leaving
    /// the credentials briefly readable at the default umask.
    private func write(_ credentials: [String: String]) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(credentials)
        } catch {
            throw PlaintextCredentialFileError.writeFailed(
                path: url.path,
                message: error.localizedDescription
            )
        }

        let temporaryURL = url.deletingLastPathComponent()
            .appendingPathComponent(".settings.\(UUID().uuidString).tmp")

        guard FileManager.default.createFile(
            atPath: temporaryURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw PlaintextCredentialFileError.writeFailed(
                path: temporaryURL.path,
                message: "The replacement settings file could not be created."
            )
        }

        do {
            // `usingNewMetadataOnly` is required: by default `replaceItemAt` carries the
            // *original* file's metadata over, which would reinstate the pre-existing
            // permissions and discard the 0600 the replacement was created with.
            _ = try FileManager.default.replaceItemAt(
                url,
                withItemAt: temporaryURL,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw PlaintextCredentialFileError.writeFailed(
                path: url.path,
                message: error.localizedDescription
            )
        }
    }
}
