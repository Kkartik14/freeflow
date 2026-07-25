import Foundation
import Darwin

enum RetainedAudioStoreError: LocalizedError {
    case invalidFileName(String)
    case notOwnedRegularFile(String)
    case removalNotVerified(String)
    case unsafeDirectory(String)

    var errorDescription: String? {
        switch self {
        case .invalidFileName(let fileName):
            return "The retained audio filename is not app-owned: \(fileName)"
        case .notOwnedRegularFile(let fileName):
            return "The retained audio entry is not a regular non-symlink file: \(fileName)"
        case .removalNotVerified(let fileName):
            return "The retained audio file still exists after deletion: \(fileName)"
        case .unsafeDirectory(let path):
            return "The retained audio directory is not a direct, non-symlink directory: \(path)"
        }
    }
}

struct RetainedAudioFileWriteError: LocalizedError {
    let writeError: Error
    let cleanupError: Error

    var errorDescription: String? {
        "Retained audio file write failed: \(writeError.localizedDescription). "
            + "Partial-file cleanup also failed: \(cleanupError.localizedDescription)"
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

    static func quarantineMarkerFileName(for fileName: String) -> String {
        ".\(fileName).quarantined-at"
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
        let pinnedDirectory = try PinnedDirectory(url: directory)
        try pinnedDirectory.secureDirectory()
    }

    static func copy(
        from sourceURL: URL,
        to directory: URL,
        fileManager: FileManager = .default
    ) throws -> (fileName: String, fileURL: URL) {
        try prepareDirectory(directory, fileManager: fileManager)
        let fileName = UUID().uuidString + ".wav"
        let destinationURL = directory.appendingPathComponent(fileName, isDirectory: false)
        do {
            let audioData = try Data(contentsOf: sourceURL)
            let pinnedDirectory = try PinnedDirectory(url: directory)
            try pinnedDirectory.writeNewRegularFile(named: fileName, data: audioData)
            return (fileName, destinationURL)
        } catch {
            throw error
        }
    }

    static func read(
        fileName: String,
        from directory: URL
    ) throws -> Data {
        guard isOwnedFileName(fileName) else {
            throw RetainedAudioStoreError.invalidFileName(fileName)
        }
        return try PinnedDirectory(url: directory).readRegularFile(named: fileName)
    }

    static func remove(
        fileName: String,
        from directory: URL,
        fileManager _: FileManager = .default
    ) throws {
        guard isOwnedFileName(fileName) else {
            throw RetainedAudioStoreError.invalidFileName(fileName)
        }
        let pinnedDirectory = try PinnedDirectory(url: directory)
        guard let kind = try pinnedDirectory.entryKind(fileName) else { return }
        guard kind == .regular else {
            throw RetainedAudioStoreError.notOwnedRegularFile(fileName)
        }
        try pinnedDirectory.removeRegularFile(named: fileName)
    }

    static func reconcile(
        directory: URL,
        referencedFileNames: Set<String>,
        now: Date = Date(),
        quarantineRetentionInterval: TimeInterval = RetainedAudioStore.quarantineRetentionInterval,
        fileManager: FileManager = .default
    ) throws -> RetainedAudioReconciliationReport {
        try prepareDirectory(directory, fileManager: fileManager)
        let root = try PinnedDirectory(url: directory)
        let quarantine = try root.openChildDirectory(
            named: quarantineDirectoryName,
            createIfMissing: true
        )
        try quarantine.secureDirectory()

        let references = Set(referencedFileNames.filter(isOwnedFileName))
        var report = RetainedAudioReconciliationReport()

        // Process only the quarantine snapshot that existed before root orphans
        // are moved. A file quarantined during this run cannot expire this run.
        for fileName in try quarantine.entryNames() where isOwnedFileName(fileName) {
            guard try quarantine.entryKind(fileName) == .regular else { continue }
            do {
                try quarantine.secureRegularFile(named: fileName)
            } catch {
                report.failures.append("Unable to secure \(fileName): \(error.localizedDescription)")
                continue
            }

            let markerName = quarantineMarkerFileName(for: fileName)
            if references.contains(fileName) {
                guard try root.entryKind(fileName) == nil else { continue }
                do {
                    try quarantine.moveEntry(named: fileName, to: root, destinationName: fileName)
                    try root.secureRegularFile(named: fileName)
                    do {
                        try quarantine.removeRegularFileIfPresent(named: markerName)
                    } catch {
                        report.failures.append(
                            "Unable to remove restored-audio quarantine marker for \(fileName): \(error.localizedDescription)"
                        )
                    }
                    report.restoredFileNames.append(fileName)
                } catch {
                    report.failures.append("Unable to restore \(fileName): \(error.localizedDescription)")
                }
                continue
            }

            let quarantinedAt: Date
            do {
                if let markerData = try quarantine.readRegularFileIfPresent(named: markerName) {
                    guard let markerText = String(data: markerData, encoding: .utf8),
                          let timestamp = TimeInterval(markerText) else {
                        report.failures.append("Unable to read quarantine age for \(fileName)")
                        continue
                    }
                    quarantinedAt = Date(timeIntervalSince1970: timestamp)
                } else {
                    // Legacy quarantine entries get a fresh full grace period.
                    try quarantine.writeNewRegularFile(
                        named: markerName,
                        data: Data(String(now.timeIntervalSince1970).utf8)
                    )
                    continue
                }
            } catch {
                report.failures.append("Unable to persist quarantine age for \(fileName): \(error.localizedDescription)")
                continue
            }

            guard now.timeIntervalSince(quarantinedAt) >= quarantineRetentionInterval else { continue }
            do {
                try quarantine.removeRegularFile(named: fileName)
                do {
                    try quarantine.removeRegularFileIfPresent(named: markerName)
                } catch {
                    report.failures.append(
                        "Unable to remove deleted-audio quarantine marker for \(fileName): \(error.localizedDescription)"
                    )
                }
                report.deletedFileNames.append(fileName)
            } catch {
                report.failures.append("Unable to delete quarantined \(fileName): \(error.localizedDescription)")
            }
        }

        for fileName in try root.entryNames() where isOwnedFileName(fileName) {
            guard try root.entryKind(fileName) == .regular else { continue }
            if references.contains(fileName) {
                do {
                    try root.secureRegularFile(named: fileName)
                } catch {
                    report.failures.append("Unable to secure \(fileName): \(error.localizedDescription)")
                }
                continue
            }

            guard try quarantine.entryKind(fileName) == nil else {
                report.failures.append("Unable to quarantine \(fileName): a quarantine copy already exists")
                continue
            }
            do {
                let markerName = quarantineMarkerFileName(for: fileName)
                // Never inherit a stale grace-period marker left from an older
                // restore/delete cleanup failure for the same identifier.
                try quarantine.removeRegularFileIfPresent(named: markerName)
                try root.moveEntry(named: fileName, to: quarantine, destinationName: fileName)
                try quarantine.secureRegularFile(named: fileName)
                try quarantine.writeNewRegularFile(
                    named: markerName,
                    data: Data(String(now.timeIntervalSince1970).utf8)
                )
                report.quarantinedFileNames.append(fileName)
            } catch {
                report.failures.append("Unable to quarantine \(fileName): \(error.localizedDescription)")
            }
        }

        report.restoredFileNames.sort()
        report.quarantinedFileNames.sort()
        report.deletedFileNames.sort()
        report.failures.sort()
        return report
    }

    private static func requireDirectDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw RetainedAudioStoreError.unsafeDirectory(url.path)
        }
    }
}

private final class PinnedDirectory {
    enum EntryKind: Equatable {
        case regular
        case directory
        case symbolicLink
        case other
    }

    private let descriptor: Int32

    init(url: URL) throws {
        let opened = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw Self.posixError() }
        descriptor = opened
    }

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        Darwin.close(descriptor)
    }

    func secureDirectory() throws {
        guard Darwin.fchmod(descriptor, mode_t(0o700)) == 0 else {
            throw Self.posixError()
        }
    }

    func openChildDirectory(named name: String, createIfMissing: Bool) throws -> PinnedDirectory {
        var opened = Darwin.openat(
            descriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        if opened < 0, errno == ENOENT, createIfMissing {
            guard Darwin.mkdirat(descriptor, name, mode_t(0o700)) == 0 || errno == EEXIST else {
                throw Self.posixError()
            }
            opened = Darwin.openat(
                descriptor,
                name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
        }
        guard opened >= 0 else { throw Self.posixError() }
        return PinnedDirectory(descriptor: opened)
    }

    func entryNames() throws -> [String] {
        let duplicated = Darwin.dup(descriptor)
        guard duplicated >= 0 else { throw Self.posixError() }
        guard let directory = Darwin.fdopendir(duplicated) else {
            Darwin.close(duplicated)
            throw Self.posixError()
        }
        defer { Darwin.closedir(directory) }

        var names: [String] = []
        errno = 0
        while let entry = Darwin.readdir(directory) {
            var nameStorage = entry.pointee.d_name
            let name = withUnsafePointer(to: &nameStorage) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != ".", name != ".." {
                names.append(name)
            }
            errno = 0
        }
        guard errno == 0 else { throw Self.posixError() }
        return names.sorted()
    }

    func entryKind(_ name: String) throws -> EntryKind? {
        var information = stat()
        guard Darwin.fstatat(descriptor, name, &information, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Self.posixError()
        }
        switch information.st_mode & S_IFMT {
        case S_IFREG: return .regular
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        default: return .other
        }
    }

    func readRegularFile(named name: String) throws -> Data {
        let opened = try openRegularFile(named: name, flags: O_RDONLY)
        let handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
        return try handle.readToEnd() ?? Data()
    }

    func readRegularFileIfPresent(named name: String) throws -> Data? {
        guard try entryKind(name) != nil else { return nil }
        return try readRegularFile(named: name)
    }

    func writeNewRegularFile(named name: String, data: Data) throws {
        let opened = Darwin.openat(
            descriptor,
            name,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard opened >= 0 else { throw Self.posixError() }
        let handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch let writeError {
            try? handle.close()
            guard Darwin.unlinkat(descriptor, name, 0) == 0 else {
                throw RetainedAudioFileWriteError(
                    writeError: writeError,
                    cleanupError: Self.posixError()
                )
            }
            guard try entryKind(name) == nil else {
                throw RetainedAudioFileWriteError(
                    writeError: writeError,
                    cleanupError: RetainedAudioStoreError.removalNotVerified(name)
                )
            }
            throw writeError
        }
    }

    func secureRegularFile(named name: String) throws {
        let opened = try openRegularFile(named: name, flags: O_RDONLY)
        defer { Darwin.close(opened) }
        guard Darwin.fchmod(opened, mode_t(0o600)) == 0 else {
            throw Self.posixError()
        }
    }

    func moveEntry(named name: String, to destination: PinnedDirectory, destinationName: String) throws {
        guard Darwin.renameat(descriptor, name, destination.descriptor, destinationName) == 0 else {
            throw Self.posixError()
        }
    }

    func removeRegularFile(named name: String) throws {
        guard try entryKind(name) == .regular else {
            throw RetainedAudioStoreError.notOwnedRegularFile(name)
        }
        guard Darwin.unlinkat(descriptor, name, 0) == 0 else {
            throw Self.posixError()
        }
        guard try entryKind(name) == nil else {
            throw RetainedAudioStoreError.removalNotVerified(name)
        }
    }

    func removeRegularFileIfPresent(named name: String) throws {
        guard let kind = try entryKind(name) else { return }
        guard kind == .regular else {
            throw RetainedAudioStoreError.notOwnedRegularFile(name)
        }
        try removeRegularFile(named: name)
    }

    private func openRegularFile(named name: String, flags: Int32) throws -> Int32 {
        let opened = Darwin.openat(descriptor, name, flags | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw Self.posixError() }
        var information = stat()
        guard Darwin.fstat(opened, &information) == 0 else {
            let error = Self.posixError()
            Darwin.close(opened)
            throw error
        }
        guard information.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(opened)
            throw RetainedAudioStoreError.notOwnedRegularFile(name)
        }
        return opened
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
