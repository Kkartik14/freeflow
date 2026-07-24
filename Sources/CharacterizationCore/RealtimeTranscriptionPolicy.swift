import Foundation

enum RealtimeTranscriptionTimeoutStage: String, Equatable {
    case commitAcknowledgement
    case idle
    case overall
}

struct RealtimeTranscriptionTimeouts: Equatable {
    let commitAcknowledgement: TimeInterval
    let idle: TimeInterval
    let overall: TimeInterval

    static let defaults = RealtimeTranscriptionTimeouts(
        commitAcknowledgement: 3,
        idle: 4,
        overall: 20
    )

    static func validated(
        commitAcknowledgement: TimeInterval?,
        idle: TimeInterval?,
        overall: TimeInterval?
    ) -> RealtimeTranscriptionTimeouts {
        RealtimeTranscriptionTimeouts(
            commitAcknowledgement: valid(
                commitAcknowledgement,
                range: 0.25...30,
                fallback: defaults.commitAcknowledgement
            ),
            idle: valid(
                idle,
                range: 0.25...30,
                fallback: defaults.idle
            ),
            overall: valid(
                overall,
                range: 1...120,
                fallback: defaults.overall
            )
        )
    }

    private static func valid(
        _ value: TimeInterval?,
        range: ClosedRange<TimeInterval>,
        fallback: TimeInterval
    ) -> TimeInterval {
        BoundedTimeoutPreference.resolve(
            value,
            defaultValue: fallback,
            allowedRange: range
        )
    }
}

enum BoundedTimeoutPreference {
    static func resolve(
        _ value: TimeInterval?,
        defaultValue: TimeInterval,
        allowedRange: ClosedRange<TimeInterval>
    ) -> TimeInterval {
        guard let value, value.isFinite, allowedRange.contains(value) else {
            return defaultValue
        }
        return value
    }
}

enum RealtimeTranscriptionFinalizationFailure: Equatable {
    case secondFinalWaiter
    case notConnected
    case sendFailed(operation: String, message: String)
    case timedOut(RealtimeTranscriptionTimeoutStage)
    case serverError(code: String, message: String)
    case closedBeforeFinal
    case cancelled
}

enum RealtimeTranscriptionFinalizationOutcome: Equatable {
    case accepted
    case pending
    case completed(String)
    case failed(RealtimeTranscriptionFinalizationFailure)
}

struct RealtimeTranscriptionFinalizationState {
    private var waiterClaimed = false
    private var isAwaitingFinal = false
    private var expectedItemID: String?
    private var terminalOutcome: RealtimeTranscriptionFinalizationOutcome?

    var committedItemID: String? { expectedItemID }
    var isTerminal: Bool { terminalOutcome != nil }

    mutating func beginFinalWait(isConnected: Bool) -> RealtimeTranscriptionFinalizationOutcome {
        guard !waiterClaimed else {
            return .failed(.secondFinalWaiter)
        }
        waiterClaimed = true

        if let terminalOutcome {
            return terminalOutcome
        }
        guard isConnected else {
            return finish(.failed(.notConnected))
        }
        isAwaitingFinal = true
        return .accepted
    }

    mutating func receiveCommitted(itemID: String) -> RealtimeTranscriptionFinalizationOutcome {
        guard isAwaitingFinal, terminalOutcome == nil, expectedItemID == nil,
              !itemID.isEmpty else {
            return .pending
        }
        expectedItemID = itemID
        return .pending
    }

    mutating func receiveCompleted(
        itemID: String,
        transcript: String
    ) -> RealtimeTranscriptionFinalizationOutcome {
        guard isAwaitingFinal, terminalOutcome == nil,
              let expectedItemID, itemID == expectedItemID else {
            return .pending
        }
        return finish(.completed(transcript))
    }

    mutating func failSend(
        operation: String,
        message: String
    ) -> RealtimeTranscriptionFinalizationOutcome {
        finish(.failed(.sendFailed(operation: operation, message: message)))
    }

    mutating func timeout(
        _ stage: RealtimeTranscriptionTimeoutStage
    ) -> RealtimeTranscriptionFinalizationOutcome {
        finish(.failed(.timedOut(stage)))
    }

    mutating func failServer(
        code: String,
        message: String
    ) -> RealtimeTranscriptionFinalizationOutcome {
        finish(.failed(.serverError(code: code, message: message)))
    }

    mutating func closeBeforeFinal() -> RealtimeTranscriptionFinalizationOutcome {
        finish(.failed(.closedBeforeFinal))
    }

    mutating func cancel() -> RealtimeTranscriptionFinalizationOutcome {
        finish(.failed(.cancelled))
    }

    private mutating func finish(
        _ outcome: RealtimeTranscriptionFinalizationOutcome
    ) -> RealtimeTranscriptionFinalizationOutcome {
        guard terminalOutcome == nil else { return .pending }
        terminalOutcome = outcome
        isAwaitingFinal = false
        return outcome
    }
}

enum TranscriptionResponseEnvelopeError: Error, Equatable {
    case malformedJSON
    case missingText
}

enum TranscriptionResponseEnvelope {
    static func text(from data: Data) throws -> String {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw TranscriptionResponseEnvelopeError.malformedJSON
        }
        guard let envelope = object as? [String: Any],
              let text = envelope["text"] as? String else {
            throw TranscriptionResponseEnvelopeError.missingText
        }
        return text
    }
}

enum RealtimeFallbackCoordinator {
    static func resolve(
        realtime: () async throws -> String,
        closeRealtime: () async -> Void,
        fileFallback: () async throws -> String
    ) async throws -> String {
        do {
            try Task.checkCancellation()
            return try await realtime()
        } catch is CancellationError {
            await closeRealtime()
            throw CancellationError()
        } catch {
            await closeRealtime()
            try Task.checkCancellation()
            return try await fileFallback()
        }
    }
}
