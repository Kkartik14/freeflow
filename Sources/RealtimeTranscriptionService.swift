import Foundation
import os.log

private let realtimeLog = OSLog(subsystem: "com.zachlatta.freeflow", category: "RealtimeTranscription")

enum RealtimeTranscriptionError: LocalizedError {
    case invalidBaseURL(String)
    case notConnected
    case finalWaiterAlreadyRegistered
    case sendFailed(operation: String, message: String)
    case timedOut(RealtimeTranscriptionTimeoutStage)
    case serverError(code: String, message: String)
    case closedBeforeFinal

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let url):
            return "Cannot derive a WebSocket URL from \(url)"
        case .notConnected:
            return "Realtime transcription socket is not connected"
        case .finalWaiterAlreadyRegistered:
            return "Realtime transcription already has a final-result waiter"
        case .sendFailed(let operation, let message):
            return "Realtime \(operation) send failed: \(message)"
        case .timedOut(let stage):
            return "Realtime transcription timed out while waiting for \(stage.rawValue)"
        case .serverError(let code, let message):
            return "Realtime server error [\(code)]: \(message)"
        case .closedBeforeFinal:
            return "Realtime socket closed before emitting the final transcript"
        }
    }
}

final class RealtimeTranscriptionService: @unchecked Sendable {
    struct Configuration {
        let baseURL: String
        let apiKey: String
        let model: String
        let language: String?
    }

    private let config: Configuration
    private let session: URLSession
    private let timeouts: RealtimeTranscriptionTimeouts
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?

    private let stateQueue = DispatchQueue(label: "com.zachlatta.freeflow.realtime.state")
    private var runID: UUID?
    private var finalization = RealtimeTranscriptionFinalizationState()
    private var partialText = ""
    private var finalContinuation: CheckedContinuation<String, Error>?
    private var commitTimeout: DispatchWorkItem?
    private var idleTimeout: DispatchWorkItem?
    private var overallTimeout: DispatchWorkItem?
    private var commitTimeoutID: UUID?
    private var idleTimeoutID: UUID?
    private var overallTimeoutID: UUID?

    /// Published on the main queue as partial transcript updates. Every queued
    /// publication revalidates the local socket generation before it can escape.
    var onPartialUpdate: ((String) -> Void)?

    init(
        config: Configuration,
        session: URLSession = .shared,
        timeouts: RealtimeTranscriptionTimeouts? = nil
    ) {
        self.config = config
        self.session = session
        self.timeouts = timeouts ?? Self.timeoutPreferences()
    }

    // MARK: Lifecycle

    func start() throws {
        guard let wsURL = Self.deriveWebSocketURL(
            baseURL: config.baseURL,
            model: config.model,
            language: config.language
        ) else {
            throw RealtimeTranscriptionError.invalidBaseURL(config.baseURL)
        }

        var request = URLRequest(url: wsURL)
        if !config.apiKey.isEmpty {
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }

        let socket = session.webSocketTask(with: request)
        let newRunID = UUID()
        let accepted = stateQueue.sync { () -> Bool in
            guard task == nil, runID == nil else { return false }
            task = socket
            runID = newRunID
            return true
        }
        guard accepted else {
            throw RealtimeTranscriptionError.notConnected
        }

        socket.resume()
        let receiveTask = Task { [weak self, weak socket] in
            guard let self, let socket else { return }
            await self.receiveLoop(runID: newRunID, socket: socket)
        }
        let retainedReceiveTask = stateQueue.sync { () -> Bool in
            guard runID == newRunID else { return false }
            self.receiveTask = receiveTask
            return true
        }
        guard retainedReceiveTask else {
            receiveTask.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
            throw RealtimeTranscriptionError.notConnected
        }
        sendSessionUpdate(runID: newRunID, socket: socket)
    }

    /// Fence late events, cancel every timeout/receive operation, close the
    /// socket, and fail the waiter with cancellation. Safe to call repeatedly.
    func cancel() {
        let terminal: (UUID, RealtimeTranscriptionFinalizationOutcome)? = stateQueue.sync {
            guard let runID else { return nil }
            return (runID, finalization.cancel())
        }
        guard let (runID, outcome) = terminal else { return }
        complete(outcome, runID: runID)
    }

    // MARK: Producer

    func appendPCM16(_ data: Data) {
        guard !data.isEmpty else { return }
        let active: (UUID, URLSessionWebSocketTask)? = stateQueue.sync {
            guard let runID, let task, !finalization.isTerminal else { return nil }
            return (runID, task)
        }
        guard let (runID, socket) = active else { return }
        send(
            [
                "type": "input_audio_buffer.append",
                "audio": data.base64EncodedString(),
            ],
            operation: "input_audio_buffer.append",
            runID: runID,
            over: socket
        )
    }

    /// Signal end-of-input and wait for the one item acknowledged by the
    /// matching `input_audio_buffer.committed` event.
    func commitAndAwaitFinal() async throws -> String {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var immediate: RealtimeTranscriptionFinalizationOutcome?
                var active: (UUID, URLSessionWebSocketTask)?
                stateQueue.sync {
                    let outcome = finalization.beginFinalWait(
                        isConnected: runID != nil && task != nil
                    )
                    switch outcome {
                    case .accepted:
                        finalContinuation = continuation
                        if let runID, let task {
                            active = (runID, task)
                        } else {
                            immediate = .failed(.notConnected)
                        }
                    default:
                        immediate = outcome
                    }
                }

                if let immediate {
                    resume(continuation, with: immediate)
                    return
                }
                guard let (runID, socket) = active else {
                    continuation.resume(throwing: RealtimeTranscriptionError.notConnected)
                    return
                }

                guard scheduleFinalTimeouts(runID: runID) else { return }
                send(
                    ["type": "input_audio_buffer.commit"],
                    operation: "input_audio_buffer.commit",
                    runID: runID,
                    over: socket
                )
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    // MARK: Receive loop

    private func receiveLoop(runID: UUID, socket: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            let isCurrent = stateQueue.sync {
                self.runID == runID && !finalization.isTerminal
            }
            guard isCurrent else { return }
            do {
                let message = try await socket.receive()
                switch message {
                case .string(let text):
                    handleServerEvent(text, runID: runID)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        handleServerEvent(text, runID: runID)
                    }
                @unknown default:
                    break
                }
            } catch is CancellationError {
                return
            } catch {
                finishWithClose(runID: runID)
                return
            }
        }
    }

    private func finishWithClose(runID: UUID) {
        let outcome: RealtimeTranscriptionFinalizationOutcome? = stateQueue.sync {
            guard self.runID == runID else { return nil }
            return finalization.closeBeforeFinal()
        }
        if let outcome {
            complete(outcome, runID: runID)
        }
    }

    private func handleServerEvent(_ text: String, runID: UUID) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let eventType = json["type"] as? String else {
            return
        }

        switch eventType {
        case "conversation.item.input_audio_transcription.delta":
            guard let delta = json["delta"] as? String, !delta.isEmpty else { return }
            let snapshot: String? = stateQueue.sync {
                guard self.runID == runID, !finalization.isTerminal else { return nil }
                if let expectedItemID = finalization.committedItemID {
                    guard json["item_id"] as? String == expectedItemID else { return nil }
                }
                partialText += delta
                return partialText
            }
            if let snapshot {
                resetIdleTimeout(runID: runID)
                reportPartial(snapshot, runID: runID)
            }

        case "input_audio_buffer.committed":
            guard let itemID = json["item_id"] as? String else { return }
            let accepted = stateQueue.sync { () -> Bool in
                guard self.runID == runID else { return false }
                _ = finalization.receiveCommitted(itemID: itemID)
                return finalization.committedItemID == itemID
            }
            if accepted {
                resetIdleTimeout(runID: runID)
                stateQueue.sync {
                    commitTimeout?.cancel()
                    commitTimeout = nil
                    commitTimeoutID = nil
                }
            }

        case "conversation.item.input_audio_transcription.completed":
            guard let itemID = json["item_id"] as? String,
                  let transcript = json["transcript"] as? String else { return }
            let outcome: RealtimeTranscriptionFinalizationOutcome? = stateQueue.sync {
                guard self.runID == runID else { return nil }
                return finalization.receiveCompleted(itemID: itemID, transcript: transcript)
            }
            if case .completed = outcome {
                complete(outcome ?? .pending, runID: runID)
            }

        case "error":
            let errObj = json["error"] as? [String: Any]
            let code = errObj?["code"] as? String ?? "unknown"
            let message = errObj?["message"] as? String ?? "unknown realtime error"
            os_log(.error, log: realtimeLog, "server error [%{public}@]: %{public}@", code, message)
            let outcome: RealtimeTranscriptionFinalizationOutcome? = stateQueue.sync {
                guard self.runID == runID else { return nil }
                return finalization.failServer(code: code, message: message)
            }
            if let outcome {
                complete(outcome, runID: runID)
            }

        default:
            break
        }
    }

    private func reportPartial(_ text: String, runID: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let isCurrent = self.stateQueue.sync {
                self.runID == runID && !self.finalization.isTerminal
            }
            guard isCurrent else { return }
            self.onPartialUpdate?(text)
        }
    }

    // MARK: Sends and terminal transition

    private func send(
        _ payload: [String: Any],
        operation: String,
        runID: UUID,
        over socket: URLSessionWebSocketTask
    ) {
        let isCurrent = stateQueue.sync {
            self.runID == runID && self.task === socket && !finalization.isTerminal
        }
        guard isCurrent else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            handleSendFailure(
                operation: operation,
                message: "Could not encode request",
                runID: runID
            )
            return
        }
        socket.send(.string(text)) { [weak self] error in
            guard let self, let error else { return }
            os_log(.error, log: realtimeLog, "send failed: %{public}@", error.localizedDescription)
            self.handleSendFailure(
                operation: operation,
                message: error.localizedDescription,
                runID: runID
            )
        }
    }

    private func handleSendFailure(operation: String, message: String, runID: UUID) {
        let outcome: RealtimeTranscriptionFinalizationOutcome? = stateQueue.sync {
            guard self.runID == runID else { return nil }
            return finalization.failSend(operation: operation, message: message)
        }
        if let outcome {
            complete(outcome, runID: runID)
        }
    }

    private func complete(_ outcome: RealtimeTranscriptionFinalizationOutcome, runID: UUID) {
        switch outcome {
        case .completed, .failed:
            break
        case .accepted, .pending:
            return
        }
        let resources = detachResources(runID: runID)
        guard let resources else { return }
        resources.receiveTask?.cancel()
        resources.socket?.cancel(with: .normalClosure, reason: nil)
        if let continuation = resources.continuation {
            resume(continuation, with: outcome)
        }
    }

    private func detachResources(
        runID: UUID
    ) -> (
        continuation: CheckedContinuation<String, Error>?,
        socket: URLSessionWebSocketTask?,
        receiveTask: Task<Void, Never>?
    )? {
        stateQueue.sync {
            guard self.runID == runID else { return nil }
            self.runID = nil
            let continuation = finalContinuation
            finalContinuation = nil
            let socket = task
            task = nil
            let receiveTask = self.receiveTask
            self.receiveTask = nil
            cancelTimeoutsLocked()
            return (continuation, socket, receiveTask)
        }
    }

    private func resume(
        _ continuation: CheckedContinuation<String, Error>,
        with outcome: RealtimeTranscriptionFinalizationOutcome
    ) {
        switch outcome {
        case .completed(let transcript):
            continuation.resume(returning: transcript)
        case .failed(let failure):
            continuation.resume(throwing: error(for: failure))
        case .accepted, .pending:
            continuation.resume(throwing: RealtimeTranscriptionError.closedBeforeFinal)
        }
    }

    private func error(for failure: RealtimeTranscriptionFinalizationFailure) -> Error {
        switch failure {
        case .secondFinalWaiter:
            return RealtimeTranscriptionError.finalWaiterAlreadyRegistered
        case .notConnected:
            return RealtimeTranscriptionError.notConnected
        case .sendFailed(let operation, let message):
            return RealtimeTranscriptionError.sendFailed(operation: operation, message: message)
        case .timedOut(let stage):
            return RealtimeTranscriptionError.timedOut(stage)
        case .serverError(let code, let message):
            return RealtimeTranscriptionError.serverError(code: code, message: message)
        case .closedBeforeFinal:
            return RealtimeTranscriptionError.closedBeforeFinal
        case .cancelled:
            return CancellationError()
        }
    }

    // MARK: Timeouts

    private func scheduleFinalTimeouts(runID: UUID) -> Bool {
        let commitID = UUID()
        let idleID = UUID()
        let overallID = UUID()
        let commit = timeoutWorkItem(.commitAcknowledgement, runID: runID, timeoutID: commitID)
        let idle = timeoutWorkItem(.idle, runID: runID, timeoutID: idleID)
        let overall = timeoutWorkItem(.overall, runID: runID, timeoutID: overallID)
        let accepted = stateQueue.sync { () -> Bool in
            guard self.runID == runID, !finalization.isTerminal else { return false }
            commitTimeout = commit
            idleTimeout = idle
            overallTimeout = overall
            commitTimeoutID = commitID
            idleTimeoutID = idleID
            overallTimeoutID = overallID
            return true
        }
        guard accepted else { return false }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + timeouts.commitAcknowledgement,
            execute: commit
        )
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + timeouts.idle,
            execute: idle
        )
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + timeouts.overall,
            execute: overall
        )
        return true
    }

    private func resetIdleTimeout(runID: UUID) {
        let replacementID = UUID()
        let replacement = timeoutWorkItem(.idle, runID: runID, timeoutID: replacementID)
        let accepted = stateQueue.sync { () -> Bool in
            guard self.runID == runID, idleTimeout != nil, !finalization.isTerminal else {
                return false
            }
            idleTimeout?.cancel()
            idleTimeout = replacement
            idleTimeoutID = replacementID
            return true
        }
        guard accepted else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + timeouts.idle,
            execute: replacement
        )
    }

    private func timeoutWorkItem(
        _ stage: RealtimeTranscriptionTimeoutStage,
        runID: UUID,
        timeoutID: UUID
    ) -> DispatchWorkItem {
        DispatchWorkItem { [weak self] in
            self?.handleTimeout(stage, runID: runID, timeoutID: timeoutID)
        }
    }

    private func handleTimeout(
        _ stage: RealtimeTranscriptionTimeoutStage,
        runID: UUID,
        timeoutID: UUID
    ) {
        let outcome: RealtimeTranscriptionFinalizationOutcome? = stateQueue.sync {
            guard self.runID == runID else { return nil }
            let isCurrentTimeout: Bool
            switch stage {
            case .commitAcknowledgement:
                isCurrentTimeout = commitTimeoutID == timeoutID
            case .idle:
                isCurrentTimeout = idleTimeoutID == timeoutID
            case .overall:
                isCurrentTimeout = overallTimeoutID == timeoutID
            }
            guard isCurrentTimeout else { return nil }
            if stage == .commitAcknowledgement,
               finalization.committedItemID != nil {
                return nil
            }
            return finalization.timeout(stage)
        }
        if let outcome {
            complete(outcome, runID: runID)
        }
    }

    private func cancelTimeoutsLocked() {
        commitTimeout?.cancel()
        idleTimeout?.cancel()
        overallTimeout?.cancel()
        commitTimeout = nil
        idleTimeout = nil
        overallTimeout = nil
        commitTimeoutID = nil
        idleTimeoutID = nil
        overallTimeoutID = nil
    }

    private static func timeoutPreferences() -> RealtimeTranscriptionTimeouts {
        let defaults = UserDefaults.standard
        return .validated(
            commitAcknowledgement: defaults.object(forKey: "realtime_commit_timeout_seconds") == nil
                ? nil
                : defaults.double(forKey: "realtime_commit_timeout_seconds"),
            idle: defaults.object(forKey: "realtime_idle_timeout_seconds") == nil
                ? nil
                : defaults.double(forKey: "realtime_idle_timeout_seconds"),
            overall: defaults.object(forKey: "realtime_overall_timeout_seconds") == nil
                ? nil
                : defaults.double(forKey: "realtime_overall_timeout_seconds")
        )
    }

    // MARK: Session configuration and URL derivation

    private func sendSessionUpdate(runID: UUID, socket: URLSessionWebSocketTask) {
        var transcription: [String: Any] = [:]
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty {
            transcription["model"] = model
        }
        if let language = config.language, !language.isEmpty {
            transcription["language"] = language
        }
        let session: [String: Any] = [
            "type": "transcription",
            "audio": [
                "input": [
                    "format": [
                        "type": "audio/pcm",
                        "rate": 24_000,
                    ],
                    "transcription": transcription,
                    "turn_detection": NSNull(),
                ],
            ],
        ]
        send(
            ["type": "session.update", "session": session],
            operation: "session.update",
            runID: runID,
            over: socket
        )
    }

    static func deriveWebSocketURL(
        baseURL: String,
        model: String,
        language: String?
    ) -> URL? {
        RealtimeEndpoint.deriveWebSocketURL(baseURL: baseURL)
    }
}
