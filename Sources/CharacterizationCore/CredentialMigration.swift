import Foundation

enum CredentialSource: Equatable {
    /// Already present in the Keychain under the frozen service. No migration needed.
    case destination
    /// The pre-Keychain plaintext `.settings` JSON.
    case plaintextFile
    /// FreeFlow's own Keychain items, written before FreeFlow moved to the settings file.
    case legacyKeychain
}

struct CredentialResolution: Equatable {
    let value: String?
    let source: CredentialSource?

    var requiresMigration: Bool {
        value != nil && source != .destination
    }

    static let absent = CredentialResolution(value: nil, source: nil)
}

struct CredentialMigrationReport: Equatable {
    var migratedAccounts: [String] = []
    /// Sources that survived a durable destination write but could not be erased. The
    /// credential is safe; the stale copy is not.
    var residualSourceFailures: [String] = []
    /// Accounts whose value could not be established. Sources are left untouched.
    var failures: [String] = []

    var isClean: Bool {
        residualSourceFailures.isEmpty && failures.isEmpty
    }
}

enum CredentialMigration {
    /// Precedence frozen at Decision Gate A: an existing destination value wins, then the
    /// plaintext settings file, then the legacy Keychain.
    ///
    /// A non-empty destination is never overwritten by a source, so a credential the user
    /// has already updated cannot be reverted by a stale copy.
    static func resolve(
        destination: String?,
        plaintextFile: String?,
        legacyKeychain: String?
    ) -> CredentialResolution {
        if let destination = normalized(destination) {
            return CredentialResolution(value: destination, source: .destination)
        }
        if let plaintextFile = normalized(plaintextFile) {
            return CredentialResolution(value: plaintextFile, source: .plaintextFile)
        }
        if let legacyKeychain = normalized(legacyKeychain) {
            return CredentialResolution(value: legacyKeychain, source: .legacyKeychain)
        }
        return .absent
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Moves credentials into the Keychain one account at a time.
///
/// Migration is evaluated per account. The previous implementation kept a single global
/// `keychain_migration_done` marker, so examining the first account permanently stranded
/// every other account's legacy item.
///
/// Migration is idempotent: once a value lands in the destination, `resolve` returns
/// `.destination` and no further work happens on later launches.
struct CredentialMigrator {
    let destination: CredentialStore
    let legacyKeychain: CredentialStore?
    let plaintextFile: PlaintextCredentialFile?

    init(
        destination: CredentialStore,
        legacyKeychain: CredentialStore?,
        plaintextFile: PlaintextCredentialFile?
    ) {
        self.destination = destination
        self.legacyKeychain = legacyKeychain
        self.plaintextFile = plaintextFile
    }

    func migrate(accounts: [String]) -> CredentialMigrationReport {
        var report = CredentialMigrationReport()

        // A corrupt or unreadable settings file must not abort migration of legacy Keychain
        // items, and must not cause the file to be rewritten or deleted.
        var plaintextValues: [String: String] = [:]
        var plaintextIsUsable = false
        if let plaintextFile {
            do {
                plaintextValues = try plaintextFile.loadAll()
                plaintextIsUsable = true
            } catch {
                report.failures.append(error.localizedDescription)
            }
        }

        var plaintextAccountsToErase: Set<String> = []

        for account in accounts {
            let destinationValue: String?
            do {
                destinationValue = try destination.load(account: account)
            } catch {
                // The destination is unhealthy. Establishing nothing is correct: writing
                // could overwrite a value we failed to read, and deleting a source could
                // destroy the last copy.
                report.failures.append(error.localizedDescription)
                continue
            }

            let legacyValue: String?
            do {
                legacyValue = try legacyKeychain?.load(account: account)
            } catch {
                report.failures.append(error.localizedDescription)
                continue
            }

            let resolution = CredentialMigration.resolve(
                destination: destinationValue,
                plaintextFile: plaintextValues[account],
                legacyKeychain: legacyValue
            )

            if resolution.requiresMigration, let value = resolution.value {
                do {
                    try destination.save(value, account: account)
                    // The migrator verifies the destination itself rather than trusting the
                    // store's success return. Deleting a source on the strength of a write
                    // that did not persist is how the previous implementation destroyed
                    // credentials.
                    guard try destination.load(account: account) == value else {
                        report.failures.append(
                            CredentialStoreError.readbackFailed(account: account).localizedDescription
                        )
                        continue
                    }
                } catch {
                    report.failures.append(error.localizedDescription)
                    continue
                }

                report.migratedAccounts.append(account)
            } else if resolution.source != .destination {
                // Nothing anywhere. Leave it alone.
                continue
            }

            // Past this point the destination holds a verified value, so stale copies may
            // be erased. This also runs when the destination already held the value, so a
            // cleanup that failed on an earlier launch is retried rather than leaving a
            // cleartext secret on disk forever.
            if plaintextIsUsable, plaintextValues[account] != nil {
                plaintextAccountsToErase.insert(account)
            }

            if legacyValue != nil {
                do {
                    try legacyKeychain?.delete(account: account)
                } catch {
                    report.residualSourceFailures.append(error.localizedDescription)
                }
            }
        }

        if let plaintextFile, plaintextIsUsable, !plaintextAccountsToErase.isEmpty {
            do {
                try plaintextFile.removeAccounts(plaintextAccountsToErase)
            } catch {
                report.residualSourceFailures.append(error.localizedDescription)
            }
        }

        return report
    }
}
