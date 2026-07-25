import Foundation

private struct FakeRealtimeSocketError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class ManualRealtimeTimeoutToken: RealtimeTimeoutToken, @unchecked Sendable {
    let delay: TimeInterval
    private let lock = NSLock()
    private var operation: (@Sendable () -> Void)?

    init(delay: TimeInterval, operation: @escaping @Sendable () -> Void) {
        self.delay = delay
        self.operation = operation
    }

    func cancel() {
        lock.lock()
        operation = nil
        lock.unlock()
    }

    func fire() {
        lock.lock()
        let operation = operation
        self.operation = nil
        lock.unlock()
        operation?()
    }
}

private final class ManualRealtimeTimeoutScheduler: RealtimeTimeoutScheduler, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [ManualRealtimeTimeoutToken] = []

    func schedule(
        after delay: TimeInterval,
        operation: @escaping @Sendable () -> Void
    ) -> RealtimeTimeoutToken {
        let token = ManualRealtimeTimeoutToken(delay: delay, operation: operation)
        lock.lock()
        tokens.append(token)
        lock.unlock()
        return token
    }

    func fire(delay: TimeInterval) {
        lock.lock()
        let token = tokens.first { abs($0.delay - delay) < 0.0001 }
        lock.unlock()
        token?.fire()
    }

    var count: Int {
        lock.lock()
        let count = tokens.count
        lock.unlock()
        return count
    }
}

private final class InlineNthRealtimeTimeoutScheduler: RealtimeTimeoutScheduler, @unchecked Sendable {
    private let lock = NSLock()
    private let firingCall: Int
    private var callCount = 0

    init(firingCall: Int) {
        self.firingCall = firingCall
    }

    func schedule(
        after delay: TimeInterval,
        operation: @escaping @Sendable () -> Void
    ) -> RealtimeTimeoutToken {
        let token = ManualRealtimeTimeoutToken(delay: delay, operation: operation)
        lock.lock()
        callCount += 1
        let shouldFire = callCount == firingCall
        lock.unlock()
        if shouldFire {
            token.fire()
        }
        return token
    }
}

private final class FakeRealtimeWebSocket: RealtimeWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var bufferedReceives: [Result<URLSessionWebSocketTask.Message, Error>] = []
    private var receiveWaiters: [CheckedContinuation<URLSessionWebSocketTask.Message, Error>] = []
    private var heldSendCompletions: [(@Sendable (Error?) -> Void)] = []
    private var sentOperationStorage: [String] = []
    private var cancelCountStorage = 0
    private var sendFailures: [String: Error] = [:]
    var holdSendCompletions = false
    var preserveReceiveWaitersOnCancel = false

    func resume() {}

    func failSend(operation: String, message: String) {
        lock.lock()
        sendFailures[operation] = FakeRealtimeSocketError(message: message)
        lock.unlock()
    }

    func send(
        _ message: URLSessionWebSocketTask.Message,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        let operation = Self.operation(from: message)
        lock.lock()
        sentOperationStorage.append(operation)
        let error = sendFailures[operation]
        if holdSendCompletions {
            heldSendCompletions.append(completionHandler)
            lock.unlock()
        } else {
            lock.unlock()
            completionHandler(error)
        }
    }

    func completeNextSend() {
        lock.lock()
        guard !heldSendCompletions.isEmpty else {
            lock.unlock()
            return
        }
        let completion = heldSendCompletions.removeFirst()
        lock.unlock()
        completion(nil)
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !bufferedReceives.isEmpty {
                let result = bufferedReceives.removeFirst()
                lock.unlock()
                continuation.resume(with: result)
            } else {
                receiveWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func emit(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        emit(.string(String(decoding: data, as: UTF8.self)))
    }

    func emit(_ message: URLSessionWebSocketTask.Message) {
        lock.lock()
        if !receiveWaiters.isEmpty {
            let waiter = receiveWaiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: message)
        } else {
            bufferedReceives.append(.success(message))
            lock.unlock()
        }
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.lock()
        cancelCountStorage += 1
        let waiters: [CheckedContinuation<URLSessionWebSocketTask.Message, Error>]
        if preserveReceiveWaitersOnCancel {
            waiters = []
        } else {
            waiters = receiveWaiters
            receiveWaiters.removeAll()
        }
        lock.unlock()
        for waiter in waiters {
            waiter.resume(throwing: CancellationError())
        }
    }

    var sentOperations: [String] {
        lock.lock()
        let operations = sentOperationStorage
        lock.unlock()
        return operations
    }

    var cancelCount: Int {
        lock.lock()
        let count = cancelCountStorage
        lock.unlock()
        return count
    }

    var receiveWaiterCount: Int {
        lock.lock()
        let count = receiveWaiters.count
        lock.unlock()
        return count
    }

    private static func operation(from message: URLSessionWebSocketTask.Message) -> String {
        let text: String
        switch message {
        case .string(let value):
            text = value
        case .data(let data):
            text = String(decoding: data, as: UTF8.self)
        @unknown default:
            return "unknown"
        }
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "unknown"
        }
        return object["type"] as? String ?? "unknown"
    }
}

private final class LockedTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        let value = storage
        lock.unlock()
        return value
    }
}

@main
struct AppContextServiceTests {
    static func main() async {
        testQwenRawOutputIsSummarized()
        testQwenReasoningOutputIsStripped()
        testNonStrippingModelPreservesExistingBehavior()
        testDeprecatedGroqModelsAreNotPredefined()
        testQwenCleanupDisablesReasoning()
        testRealtimeEndpointProductionDelegation()
        testProviderSessionsInstallRedirectPolicy()
        await testRealtimeServiceRejectsSecondWaiterAndWrongItem()
        await testRealtimeTimeoutClosesBeforeFallbackAndFencesLateEvents()
        await testRealtimeTaskCancellationNeverFallsBack()
        await testRealtimeInlineTimeoutsCannotBeLost()
        await testRealtimeSendFailuresPropagate()
        await testRealtimeOutboundQueueIsOrderedAndBounded()
        print("AppContextServiceTests passed")
    }

    private static func testProviderSessionsInstallRedirectPolicy() {
        let session = ProviderURLSessionFactory.makeEphemeralSession(timeout: 5)
        defer { session.invalidateAndCancel() }
        expect(
            session.delegate is ProviderRedirectDelegate,
            "Provider session was created without the redirect policy delegate"
        )
    }

    private static func testQwenRawOutputIsSummarized() {
        let output = """
        The user is replying to an email about the product launch. They likely intend to confirm the next steps. This third sentence should be dropped.
        """

        let summary = AppContextService.activitySummary(from: output, model: "qwen/qwen3.6-27b")

        expectEqual(
            summary,
            "The user is replying to an email about the product launch. They likely intend to confirm the next steps."
        )
    }

    private static func testQwenReasoningOutputIsStripped() {
        let output = """
        <think>
        Hidden chain of thought should never appear in context.
        It contains misleading details.
        </think>
        The user is editing a project note in FreeFlow. They likely intend to tighten the release wording.
        """

        let summary = AppContextService.activitySummary(from: output, model: "qwen/qwen3.6-27b")

        expectEqual(
            summary,
            "The user is editing a project note in FreeFlow. They likely intend to tighten the release wording."
        )
        expect(summary?.contains("Hidden chain of thought") == false, "Qwen reasoning leaked into summary")
    }

    private static func testNonStrippingModelPreservesExistingBehavior() {
        let output = "<think>Visible for non-stripping models.</think> The user is writing a status update."

        let summary = AppContextService.activitySummary(
            from: output,
            model: "meta-llama/llama-4-scout-17b-16e-instruct"
        )

        expectEqual(summary, output)
    }

    private static func testDeprecatedGroqModelsAreNotPredefined() {
        let deprecatedModels = [
            "qwen/qwen3-32b",
            "meta-llama/llama-4-scout-17b-16e-instruct",
            "llama-3.1-8b-instant",
            "llama-3.3-70b-versatile"
        ]

        for model in deprecatedModels {
            expect(!ModelConfiguration.llmModels.contains(model), "Deprecated model remains in picker: \(model)")
        }
        expect(ModelConfiguration.llmModels.contains("qwen/qwen3.6-27b"), "New fallback is missing from picker")
    }

    private static func testQwenCleanupDisablesReasoning() {
        let config = ModelConfiguration.config(for: "qwen/qwen3.6-27b")

        expect(config.reasoningEffort == "none", "Qwen cleanup should disable reasoning")
        expect(config.includeReasoning == false, "Qwen cleanup should exclude reasoning output")
    }

    private static func testRealtimeEndpointProductionDelegation() {
        let first = RealtimeTranscriptionService.deriveWebSocketURL(
            baseURL: "https://api.example.com/proxy/v1",
            model: "model-a",
            language: "en"
        )
        let second = RealtimeTranscriptionService.deriveWebSocketURL(
            baseURL: "https://api.example.com/proxy/v1",
            model: "model-b",
            language: nil
        )

        expectEqual(first?.absoluteString, "wss://api.example.com/proxy/v1/realtime?intent=transcription")
        expectEqual(second?.absoluteString, first?.absoluteString ?? "")
    }

    private static func testRealtimeServiceRejectsSecondWaiterAndWrongItem() async {
        let socket = FakeRealtimeWebSocket()
        let scheduler = ManualRealtimeTimeoutScheduler()
        let service = makeRealtimeService(socket: socket, scheduler: scheduler)
        do {
            try service.start()
        } catch {
            fatalError("Realtime service failed to start: \(error)")
        }

        let firstWaiter = Task { try await service.commitAndAwaitFinal() }
        await waitUntil { socket.sentOperations.contains("input_audio_buffer.commit") }

        do {
            _ = try await service.commitAndAwaitFinal()
            fatalError("Second final waiter was accepted")
        } catch RealtimeTranscriptionError.finalWaiterAlreadyRegistered {
        } catch {
            fatalError("Unexpected second-waiter error: \(error)")
        }

        socket.emit(["type": "input_audio_buffer.committed", "item_id": "expected"])
        socket.emit([
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "stale",
            "transcript": "wrong",
        ])
        socket.emit([
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "expected",
            "transcript": "right",
        ])

        do {
            let result = try await firstWaiter.value
            expectEqual(result, "right")
        } catch {
            fatalError("First realtime waiter leaked or failed: \(error)")
        }
        expect(socket.cancelCount == 1, "Completed realtime socket was not closed exactly once")
    }

    private static func testRealtimeTimeoutClosesBeforeFallbackAndFencesLateEvents() async {
        let socket = FakeRealtimeWebSocket()
        socket.preserveReceiveWaitersOnCancel = true
        let scheduler = ManualRealtimeTimeoutScheduler()
        let service = makeRealtimeService(
            socket: socket,
            scheduler: scheduler,
            timeouts: RealtimeTranscriptionTimeouts(
                commitAcknowledgement: 0.25,
                idle: 0.5,
                overall: 1
            )
        )
        let partialCount = LockedTestCounter()
        service.onPartialUpdate = { _ in partialCount.increment() }
        do {
            try service.start()
        } catch {
            fatalError("Realtime service failed to start: \(error)")
        }

        let resultTask = Task {
            try await RealtimeFallbackCoordinator.resolve(
                realtime: { try await service.commitAndAwaitFinal() },
                closeRealtime: { service.cancel() },
                fileFallback: {
                    expect(socket.cancelCount == 1, "File fallback started before socket closure")
                    return "file fallback"
                }
            )
        }
        await waitUntil {
            scheduler.count >= 3
                && socket.sentOperations.contains("input_audio_buffer.commit")
                && socket.receiveWaiterCount == 1
        }
        scheduler.fire(delay: 0.25)

        do {
            expectEqual(try await resultTask.value, "file fallback")
        } catch {
            fatalError("Silent socket did not fall back: \(error)")
        }

        socket.emit([
            "type": "conversation.item.input_audio_transcription.delta",
            "item_id": "late",
            "delta": "late text",
        ])
        try? await Task.sleep(nanoseconds: 5_000_000)
        expect(partialCount.value == 0, "Late realtime event escaped after fallback")

        do {
            try service.start()
            fatalError("Terminal realtime service restarted")
        } catch RealtimeTranscriptionError.serviceAlreadyUsed {
        } catch {
            fatalError("Unexpected restart error: \(error)")
        }
    }

    private static func testRealtimeTaskCancellationNeverFallsBack() async {
        let socket = FakeRealtimeWebSocket()
        let service = makeRealtimeService(
            socket: socket,
            scheduler: ManualRealtimeTimeoutScheduler()
        )
        let fileFallbackCount = LockedTestCounter()
        try! service.start()

        let resultTask = Task {
            try await RealtimeFallbackCoordinator.resolve(
                realtime: { try await service.commitAndAwaitFinal() },
                closeRealtime: { service.cancel() },
                fileFallback: {
                    fileFallbackCount.increment()
                    return "must not run"
                }
            )
        }
        await waitUntil { socket.sentOperations.contains("input_audio_buffer.commit") }
        resultTask.cancel()

        do {
            _ = try await resultTask.value
            fatalError("Canceled realtime task returned a value")
        } catch is CancellationError {
        } catch {
            fatalError("Canceled realtime task returned the wrong error: \(error)")
        }
        expect(socket.cancelCount == 1, "Canceled realtime socket was not closed exactly once")
        expect(fileFallbackCount.value == 0, "Cancellation incorrectly started file fallback")
    }

    private static func testRealtimeInlineTimeoutsCannotBeLost() async {
        let initialSocket = FakeRealtimeWebSocket()
        let initialService = makeRealtimeService(
            socket: initialSocket,
            scheduler: InlineNthRealtimeTimeoutScheduler(firingCall: 1)
        )
        try! initialService.start()
        do {
            _ = try await initialService.commitAndAwaitFinal()
            fatalError("Inline commit timeout was lost")
        } catch RealtimeTranscriptionError.timedOut(.commitAcknowledgement) {
        } catch {
            fatalError("Unexpected inline commit-timeout error: \(error)")
        }
        expect(initialSocket.cancelCount == 1, "Inline commit timeout did not close socket")

        let resetSocket = FakeRealtimeWebSocket()
        let resetService = makeRealtimeService(
            socket: resetSocket,
            scheduler: InlineNthRealtimeTimeoutScheduler(firingCall: 4)
        )
        try! resetService.start()
        let finalWaiter = Task { try await resetService.commitAndAwaitFinal() }
        await waitUntil {
            resetSocket.sentOperations.contains("input_audio_buffer.commit")
                && resetSocket.receiveWaiterCount == 1
        }
        resetSocket.emit(["type": "input_audio_buffer.committed", "item_id": "expected"])
        do {
            _ = try await finalWaiter.value
            fatalError("Inline reset-idle timeout was lost")
        } catch RealtimeTranscriptionError.timedOut(.idle) {
        } catch {
            fatalError("Unexpected inline idle-timeout error: \(error)")
        }
        expect(resetSocket.cancelCount == 1, "Inline idle timeout did not close socket")
    }

    private static func testRealtimeSendFailuresPropagate() async {
        for operation in [
            "session.update",
            "input_audio_buffer.append",
            "input_audio_buffer.commit",
        ] {
            let socket = FakeRealtimeWebSocket()
            socket.failSend(operation: operation, message: "injected \(operation) failure")
            let service = makeRealtimeService(
                socket: socket,
                scheduler: ManualRealtimeTimeoutScheduler()
            )
            do {
                try service.start()
            } catch {
                fatalError("Realtime service failed to start: \(error)")
            }
            if operation == "input_audio_buffer.append" {
                service.appendPCM16(Data([1, 2, 3, 4]))
            }

            do {
                _ = try await service.commitAndAwaitFinal()
                fatalError("Injected \(operation) failure did not reach final waiter")
            } catch let error as RealtimeTranscriptionError {
                expect(
                    error.localizedDescription.contains(operation),
                    "Wrong send failure surfaced for \(operation): \(error.localizedDescription)"
                )
            } catch {
                fatalError("Unexpected \(operation) failure type: \(error)")
            }
            expect(socket.cancelCount == 1, "\(operation) failure did not close exactly once")
        }
    }

    private static func testRealtimeOutboundQueueIsOrderedAndBounded() async {
        let orderedSocket = FakeRealtimeWebSocket()
        orderedSocket.holdSendCompletions = true
        let orderedService = makeRealtimeService(
            socket: orderedSocket,
            scheduler: ManualRealtimeTimeoutScheduler(),
            maximumPendingSendBytes: 64 * 1_024
        )
        try! orderedService.start()
        orderedService.appendPCM16(Data([1, 2, 3, 4]))
        expectEqual(orderedSocket.sentOperations.joined(separator: ","), "session.update")
        orderedSocket.completeNextSend()
        await waitUntil { orderedSocket.sentOperations.count == 2 }
        expectEqual(
            orderedSocket.sentOperations.joined(separator: ","),
            "session.update,input_audio_buffer.append"
        )
        orderedService.cancel()

        let boundedSocket = FakeRealtimeWebSocket()
        boundedSocket.holdSendCompletions = true
        let boundedService = makeRealtimeService(
            socket: boundedSocket,
            scheduler: ManualRealtimeTimeoutScheduler(),
            maximumPendingSendBytes: 1_024
        )
        try! boundedService.start()
        boundedService.appendPCM16(Data(repeating: 1, count: 1_024))
        await waitUntil { boundedSocket.cancelCount == 1 }
        expect(
            boundedSocket.sentOperations == ["session.update"],
            "Oversized append escaped the bounded queue"
        )
    }

    private static func makeRealtimeService(
        socket: FakeRealtimeWebSocket,
        scheduler: RealtimeTimeoutScheduler,
        timeouts: RealtimeTranscriptionTimeouts = .defaults,
        maximumPendingSendBytes: Int = 2 * 1_024 * 1_024
    ) -> RealtimeTranscriptionService {
        RealtimeTranscriptionService(
            config: .init(
                baseURL: "https://api.example.com/v1",
                apiKey: "test-key",
                model: "test-model",
                language: "en"
            ),
            timeouts: timeouts,
            socketFactory: { _ in socket },
            timeoutScheduler: scheduler,
            maximumPendingSendBytes: maximumPendingSendBytes
        )
    }

    private static func waitUntil(
        _ predicate: @escaping () -> Bool,
        file: StaticString = #file,
        line: UInt = #line
    ) async {
        for _ in 0..<1_000 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        fatalError("Timed out waiting for test condition at \(file):\(line)")
    }

    private static func expectEqual(_ actual: String?, _ expected: String, file: StaticString = #file, line: UInt = #line) {
        expect(actual == expected, "Expected \(expected.debugDescription), got \((actual ?? "nil").debugDescription)", file: file, line: line)
    }

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !condition {
            fatalError("\(file):\(line): \(message)")
        }
    }
}
