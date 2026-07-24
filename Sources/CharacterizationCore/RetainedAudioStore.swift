import Foundation

enum RetainedAudioStoreError: LocalizedError {
    case invalidFileName(String)
    case removalNotVerified(String)
    case unsafeDirectory(String)

    var errorDescription: String? {
        switch self {
        case .invalidFileName(let fileName):
            return "The retained audio filename is not app-owned: \(fileName)"
        case .removalNotVerified(let fileName):
            return "The retained audio file still exists after deletion: \(fileName)"
        case .unsafeDirectory(let path):
            return "The retained audio directory is not a direct, non-symlink directory: \(path)"
        }
    }
}

struct RetainedAudioCopyError: LocalizedError {
    let copyError: Error
    let cleanupError: Error

    var errorDescription: String? {
        "Retained audio copy failed: \(copyError.localizedDescription). "
            + "Partial-copy cleanup also failed: \(cleanupError.localizedDescription)"
    }
}

struct RetainedAudioReconciliationReport: Equatable {
    var restoredFileNames: [String] = []
    var quarantinedFileNames: [String] = []
    var deletedFileNames: [String] = []
    var failures: [String] = []
}

struct RetainedAudioHistoryCommitError: LocalizedError {
    let historyError: Error
    let compensationError: Error?

    var errorDescription: String? {
        let historyMessage = "History commit failed: \(historyError.localizedDescription)"
        guard let compensationError else { return historyMessage }
        return historyMessage
            + ". Retained audio cleanup also failed: \(compensationError.localizedDescription)"
    }
}

enum RetainedAudioHistoryTransaction {
    static func commit<Result>(
        audioFileName: String?,
        appendHistory: () throws -> Result,
        compensateAudio: (String) throws -> Void
    ) throws -> Result {
        do {
            return try appendHistory()
        } catch {
            var compensationError: Error?
            if let audioFileName {
                do {
                    try compensateAudio(audioFileName)
                } catch {
                    compensationError = error
                }
            }
            throw RetainedAudioHistoryCommitError(
                historyError: error,
                compensationError: compensationError
            )
        }
    }
}

enum RetainedAudioStore {
    static let quarantineDirectoryName = ".quarantine"
    static let quarantineRetentionInterval: TimeInterval = 7 * 24 * 60 * 60

    static func isOwnedFileName(_ fileName: String) -> Bool {
        guard fileName.hasSuffix(".wav") else { return false }
        let stem = String(fileName.dropLast(4))
        guard let identifier = UUID(uuidString: stem) else { return false }
        return fileName == identifier.uuidString + ".wav"
    }

    static func fileURL(for fileName: String, in directory: URL) throws -> URL {
        guard isOwnedFileName(fileName) else {
            throw RetainedAudioStoreError.invalidFileName(fileName)
        }
        try requireDirectDirectory(directory)
        return directory.appendingPathComponent(fileName, isDirectory: false)
    }

    static func prepareDirectory(
        _ directory: URL,
        fileManager: FileManager = .default
    ) throws {
        if fileManager.fileExists(atPath: directory.path) {
            try requireDirectDirectory(directory)
        } else {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try requireDirectDirectory(directory)
        }
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    static func copy(
        from sourceURL: URL,
        to directory: URL,
        fileManager: FileManager = .default
    ) throws -> (fileName: String, fileURL: URL) {
        try prepareDirectory(directory, fileManager: fileManager)
        let fileName = UUID().uuidString + ".wav"
        let destinationURL = try fileURL(for: fileName, in: directory)
        do {
            try fileManager.copyItem(at: sourceURL, to: destinationURL)
            try fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: destinationURL.path
            )
            return (fileName, destinationURL)
        } catch {
            do {
                try remove(fileName: fileName, from: directory, fileManager: fileManager)
            } catch let cleanupError {
                throw RetainedAudioCopyError(copyError: error, cleanupError: cleanupError)
            }
            throw error
        }
    }

    static func remove(
        fileName: String,
        from directory: URL,
        fileManager: FileManager = .default
    ) throws {
        let url = try fileURL(for: fileName, in: directory)
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
        guard !fileManager.fileExists(atPath: url.path) else {
            throw RetainedAudioStoreError.removalNotVerified(fileName)
        }
    }

    static func reconcile(
        directory: URL,
        referencedFileNames: Set<String>,
        now: Date = Date(),
        quarantineRetentionInterval: TimeInterval = RetainedAudioStore.quarantineRetentionInterval,
        fileManager: FileManager = .default
    ) throws -> RetainedAudioReconciliationReport {
        try prepareDirectory(directory, fileManager: fileManager)
        let quarantineDirectory = directory.appendingPathComponent(
            quarantineDirectoryName,
            isDirectory: true
        )
        try prepareDirectory(quarantineDirectory, fileManager: fileManager)

        let references = Set(referencedFileNames.filter(isOwnedFileName))
        var report = RetainedAudioReconciliationReport()
        var quarantinedThisRun: Set<String> = []
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey
        ]

        var quarantinedURLs = try fileManager.contentsOfDirectory(
            at: quarantineDirectory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        )

        // If a previously unavailable database becomes readable again, restore any
        // still-quarantined audio it references before considering expiration.
        for quarantinedURL in quarantinedURLs {
            let fileName = quarantinedURL.lastPathComponent
            guard references.contains(fileName), isRegularNonSymlink(quarantinedURL) else { continue }
            do {
                try fileManager.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: quarantinedURL.path
                )
            } catch {
                report.failures.append("Unable to secure \(fileName): \(error.localizedDescription)")
                continue
            }
            let restoredURL = try fileURL(for: fileName, in: directory)
            guard !fileManager.fileExists(atPath: restoredURL.path) else { continue }
            do {
                try fileManager.moveItem(at: quarantinedURL, to: restoredURL)
                try fileManager.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: restoredURL.path
                )
                report.restoredFileNames.append(fileName)
            } catch {
                report.failures.append("Unable to restore \(fileName): \(error.localizedDescription)")
            }
        }

        let rootURLs = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        )
        for rootURL in rootURLs {
            let fileName = rootURL.lastPathComponent
            guard fileName != quarantineDirectoryName,
                  isOwnedFileName(fileName),
                  isRegularNonSymlink(rootURL) else {
                continue
            }
            if references.contains(fileName) {
                do {
                    try fileManager.setAttributes(
                        [.posixPermissions: 0o600],
                        ofItemAtPath: rootURL.path
                    )
                } catch {
                    report.failures.append("Unable to secure \(fileName): \(error.localizedDescription)")
                }
                continue
            }
            let destinationURL = quarantineDirectory.appendingPathComponent(fileName)
            guard !fileManager.fileExists(atPath: destinationURL.path) else {
                report.failures.append("Unable to quarantine \(fileName): a quarantine copy already exists")
                continue
            }
            do {
                try fileManager.moveItem(at: rootURL, to: destinationURL)
                quarantinedThisRun.insert(fileName)
                try fileManager.setAttributes(
                    [.posixPermissions: 0o600, .modificationDate: now],
                    ofItemAtPath: destinationURL.path
                )
                report.quarantinedFileNames.append(fileName)
            } catch {
                report.failures.append("Unable to quarantine \(fileName): \(error.localizedDescription)")
            }
        }

        quarantinedURLs = try fileManager.contentsOfDirectory(
            at: quarantineDirectory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        )
        for quarantinedURL in quarantinedURLs {
            let fileName = quarantinedURL.lastPathComponent
            guard isOwnedFileName(fileName),
                  !references.contains(fileName),
                  !quarantinedThisRun.contains(fileName),
                  isRegularNonSymlink(quarantinedURL),
                  let modifiedAt = try? quarantinedURL.resourceValues(
                    forKeys: [.contentModificationDateKey]
                  ).contentModificationDate,
                  now.timeIntervalSince(modifiedAt) >= quarantineRetentionInterval else {
                continue
            }
            do {
                try fileManager.removeItem(at: quarantinedURL)
                guard !fileManager.fileExists(atPath: quarantinedURL.path) else {
                    throw RetainedAudioStoreError.removalNotVerified(fileName)
                }
                report.deletedFileNames.append(fileName)
            } catch {
                report.failures.append("Unable to delete quarantined \(fileName): \(error.localizedDescription)")
            }
        }

        report.restoredFileNames.sort()
        report.quarantinedFileNames.sort()
        report.deletedFileNames.sort()
        report.failures.sort()
        return report
    }

    private static func isRegularNonSymlink(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private static func requireDirectDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw RetainedAudioStoreError.unsafeDirectory(url.path)
        }
    }
}
