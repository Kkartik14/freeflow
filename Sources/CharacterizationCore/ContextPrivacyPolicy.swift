import Foundation

struct ContextCaptureGeneration: Equatable, Sendable {
    fileprivate let rawValue: UUID
}

struct ContextCaptureGenerationGate: Sendable {
    private var current: ContextCaptureGeneration?

    mutating func begin() -> ContextCaptureGeneration {
        let generation = ContextCaptureGeneration(rawValue: UUID())
        current = generation
        return generation
    }

    func accepts(_ generation: ContextCaptureGeneration) -> Bool {
        current == generation
    }

    mutating func invalidate(_ generation: ContextCaptureGeneration) {
        guard current == generation else { return }
        current = nil
    }

    mutating func invalidateAll() {
        current = nil
    }
}

struct CappedContextText: Equatable, Sendable {
    let text: String
    let wasTruncated: Bool
    let originalUTF8ByteCount: Int
}

enum ContextTextPolicy {
    static let contextSelectionMaximumUTF8Bytes = 12_000
    static let editSelectionMaximumUTF8Bytes = 32_000

    static func cap(_ value: String, maximumUTF8Bytes: Int) -> CappedContextText {
        let originalByteCount = value.utf8.count
        guard maximumUTF8Bytes > 0 else {
            return CappedContextText(
                text: "",
                wasTruncated: !value.isEmpty,
                originalUTF8ByteCount: originalByteCount
            )
        }
        guard originalByteCount > maximumUTF8Bytes else {
            return CappedContextText(
                text: value,
                wasTruncated: false,
                originalUTF8ByteCount: originalByteCount
            )
        }

        var result = ""
        result.reserveCapacity(maximumUTF8Bytes)
        var byteCount = 0
        for character in value {
            let characterBytes = String(character).utf8.count
            guard byteCount + characterBytes <= maximumUTF8Bytes else { break }
            result.append(character)
            byteCount += characterBytes
        }
        return CappedContextText(
            text: result,
            wasTruncated: true,
            originalUTF8ByteCount: originalByteCount
        )
    }

    static func contextSelection(_ value: String) -> CappedContextText {
        cap(value, maximumUTF8Bytes: contextSelectionMaximumUTF8Bytes)
    }

    static func isValidEditSelection(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= editSelectionMaximumUTF8Bytes
    }
}

enum ProviderEndpointMode: Equatable, Sendable {
    case production
    case localDevelopment
}

enum ProviderEndpointError: LocalizedError, Equatable {
    case empty
    case malformed
    case unsupportedScheme
    case insecureTransport
    case nonLoopbackDevelopmentHost
    case credentialsNotAllowed
    case fragmentNotAllowed
    case invalidPort

    var errorDescription: String? {
        switch self {
        case .empty: return "Provider endpoint is empty."
        case .malformed: return "Provider endpoint is malformed."
        case .unsupportedScheme: return "Provider endpoint must use HTTP or HTTPS."
        case .insecureTransport: return "Provider endpoint must use HTTPS."
        case .nonLoopbackDevelopmentHost: return "Insecure local development endpoints must use a loopback host."
        case .credentialsNotAllowed: return "Provider endpoint credentials are not allowed in the URL."
        case .fragmentNotAllowed: return "Provider endpoint fragments are not allowed."
        case .invalidPort: return "Provider endpoint port must be between 1 and 65535."
        }
    }
}

struct ProviderEndpoint: Equatable, Sendable {
    private let components: URLComponents
    private let baseURL: URL

    static func parse(_ rawValue: String, mode: ProviderEndpointMode) throws -> ProviderEndpoint {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProviderEndpointError.empty }
        guard hasValidPercentEscapes(trimmed) else { throw ProviderEndpointError.malformed }
        guard hasValidExplicitPort(trimmed) else { throw ProviderEndpointError.invalidPort }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            throw ProviderEndpointError.malformed
        }
        guard components.user == nil, components.password == nil else {
            throw ProviderEndpointError.credentialsNotAllowed
        }
        guard components.fragment == nil else { throw ProviderEndpointError.fragmentNotAllowed }
        if let port = components.port, !(1...65_535).contains(port) {
            throw ProviderEndpointError.invalidPort
        }
        guard scheme == "https" || scheme == "http" else {
            throw ProviderEndpointError.unsupportedScheme
        }

        if scheme == "http" {
            guard mode == .localDevelopment else { throw ProviderEndpointError.insecureTransport }
            guard Self.isLoopback(host) else {
                throw ProviderEndpointError.nonLoopbackDevelopmentHost
            }
        }

        components.scheme = scheme
        while components.percentEncodedPath.count > 1,
              components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath.removeLast()
        }
        guard let normalizedURL = components.url else { throw ProviderEndpointError.malformed }
        return ProviderEndpoint(components: components, baseURL: normalizedURL)
    }

    func restURL(appending pathComponents: [String]) -> URL {
        var result = components
        var path = result.percentEncodedPath
        for component in pathComponents where !component.isEmpty {
            if !path.hasSuffix("/") { path += "/" }
            path += component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? component
        }
        result.percentEncodedPath = path
        return result.url ?? baseURL
    }

    func realtimeURL() -> URL {
        var result = components
        result.scheme = result.scheme == "https" ? "wss" : "ws"
        var path = result.percentEncodedPath
        if path.hasSuffix("/") { path.removeLast() }
        path += path.hasSuffix("/v1") ? "/realtime" : "/v1/realtime"
        result.percentEncodedPath = path
        var queryItems = result.queryItems ?? []
        if !queryItems.contains(where: { $0.name == "intent" }) {
            queryItems.append(URLQueryItem(name: "intent", value: "transcription"))
        }
        result.queryItems = queryItems
        return result.url ?? baseURL
    }

    var url: URL {
        baseURL
    }

    private static func isLoopback(_ host: String) -> Bool {
        let unwrappedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if unwrappedHost == "localhost" || unwrappedHost == "::1" {
            return true
        }
        let octets = unwrappedHost.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4,
              octets.first == "127" else {
            return false
        }
        return octets.allSatisfy { UInt8($0) != nil }
    }

    private static func hasValidPercentEscapes(_ value: String) -> Bool {
        let scalars = Array(value.unicodeScalars)
        var index = 0
        while index < scalars.count {
            guard scalars[index] == "%" else {
                index += 1
                continue
            }
            guard index + 2 < scalars.count,
                  isASCIIHexDigit(scalars[index + 1]),
                  isASCIIHexDigit(scalars[index + 2]) else {
                return false
            }
            index += 3
        }
        return true
    }

    private static func isASCIIHexDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...70, 97...102:
            return true
        default:
            return false
        }
    }

    private static func hasValidExplicitPort(_ value: String) -> Bool {
        guard let schemeSeparator = value.range(of: "://") else { return true }
        let authorityStart = schemeSeparator.upperBound
        let authorityEnd = value[authorityStart...].firstIndex { character in
            character == "/" || character == "?" || character == "#"
        } ?? value.endIndex
        let authority = value[authorityStart..<authorityEnd]
        guard !authority.isEmpty else { return true }

        let rawPort: Substring?
        if authority.first == "[" {
            guard let closingBracket = authority.firstIndex(of: "]") else { return false }
            let remainder = authority[authority.index(after: closingBracket)...]
            if remainder.isEmpty { return true }
            guard remainder.first == ":" else { return false }
            rawPort = remainder.dropFirst()
        } else if let colon = authority.lastIndex(of: ":") {
            rawPort = authority[authority.index(after: colon)...]
        } else {
            return true
        }

        guard let rawPort, !rawPort.isEmpty,
              rawPort.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }),
              let port = Int(rawPort),
              (1...65_535).contains(port) else {
            return false
        }
        return true
    }
}

enum ProviderValidationCommitPolicy {
    static func canCommit(_ rawValue: String, currentMode: ProviderEndpointMode) -> Bool {
        (try? ProviderEndpoint.parse(rawValue, mode: currentMode)) != nil
    }
}

struct TargetedTextMutation: Equatable, Sendable {
    let value: String
    let cursorLocation: Int

    static func replacingSelection(
        in value: String,
        selectedRange: NSRange,
        with replacement: String
    ) -> TargetedTextMutation? {
        let source = value as NSString
        guard selectedRange.location != NSNotFound,
              selectedRange.location >= 0,
              selectedRange.length >= 0,
              selectedRange.location <= source.length,
              selectedRange.length <= source.length - selectedRange.location else {
            return nil
        }
        let result = NSMutableString(string: value)
        result.replaceCharacters(in: selectedRange, with: replacement)
        let (cursorLocation, overflowed) = selectedRange.location.addingReportingOverflow(
            (replacement as NSString).length
        )
        guard !overflowed else { return nil }
        return TargetedTextMutation(
            value: result as String,
            cursorLocation: cursorLocation
        )
    }
}

enum ClipboardRetentionAction: Equatable, Sendable {
    case leaveUnchanged
    case leaveTranscript(recordInHistory: Bool)
    case publishToHistoryAndRestore

    static func resolve(
        preserveClipboard: Bool,
        keepDictationInHistory: Bool
    ) -> ClipboardRetentionAction {
        switch (preserveClipboard, keepDictationInHistory) {
        case (true, false):
            return .leaveUnchanged
        case (true, true):
            return .publishToHistoryAndRestore
        case (false, false):
            return .leaveTranscript(recordInHistory: false)
        case (false, true):
            return .leaveTranscript(recordInHistory: true)
        }
    }
}

enum ClipboardRestorePolicy {
    static func shouldRestore(
        expectedChangeCount: Int,
        currentChangeCount: Int,
        expectedOwnershipToken: String,
        currentOwnershipToken: String?
    ) -> Bool {
        currentChangeCount == expectedChangeCount
            && currentOwnershipToken == expectedOwnershipToken
    }
}

enum TargetedTextInsertionOutcome: Equatable, Sendable {
    case inserted
    case insertedCursorRestoreFailed
    case unsupported
}

struct DeliveryFocusedElement: Equatable, Sendable {
    struct Frame: Equatable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct SelectionState: Equatable, Sendable {
        let location: Int
        let length: Int
        let valueDigest: String
    }

    let role: String
    let subrole: String?
    let identifier: String?
    let frame: Frame?
    let selectionState: SelectionState
}

struct DeliveryTarget: Equatable, Sendable {
    let focusIdentity: UUID
    let processIdentifier: Int32
    let bundleIdentifier: String?
    let windowTitle: String?
    let focusedElement: DeliveryFocusedElement
}

enum ProviderRedirectPolicy {
    static func allowsRedirect(from source: URL?, to destination: URL?) -> Bool {
        guard let source,
              let destination,
              let normalizedSource = normalizedHTTPURL(source),
              let normalizedDestination = normalizedHTTPURL(destination),
              let sourceComponents = URLComponents(url: normalizedSource, resolvingAgainstBaseURL: false),
              let destinationComponents = URLComponents(url: normalizedDestination, resolvingAgainstBaseURL: false),
              let sourceScheme = sourceComponents.scheme?.lowercased(),
              let destinationScheme = destinationComponents.scheme?.lowercased(),
              let sourceHost = sourceComponents.host?.lowercased(),
              let destinationHost = destinationComponents.host?.lowercased() else {
            return false
        }
        let mode: ProviderEndpointMode = sourceScheme == "http" ? .localDevelopment : .production
        guard (try? ProviderEndpoint.parse(normalizedSource.absoluteString, mode: mode)) != nil,
              (try? ProviderEndpoint.parse(normalizedDestination.absoluteString, mode: mode)) != nil else {
            return false
        }
        guard sourceScheme == destinationScheme,
              sourceHost == destinationHost,
              effectivePort(for: sourceComponents) == effectivePort(for: destinationComponents) else {
            return false
        }
        if sourceScheme == "https" {
            return true
        }
        guard sourceScheme == "http" else { return false }
        return true
    }

    private static func normalizedHTTPURL(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            return nil
        }
        switch scheme {
        case "https", "http":
            break
        case "wss":
            components.scheme = "https"
        case "ws":
            components.scheme = "http"
        default:
            return nil
        }
        return components.url
    }

    private static func effectivePort(for components: URLComponents) -> Int? {
        if let port = components.port { return port }
        switch components.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

enum DeliveryDecision: Equatable, Sendable {
    case deliver
    case copyOnly
}

struct DeliveryGeneration: Equatable, Sendable {
    fileprivate let rawValue: UUID
}

struct DeliveryGenerationGate: Sendable {
    private var current: DeliveryGeneration?

    mutating func begin() -> DeliveryGeneration {
        let generation = DeliveryGeneration(rawValue: UUID())
        current = generation
        return generation
    }

    func accepts(_ generation: DeliveryGeneration) -> Bool {
        current == generation
    }

    mutating func invalidate(_ generation: DeliveryGeneration) {
        guard current == generation else { return }
        current = nil
    }

    mutating func invalidateAll() {
        current = nil
    }
}

enum DeliveryPolicy {
    static func decision(expected: DeliveryTarget?, current: DeliveryTarget?) -> DeliveryDecision {
        guard let expected, let current, expected == current else { return .copyOnly }
        return .deliver
    }
}
