import Foundation

enum CredentialStoreError: LocalizedError, Equatable {
    case readFailed(account: String, status: Int32)
    case writeFailed(account: String, status: Int32)
    case deleteFailed(account: String, status: Int32)
    case undecodableValue(account: String)
    case readbackFailed(account: String)

    var errorDescription: String? {
        switch self {
        case .readFailed(let account, let status):
            return "Could not read the stored credential \"\(account)\" (Keychain status \(status))."
        case .writeFailed(let account, let status):
            return "Could not save the credential \"\(account)\" (Keychain status \(status))."
        case .deleteFailed(let account, let status):
            return "Could not delete the credential \"\(account)\" (Keychain status \(status))."
        case .undecodableValue(let account):
            return "The stored credential \"\(account)\" is not valid UTF-8."
        case .readbackFailed(let account):
            return "The credential \"\(account)\" did not read back as written and was not trusted."
        }
    }
}

/// Read/write access to one named credential value.
///
/// `load` returning `nil` means the credential is absent. A read that *fails* throws
/// instead, so a storage failure is never mistaken for a missing credential.
protocol CredentialStore: AnyObject {
    func load(account: String) throws -> String?
    func save(_ value: String, account: String) throws
    func delete(account: String) throws
}

extension CredentialStore {
    /// A stored value, treating whitespace-only content as absent.
    ///
    /// The pre-Keychain settings file could hold empty strings, and the app has always
    /// treated those as "not configured".
    func loadNonEmpty(account: String) throws -> String? {
        guard let value = try load(account: account) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Test double. Also used to prove that migration never deletes a source when the
/// destination write or its readback fails.
final class InMemoryCredentialStore: CredentialStore {
    enum Operation: Hashable {
        case load
        case save
        case delete
    }

    private var values: [String: String]
    private let failureProvider: (Operation, String) -> Error?
    /// Values that report success on save but do not actually persist, to exercise
    /// the readback check.
    private let silentlyDroppedAccounts: Set<String>

    private(set) var deletedAccounts: [String] = []

    init(
        values: [String: String] = [:],
        silentlyDroppedAccounts: Set<String> = [],
        failureProvider: @escaping (Operation, String) -> Error? = { _, _ in nil }
    ) {
        self.values = values
        self.silentlyDroppedAccounts = silentlyDroppedAccounts
        self.failureProvider = failureProvider
    }

    var storedAccounts: Set<String> { Set(values.keys) }

    func value(for account: String) -> String? { values[account] }

    func load(account: String) throws -> String? {
        if let error = failureProvider(.load, account) { throw error }
        return values[account]
    }

    func save(_ value: String, account: String) throws {
        if let error = failureProvider(.save, account) { throw error }
        guard !silentlyDroppedAccounts.contains(account) else { return }
        values[account] = value
    }

    func delete(account: String) throws {
        if let error = failureProvider(.delete, account) { throw error }
        values.removeValue(forKey: account)
        deletedAccounts.append(account)
    }
}
