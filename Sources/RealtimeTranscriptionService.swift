import Foundation
import os.log

private let realtimeLog = OSLog(subsystem: "com.zachlatta.freeflow", category: "RealtimeTranscription")

/// Implementations must support concurrent receive, serialized send, and
/// idempotent cancel calls from different executors.
protocol RealtimeWebSocketTransport: AnyObject, Sendable {
    func resume()
    func send(
        _ message: URLSessionWebSocketTask.Message,
        completionHandler: @escaping @Sendable (Error?) -> Void
    )
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: RealtimeWebSocketTransport {}

protocol RealtimeTimeoutToken: AnyObject, Sendable {
    func cancel()
}

protocol RealtimeTimeoutScheduler: Sendable {
    func schedule(
        after delay: TimeInterval,
        operation: @escaping @Sendable () -> Void
    ) -> RealtimeTimeoutToken
}

private final class DispatchRealtimeTimeoutToken: RealtimeTimeoutToken, @unchecked Sendable {
    private let workItem: DispatchWorkItem

    init(workItem: DispatchWorkItem) {
        self.workItem = workItem
    }

    func cancel() {
        workItem.cancel()
    }
}

private struct DispatchRealtimeTimeoutScheduler: RealtimeTimeoutScheduler {
    func schedule(
        after delay: TimeInterval,
        operation: @escaping @Sendable () -> Void
    ) -> RealtimeTimeoutToken {
        let workItem = DispatchWorkItem(block: operation)
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + delay,
            execute: workItem
        )
        return DispatchRealtimeTimeoutToken(workItem: workItem)
    }
}

enum RealtimeTranscriptionError: LocalizedError {
    case invalidBaseURL(String)
    case notConnected
    case serviceAlreadyUsed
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
        case .serviceAlreadyUsed:
            return "Realtime transcription service instances cannot be restarted"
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
        let allowLocalDevelopmentHTTP: Bool

        init(
            baseURL: String,
            apiKey: String,
            model: String,
            language: String?,
            allowLocalDevelopmentHTTP: Bool = false
        ) {
            self.baseURL = baseURL
            self.apiKey = apiKey
            self.model = model
            self.language = language
            self.allowLocalDevelopmentHTTP = allowLocalDevelopmentHTTP
        }
    }

    private let config: Configuration
    private let timeouts: RealtimeTranscriptionTimeouts
    private let socketFactory: @Sendable (URLRequest) -> RealtimeWebSocketTransport
    private let timeoutScheduler: RealtimeTimeoutScheduler
    private let maximumPendingSendBytes: Int
    private let retainedSession: URLSession?
    private var task: RealtimeWebSocketTransport?
    private var receiveTask: Task<Void, Never>?

    private let stateQueue = DispatchQueue(label: "com.zachlatta.freeflow.realtime.state")
    private var runID: UUID?
    private var finalization = RealtimeTranscriptionFinalizationState()
    private var partialText = ""
    private var partialUpdateHandler: ((String) -> Void)?
    private var finalContinuation: CheckedContinuation<String, Error>?
    private var commitTimeout: RealtimeTimeoutToken?
    private var idleTimeout: RealtimeTimeoutToken?
    private var overallTimeout: RealtimeTimeoutToken?
    private var commitTimeoutID: UUID?
    private var idleTimeoutID: UUID?
    private var overallTimeoutID: UUID?

    private struct PendingSend {
        let text: String
        let operation: String
        let runID: UUID
        let byteCount: Int
    }

    private var pendingSends: [PendingSend] = []
    private var pendingSendBytes = 0
    private var sendInFlight = false

    /// Published on the main queue as partial transcript updates. Storage is
    /// synchronized because sample, URLSession, cancellation, and UI callbacks
    /// can arrive on different executors.
    var onPartialUpdate: ((String) -> Void)? {
        get { stateQueue.sync { partialUpdateHandler } }
        set { stateQueue.sync { partialUpdateHandler = newValue } }
    }

    init(
        config: Configuration,
        session: URLSession? = nil,
        timeouts: RealtimeTranscriptionTimeouts? = nil,
        socketFactory: (@Sendable (URLRequest) -> RealtimeWebSocketTransport)? = nil,
        timeoutScheduler: RealtimeTimeoutScheduler = DispatchRealtimeTimeoutScheduler(),
        maximumPendingSendBytes: Int = 2 * 1_024 * 1_024
    ) {
        self.config = config
        let resolvedTimeouts = timeouts ?? Self.timeoutPreferences()
        self.timeouts = resolvedTimeouts
        if let socketFactory {
            self.retainedSession = nil
            self.socketFactory = socketFactory
        } else {
            let providerSession = session ?? ProviderURLSessionFactory.makeEphemeralSession(
                timeout: resolvedTimeouts.overall
            )
            self.retainedSession = providerSession
            self.socketFactory = { request in
                providerSession.webSocketTask(with: request)
            }
        }
        self.timeoutScheduler = timeoutScheduler
        self.maximumPendingSendBytes = max(1, maximumPendingSendBytes)
    }

    deinit {
        retainedSession?.invalidateAndCancel()
    }

    // MARK: Lifecycle

    func start() throws {
        guard let wsURL = Self.deriveWebSocketURL(
            baseURL: config.baseURL,
            model: config.model,
            language: config.language,
            allowLocalDevelopmentHTTP: config.allowLocalDevelopmentHTTP
        ) else {
            throw RealtimeTranscriptionError.invalidBaseURL(config.baseURL)
        }

        var request = URLRequest(url: wsURL)
        if !config.apiKey.isEmpty {
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }

        let socket = socketFactory(request)
        let newRunID = UUID()
        let accepted = stateQueue.sync { () -> Bool in
            guard task == nil, runID == nil, !finalization.isTerminal else { return false }
            task = socket
            runID = newRunID
            return true
        }
        guard accepted else {
            throw RealtimeTranscriptionError.serviceAlreadyUsed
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
        sendSessionUpdate()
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
        enqueueSend(
            [
                "type": "input_audio_buffer.append",
                "audio": data.base64EncodedString(),
            ],
            operation: "input_audio_buffer.append"
        )
    }

    /// Signal end-of-input and wait for the one item acknowledged by the
    /// matching `input_audio_buffer.committed` event.
    func commitAndAwaitFinal() async throws -> String {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var immediate: RealtimeTranscriptionFinalizationOutcome?
                var active: UUID?
                stateQueue.sync {
                    let outcome = finalization.beginFinalWait(
                        isConnected: runID != nil && task != nil
                    )
                    switch outcome {
                    case .accepted:
                        finalContinuation = continuation
                        if let runID, task != nil {
                            active = runID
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
                guard let runID = active else {
                    continuation.resume(throwing: RealtimeTranscriptionError.notConnected)
                    return
                }

                guard scheduleFinalTimeouts(runID: runID) else { return }
                enqueueSend(
                    ["type": "input_audio_buffer.commit"],
                    operation: "input_audio_buffer.commit"
                )
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    // MARK: Receive loop

    private func receiveLoop(runID: UUID, socket: RealtimeWebSocketTransport) async {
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
            let handler: ((String) -> Void)? = self.stateQueue.sync {
                guard self.runID == runID, !self.finalization.isTerminal else { return nil }
                return self.partialUpdateHandler
            }
            handler?(text)
        }
    }

    // MARK: Sends and terminal transition

    private func enqueueSend(
        _ payload: [String: Any],
        operation: String
    ) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            failCurrentSend(operation: operation, message: "Could not encode request")
            return
        }

        var nextSend: PendingSend?
        var overflow: (UUID, RealtimeTranscriptionFinalizationOutcome)?
        stateQueue.sync {
            guard let runID, task != nil, !finalization.isTerminal else { return }
            let byteCount = data.count
            guard byteCount <= maximumPendingSendBytes,
                  pendingSendBytes <= maximumPendingSendBytes - byteCount else {
                overflow = (
                    runID,
                    finalization.failSend(
                        operation: operation,
                        message: "Outbound realtime queue exceeded \(maximumPendingSendBytes) bytes"
                    )
                )
                return
            }
            let pending = PendingSend(
                text: text,
                operation: operation,
                runID: runID,
                byteCount: byteCount
            )
            pendingSends.append(pending)
            pendingSendBytes += byteCount
            if !sendInFlight {
                sendInFlight = true
                nextSend = pendingSends.removeFirst()
            }
        }
        if let (runID, outcome) = overflow {
            complete(outcome, runID: runID)
        } else if let nextSend {
            performSend(nextSend)
        }
    }

    private func performSend(_ pending: PendingSend) {
        let socket: RealtimeWebSocketTransport? = stateQueue.sync {
            guard runID == pending.runID, !finalization.isTerminal else { return nil }
            return task
        }
        guard let socket else { return }
        socket.send(.string(pending.text)) { [weak self] error in
            self?.finishSend(pending, error: error)
        }
    }

    private func finishSend(_ pending: PendingSend, error: Error?) {
        var nextSend: PendingSend?
        var failure: RealtimeTranscriptionFinalizationOutcome?
        stateQueue.sync {
            guard runID == pending.runID else { return }
            pendingSendBytes = max(0, pendingSendBytes - pending.byteCount)
            if let error {
                os_log(.error, log: realtimeLog, "send failed: %{public}@", error.localizedDescription)
                failure = finalization.failSend(
                    operation: pending.operation,
                    message: error.localizedDescription
                )
                pendingSends.removeAll()
                pendingSendBytes = 0
                sendInFlight = false
            } else if pendingSends.isEmpty {
                sendInFlight = false
            } else {
                nextSend = pendingSends.removeFirst()
            }
        }
        if let failure {
            complete(failure, runID: pending.runID)
        } else if let nextSend {
            performSend(nextSend)
        }
    }

    private func failCurrentSend(operation: String, message: String) {
        let failure: (UUID, RealtimeTranscriptionFinalizationOutcome)? = stateQueue.sync {
            guard let runID else { return nil }
            return (runID, finalization.failSend(operation: operation, message: message))
        }
        if let (runID, outcome) = failure {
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
        socket: RealtimeWebSocketTransport?,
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
            pendingSends.removeAll()
            pendingSendBytes = 0
            sendInFlight = false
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
        let armed = stateQueue.sync { () -> Bool in
            guard self.runID == runID, !finalization.isTerminal else { return false }
            commitTimeoutID = commitID
            idleTimeoutID = idleID
            overallTimeoutID = overallID
            return true
        }
        guard armed else { return false }

        let commit = timeoutScheduler.schedule(after: timeouts.commitAcknowledgement) { [weak self] in
            self?.handleTimeout(.commitAcknowledgement, runID: runID, timeoutID: commitID)
        }
        let idle = timeoutScheduler.schedule(after: timeouts.idle) { [weak self] in
            self?.handleTimeout(.idle, runID: runID, timeoutID: idleID)
        }
        let overall = timeoutScheduler.schedule(after: timeouts.overall) { [weak self] in
            self?.handleTimeout(.overall, runID: runID, timeoutID: overallID)
        }
        let accepted = stateQueue.sync { () -> Bool in
            guard self.runID == runID,
                  !finalization.isTerminal,
                  commitTimeoutID == commitID,
                  idleTimeoutID == idleID,
                  overallTimeoutID == overallID else { return false }
            commitTimeout = commit
            idleTimeout = idle
            overallTimeout = overall
            return true
        }
        guard accepted else {
            commit.cancel()
            idle.cancel()
            overall.cancel()
            return false
        }
        return true
    }

    private func resetIdleTimeout(runID: UUID) {
        let replacementID = UUID()
        let armed = stateQueue.sync { () -> Bool in
            guard self.runID == runID, idleTimeoutID != nil, !finalization.isTerminal else {
                return false
            }
            idleTimeout?.cancel()
            idleTimeout = nil
            idleTimeoutID = replacementID
            return true
        }
        guard armed else { return }

        let replacement = timeoutScheduler.schedule(after: timeouts.idle) { [weak self] in
            self?.handleTimeout(.idle, runID: runID, timeoutID: replacementID)
        }
        let accepted = stateQueue.sync { () -> Bool in
            guard self.runID == runID,
                  idleTimeoutID == replacementID,
                  !finalization.isTerminal else {
                return false
            }
            idleTimeout = replacement
            return true
        }
        if !accepted {
            replacement.cancel()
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

    private func sendSessionUpdate() {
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
        enqueueSend(
            ["type": "session.update", "session": session],
            operation: "session.update"
        )
    }

    static func deriveWebSocketURL(
        baseURL: String,
        model: String,
        language: String?,
        allowLocalDevelopmentHTTP: Bool = false
    ) -> URL? {
        RealtimeEndpoint.deriveWebSocketURL(
            baseURL: baseURL,
            mode: allowLocalDevelopmentHTTP ? .localDevelopment : .production
        )
    }
}
