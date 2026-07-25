import Foundation

enum TemporaryAudioFileRemoval {
    enum Error: Swift.Error, Equatable {
        case fileStillExists(URL)
    }

    static func removeAndVerify(
        _ fileURL: URL,
        fileExists: (URL) -> Bool,
        removeItem: (URL) throws -> Void
    ) throws {
        guard fileExists(fileURL) else { return }

        do {
            try removeItem(fileURL)
        } catch {
            guard fileExists(fileURL) else { return }
            throw error
        }

        guard !fileExists(fileURL) else {
            throw Error.fileStillExists(fileURL)
        }
    }

    static func ownedRecordingURLs(in directory: URL, candidates: [URL]) -> [URL] {
        let ownedDirectory = directory.standardizedFileURL
        return candidates.filter { candidate in
            let standardized = candidate.standardizedFileURL
            return standardized.deletingLastPathComponent() == ownedDirectory
                && standardized.lastPathComponent.hasPrefix("recording-")
                && standardized.pathExtension.lowercased() == "wav"
        }
    }

    static func staleProcessDirectories(
        in rootDirectory: URL,
        candidates: [URL],
        canAcquireExclusiveOwnership: (URL) -> Bool
    ) -> [URL] {
        let root = rootDirectory.standardizedFileURL
        return candidates.filter { candidate in
            let standardized = candidate.standardizedFileURL
            guard standardized.deletingLastPathComponent() == root else { return false }
            let components = standardized.lastPathComponent.split(separator: "-", maxSplits: 2)
            guard components.count == 3,
                  components[0] == "process",
                  Int32(components[1]) != nil else {
                return false
            }
            return canAcquireExclusiveOwnership(standardized)
        }
    }
}

struct TemporaryAudioFileLease {
    struct Finalization {
        let retainedURL: URL?
        let cleanupError: Error?
    }

    private enum Ownership {
        case active(URL)
        case retained(URL)
        case cleanupPending(URL)
        case empty
    }

    private var ownership: Ownership

    init(fileURL: URL? = nil) {
        ownership = fileURL.map(Ownership.active) ?? .empty
    }

    var fileURL: URL? {
        switch ownership {
        case .active(let url), .retained(let url), .cleanupPending(let url):
            return url
        case .empty:
            return nil
        }
    }

    mutating func finalize(
        discardRequested: Bool,
        recordedFrameCount: Int64,
        hasWriteError: Bool,
        removeItem: (URL) throws -> Void
    ) -> Finalization {
        guard case .active(let fileURL) = ownership else {
            return Finalization(retainedURL: nil, cleanupError: nil)
        }

        let shouldRetain = !discardRequested
            && recordedFrameCount > 0
            && !hasWriteError

        if shouldRetain {
            ownership = .retained(fileURL)
            return Finalization(retainedURL: fileURL, cleanupError: nil)
        }

        do {
            try removeItem(fileURL)
            ownership = .empty
            return Finalization(retainedURL: nil, cleanupError: nil)
        } catch {
            ownership = .cleanupPending(fileURL)
            return Finalization(retainedURL: nil, cleanupError: error)
        }
    }

    mutating func cleanup(removeItem: (URL) throws -> Void) throws {
        guard let fileURL else { return }

        do {
            try removeItem(fileURL)
            ownership = .empty
        } catch {
            ownership = .cleanupPending(fileURL)
            throw error
        }
    }
}
