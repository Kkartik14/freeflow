import XCTest
@testable import FreeFlowCharacterizationCore

final class SemanticVersionCharacterizationTests: XCTestCase {
    func testParsesPrefixWhitespacePrereleaseAndBuildMetadata() throws {
        let version = try XCTUnwrap(SemanticVersion("  v1.2.3-beta.4+build.99  "))

        XCTAssertEqual(version.major, 1)
        XCTAssertEqual(version.minor, 2)
        XCTAssertEqual(version.patch, 3)
        XCTAssertEqual(version.prerelease, ["beta", "4"])
    }

    func testRejectsMalformedVersions() {
        let malformed = [
            "",
            "1",
            "1.2",
            "1.2.3.4",
            "1.2.x",
            "1.2.3-",
            "1.2.3-alpha..1"
        ]

        for value in malformed {
            XCTAssertNil(SemanticVersion(value), "Unexpectedly parsed \(value)")
        }
    }

    func testPrereleaseOrderingMatchesSemVerPrecedence() throws {
        let values = [
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-alpha.beta",
            "1.0.0-beta",
            "1.0.0-beta.2",
            "1.0.0-beta.11",
            "1.0.0-rc.1",
            "1.0.0"
        ]
        let versions = try values.map { try XCTUnwrap(SemanticVersion($0)) }

        XCTAssertEqual(versions.sorted(), versions)
    }

    func testBuildMetadataDoesNotAffectPrecedence() throws {
        let plain = try XCTUnwrap(SemanticVersion("2.4.6"))
        let built = try XCTUnwrap(SemanticVersion("2.4.6+sha.abcdef"))

        XCTAssertEqual(plain, built)
    }
}

final class RealtimeEndpointCharacterizationTests: XCTestCase {
    func testConvertsHTTPSAndAddsVersionedRealtimePath() {
        let url = RealtimeEndpoint.deriveWebSocketURL(baseURL: "https://api.example.com")

        XCTAssertEqual(url?.absoluteString, "wss://api.example.com/v1/realtime?intent=transcription")
    }

    func testReusesExistingV1AndPreservesPathPrefix() {
        let url = RealtimeEndpoint.deriveWebSocketURL(baseURL: "https://api.example.com/proxy/v1/")

        XCTAssertEqual(url?.absoluteString, "wss://api.example.com/proxy/v1/realtime?intent=transcription")
    }

    func testConvertsHTTPAndAcceptsWebSocketSchemes() {
        XCTAssertEqual(
            RealtimeEndpoint.deriveWebSocketURL(baseURL: "http://localhost:8080")?.absoluteString,
            "ws://localhost:8080/v1/realtime?intent=transcription"
        )
        XCTAssertEqual(
            RealtimeEndpoint.deriveWebSocketURL(baseURL: "wss://api.example.com/v1")?.absoluteString,
            "wss://api.example.com/v1/realtime?intent=transcription"
        )
    }

    func testPreservesExistingQueryAndIntent() {
        XCTAssertEqual(
            RealtimeEndpoint.deriveWebSocketURL(baseURL: "https://api.example.com?region=in")?.absoluteString,
            "wss://api.example.com/v1/realtime?region=in&intent=transcription"
        )
        XCTAssertEqual(
            RealtimeEndpoint.deriveWebSocketURL(baseURL: "https://api.example.com?intent=custom")?.absoluteString,
            "wss://api.example.com/v1/realtime?intent=custom"
        )
    }

    func testRejectsUnsupportedOrMissingSchemes() {
        XCTAssertNil(RealtimeEndpoint.deriveWebSocketURL(baseURL: "ftp://api.example.com"))
        XCTAssertNil(RealtimeEndpoint.deriveWebSocketURL(baseURL: "api.example.com"))
    }
}

final class LiveAudioLevelNormalizerCharacterizationTests: XCTestCase {
    func testSilenceIsGatedToZero() {
        var normalizer = LiveAudioLevelNormalizer()

        XCTAssertEqual(normalizer.normalizedLevel(forRMS: 0), 0)
        XCTAssertEqual(normalizer.normalizedLevel(forRMS: 0.00001), 0)
    }

    func testOutputRemainsBoundedAcrossQuietAndLoudInputs() {
        var normalizer = LiveAudioLevelNormalizer()
        let samples: [Float] = [0, 0.00001, 0.0001, 0.001, 0.01, 0.1, 1, 10]

        for _ in 0..<5 {
            for sample in samples {
                let level = normalizer.normalizedLevel(forRMS: sample)
                XCTAssertGreaterThanOrEqual(level, 0)
                XCTAssertLessThanOrEqual(level, 1)
            }
        }
    }

    func testDisplayAttacksOnSpeechAndReleasesGradually() {
        var normalizer = LiveAudioLevelNormalizer()
        _ = normalizer.normalizedLevel(forRMS: 0)

        let speech = normalizer.normalizedLevel(forRMS: 0.2)
        let firstSilence = normalizer.normalizedLevel(forRMS: 0)

        XCTAssertGreaterThan(speech, 0)
        XCTAssertGreaterThan(firstSilence, 0)
        XCTAssertLessThan(firstSilence, speech)
    }

    func testResetReturnsToFreshDeterministicState() {
        let probe: [Float] = [0, 0.001, 0.1, 0.01, 0]
        var warmed = LiveAudioLevelNormalizer()
        for sample in [Float](repeating: 0.4, count: 20) {
            _ = warmed.normalizedLevel(forRMS: sample)
        }
        warmed.reset()

        var fresh = LiveAudioLevelNormalizer()
        let resetResults = probe.map { warmed.normalizedLevel(forRMS: $0) }
        let freshResults = probe.map { fresh.normalizedLevel(forRMS: $0) }

        XCTAssertEqual(resetResults, freshResults)
    }
}

final class PipelineHistoryItemCharacterizationTests: XCTestCase {
    func testCompleteItemRoundTripsThroughJSON() throws {
        let id = UUID(uuidString: "E3E4B58B-E45D-4A0F-AEAE-89CF685B249F")!
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let item = PipelineHistoryItem(
            intent: .commandManual,
            selectedText: "selected",
            capturedSelection: "captured",
            id: id,
            timestamp: timestamp,
            rawTranscript: "make this concise",
            postProcessedTranscript: "Concise text.",
            postProcessingPrompt: "post prompt",
            systemPrompt: "system prompt",
            contextSummary: "summary",
            contextSystemPrompt: "context system",
            contextPrompt: "context prompt",
            contextScreenshotDataURL: "data:image/png;base64,AAAA",
            contextScreenshotStatus: "captured",
            postProcessingStatus: "complete",
            debugStatus: "ok",
            customVocabulary: "FreeFlow",
            audioFileName: "recording.wav",
            contextAppName: "TextEdit",
            contextBundleIdentifier: "com.apple.TextEdit",
            contextWindowTitle: "Untitled"
        )

        let decoded = try JSONDecoder().decode(
            PipelineHistoryItem.self,
            from: JSONEncoder().encode(item)
        )

        XCTAssertEqual(decoded.intent, .commandManual)
        XCTAssertEqual(decoded.selectedText, item.selectedText)
        XCTAssertEqual(decoded.capturedSelection, item.capturedSelection)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.timestamp, timestamp)
        XCTAssertEqual(decoded.rawTranscript, item.rawTranscript)
        XCTAssertEqual(decoded.postProcessedTranscript, item.postProcessedTranscript)
        XCTAssertEqual(decoded.postProcessingPrompt, item.postProcessingPrompt)
        XCTAssertEqual(decoded.systemPrompt, item.systemPrompt)
        XCTAssertEqual(decoded.contextSummary, item.contextSummary)
        XCTAssertEqual(decoded.contextSystemPrompt, item.contextSystemPrompt)
        XCTAssertEqual(decoded.contextPrompt, item.contextPrompt)
        XCTAssertEqual(decoded.contextScreenshotDataURL, item.contextScreenshotDataURL)
        XCTAssertEqual(decoded.contextScreenshotStatus, item.contextScreenshotStatus)
        XCTAssertEqual(decoded.postProcessingStatus, item.postProcessingStatus)
        XCTAssertEqual(decoded.debugStatus, item.debugStatus)
        XCTAssertEqual(decoded.customVocabulary, item.customVocabulary)
        XCTAssertEqual(decoded.audioFileName, item.audioFileName)
        XCTAssertEqual(decoded.contextAppName, item.contextAppName)
        XCTAssertEqual(decoded.contextBundleIdentifier, item.contextBundleIdentifier)
        XCTAssertEqual(decoded.contextWindowTitle, item.contextWindowTitle)
    }

    func testDefaultsRepresentOrdinaryDictationWithoutOptionalCapture() {
        let item = PipelineHistoryItem(
            timestamp: Date(timeIntervalSince1970: 0),
            rawTranscript: "hello",
            postProcessedTranscript: "Hello.",
            postProcessingPrompt: nil,
            contextSummary: "",
            contextScreenshotDataURL: nil,
            contextScreenshotStatus: "not requested",
            postProcessingStatus: "skipped",
            debugStatus: "",
            customVocabulary: ""
        )

        XCTAssertEqual(item.intent, .dictation)
        XCTAssertNil(item.selectedText)
        XCTAssertNil(item.capturedSelection)
        XCTAssertNil(item.audioFileName)
    }
}

final class PipelineHistoryStoreCharacterizationTests: XCTestCase {
    func testFreshInMemoryStoreIsEmptyAndIsolatedFromAnotherStore() {
        let first = PipelineHistoryStore(storage: .inMemory)
        let second = PipelineHistoryStore(storage: .inMemory)

        XCTAssertNoThrow(try first.append(makeItem(index: 1), maxCount: 10))
        XCTAssertEqual(first.loadAllHistory().map(\.rawTranscript), ["raw-1"])
        XCTAssertTrue(second.loadAllHistory().isEmpty)
    }

    func testAppendRoundTripsEveryPersistedField() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        let original = makeItem(index: 7, audioFileName: "seven.wav")

        XCTAssertEqual(try store.append(original, maxCount: 10), [])
        let loaded = try XCTUnwrap(store.loadAllHistory().first)

        XCTAssertEqual(loaded.intent, original.intent)
        XCTAssertEqual(loaded.selectedText, original.selectedText)
        XCTAssertEqual(loaded.capturedSelection, original.capturedSelection)
        XCTAssertEqual(loaded.id, original.id)
        XCTAssertEqual(loaded.timestamp, original.timestamp)
        XCTAssertEqual(loaded.rawTranscript, original.rawTranscript)
        XCTAssertEqual(loaded.postProcessedTranscript, original.postProcessedTranscript)
        XCTAssertEqual(loaded.postProcessingPrompt, original.postProcessingPrompt)
        XCTAssertEqual(loaded.systemPrompt, original.systemPrompt)
        XCTAssertEqual(loaded.contextSummary, original.contextSummary)
        XCTAssertEqual(loaded.contextSystemPrompt, original.contextSystemPrompt)
        XCTAssertEqual(loaded.contextPrompt, original.contextPrompt)
        XCTAssertEqual(loaded.contextScreenshotDataURL, original.contextScreenshotDataURL)
        XCTAssertEqual(loaded.contextScreenshotStatus, original.contextScreenshotStatus)
        XCTAssertEqual(loaded.postProcessingStatus, original.postProcessingStatus)
        XCTAssertEqual(loaded.debugStatus, original.debugStatus)
        XCTAssertEqual(loaded.customVocabulary, original.customVocabulary)
        XCTAssertEqual(loaded.audioFileName, original.audioFileName)
        XCTAssertEqual(loaded.contextAppName, original.contextAppName)
        XCTAssertEqual(loaded.contextBundleIdentifier, original.contextBundleIdentifier)
        XCTAssertEqual(loaded.contextWindowTitle, original.contextWindowTitle)
    }

    func testHistoryLoadsNewestFirst() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        _ = try store.append(makeItem(index: 1), maxCount: 10)
        _ = try store.append(makeItem(index: 3), maxCount: 10)
        _ = try store.append(makeItem(index: 2), maxCount: 10)

        XCTAssertEqual(store.loadAllHistory().map(\.rawTranscript), ["raw-3", "raw-2", "raw-1"])
    }

    func testAppendTrimsOldestRowsAndReturnsTheirAudioNames() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        _ = try store.append(makeItem(index: 1, audioFileName: "one.wav"), maxCount: 2)
        _ = try store.append(makeItem(index: 2), maxCount: 2)

        let dropped = try store.append(makeItem(index: 3, audioFileName: "three.wav"), maxCount: 2)

        XCTAssertEqual(dropped, ["one.wav"])
        XCTAssertEqual(store.loadAllHistory().map(\.rawTranscript), ["raw-3", "raw-2"])
    }

    func testDeleteReturnsAudioNameAndMissingDeleteIsInert() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        let item = makeItem(index: 1, audioFileName: "one.wav")
        _ = try store.append(item, maxCount: 10)

        XCTAssertEqual(try store.delete(id: item.id), "one.wav")
        XCTAssertNil(try store.delete(id: UUID()))
        XCTAssertTrue(store.loadAllHistory().isEmpty)
    }

    func testClearAndNonpositiveTrimReturnOwnedAudioNames() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        _ = try store.append(makeItem(index: 1, audioFileName: "one.wav"), maxCount: 10)
        _ = try store.append(makeItem(index: 2), maxCount: 10)
        _ = try store.append(makeItem(index: 3, audioFileName: "three.wav"), maxCount: 10)

        XCTAssertEqual(try store.trim(to: 0), ["three.wav", "one.wav"])
        XCTAssertTrue(store.loadAllHistory().isEmpty)

        _ = try store.append(makeItem(index: 4, audioFileName: "four.wav"), maxCount: 10)
        XCTAssertEqual(try store.trim(to: -1), ["four.wav"])
        XCTAssertTrue(store.loadAllHistory().isEmpty)
    }

    private func makeItem(index: Int, audioFileName: String? = nil) -> PipelineHistoryItem {
        PipelineHistoryItem(
            intent: index.isMultiple(of: 2) ? .dictation : .commandAutomatic,
            selectedText: "selected-\(index)",
            capturedSelection: "captured-\(index)",
            id: UUID(),
            timestamp: Date(timeIntervalSince1970: TimeInterval(index)),
            rawTranscript: "raw-\(index)",
            postProcessedTranscript: "processed-\(index)",
            postProcessingPrompt: "post-prompt-\(index)",
            systemPrompt: "system-prompt-\(index)",
            contextSummary: "summary-\(index)",
            contextSystemPrompt: "context-system-\(index)",
            contextPrompt: "context-prompt-\(index)",
            contextScreenshotDataURL: "data:image/png;base64,\(index)",
            contextScreenshotStatus: "captured-\(index)",
            postProcessingStatus: "complete-\(index)",
            debugStatus: "debug-\(index)",
            customVocabulary: "vocabulary-\(index)",
            audioFileName: audioFileName,
            contextAppName: "App-\(index)",
            contextBundleIdentifier: "com.example.app\(index)",
            contextWindowTitle: "Window-\(index)"
        )
    }
}
