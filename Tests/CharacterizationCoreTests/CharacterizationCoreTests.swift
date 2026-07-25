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
        XCTAssertEqual(
            RealtimeEndpoint.deriveWebSocketURL(
                baseURL: "https://api.example.com/proxy/v1///"
            )?.absoluteString,
            "wss://api.example.com/proxy/v1/realtime?intent=transcription"
        )
    }

    func testLocalHTTPRequiresExplicitDevelopmentModeAndWebSocketSchemesAreRejected() {
        XCTAssertNil(RealtimeEndpoint.deriveWebSocketURL(baseURL: "http://localhost:8080"))
        XCTAssertEqual(
            RealtimeEndpoint.deriveWebSocketURL(
                baseURL: "http://localhost:8080",
                mode: .localDevelopment
            )?.absoluteString,
            "ws://localhost:8080/v1/realtime?intent=transcription"
        )
        XCTAssertNil(RealtimeEndpoint.deriveWebSocketURL(baseURL: "wss://api.example.com/v1"))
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

final class RealtimeTranscriptionFinalizationTests: XCTestCase {
    func testOnlyOneFinalWaiterCanOwnACommit() {
        var state = RealtimeTranscriptionFinalizationState()

        XCTAssertEqual(state.beginFinalWait(isConnected: true), .accepted)
        XCTAssertEqual(state.beginFinalWait(isConnected: true), .failed(.secondFinalWaiter))
    }

    func testCompletionMustMatchTheCommittedItem() {
        var state = RealtimeTranscriptionFinalizationState()
        XCTAssertEqual(state.beginFinalWait(isConnected: true), .accepted)

        XCTAssertEqual(state.receiveCommitted(itemID: "expected"), .pending)
        XCTAssertEqual(
            state.receiveCompleted(itemID: "stale", transcript: "stale transcript"),
            .pending
        )
        XCTAssertEqual(
            state.receiveCompleted(itemID: "expected", transcript: "final transcript"),
            .completed("final transcript")
        )
    }

    func testSendFailureTerminatesOnceAndLateCompletionIsIgnored() {
        var state = RealtimeTranscriptionFinalizationState()
        XCTAssertEqual(state.beginFinalWait(isConnected: true), .accepted)

        XCTAssertEqual(
            state.failSend(operation: "input_audio_buffer.commit", message: "offline"),
            .failed(.sendFailed(operation: "input_audio_buffer.commit", message: "offline"))
        )
        XCTAssertEqual(state.receiveCommitted(itemID: "item"), .pending)
        XCTAssertEqual(
            state.receiveCompleted(itemID: "item", transcript: "late"),
            .pending
        )
    }

    func testTimeoutAndCancellationAreDistinctTerminalOutcomes() {
        var timedOut = RealtimeTranscriptionFinalizationState()
        XCTAssertEqual(timedOut.beginFinalWait(isConnected: true), .accepted)
        XCTAssertEqual(
            timedOut.timeout(.overall),
            .failed(.timedOut(.overall))
        )

        var cancelled = RealtimeTranscriptionFinalizationState()
        XCTAssertEqual(cancelled.beginFinalWait(isConnected: true), .accepted)
        XCTAssertEqual(cancelled.cancel(), .failed(.cancelled))
    }

    func testPreWaitFailureAndCloseAreReturnedToTheOnlyWaiter() {
        var sendFailed = RealtimeTranscriptionFinalizationState()
        XCTAssertEqual(
            sendFailed.failSend(operation: "session.update", message: "denied"),
            .failed(.sendFailed(operation: "session.update", message: "denied"))
        )
        XCTAssertEqual(
            sendFailed.beginFinalWait(isConnected: false),
            .failed(.sendFailed(operation: "session.update", message: "denied"))
        )

        var closed = RealtimeTranscriptionFinalizationState()
        XCTAssertEqual(closed.closeBeforeFinal(), .failed(.closedBeforeFinal))
        XCTAssertEqual(
            closed.beginFinalWait(isConnected: false),
            .failed(.closedBeforeFinal)
        )
    }

    func testServerErrorIsTerminalAndCannotBeOverwritten() {
        var state = RealtimeTranscriptionFinalizationState()
        XCTAssertEqual(state.beginFinalWait(isConnected: true), .accepted)
        XCTAssertEqual(
            state.failServer(code: "bad_request", message: "invalid audio"),
            .failed(.serverError(code: "bad_request", message: "invalid audio"))
        )
        XCTAssertEqual(state.cancel(), .pending)
    }

    func testTimeoutPreferencesMustBeFiniteAndBounded() {
        let defaults = RealtimeTranscriptionTimeouts.defaults
        XCTAssertEqual(
            RealtimeTranscriptionTimeouts.validated(
                commitAcknowledgement: .nan,
                idle: .infinity,
                overall: -1
            ),
            defaults
        )
        XCTAssertEqual(
            RealtimeTranscriptionTimeouts.validated(
                commitAcknowledgement: 0.01,
                idle: 500,
                overall: 0
            ),
            defaults
        )

        let custom = RealtimeTranscriptionTimeouts.validated(
            commitAcknowledgement: 4,
            idle: 6,
            overall: 30
        )
        XCTAssertEqual(custom.commitAcknowledgement, 4)
        XCTAssertEqual(custom.idle, 6)
        XCTAssertEqual(custom.overall, 30)

        XCTAssertEqual(
            BoundedTimeoutPreference.resolve(
                .infinity,
                defaultValue: 20,
                allowedRange: 1...120
            ),
            20
        )
    }
}

private actor RealtimeFallbackEffectRecorder {
    private var effects: [String] = []

    func append(_ effect: String) {
        effects.append(effect)
    }

    func snapshot() -> [String] {
        effects
    }
}

final class RealtimeFallbackCoordinatorTests: XCTestCase {
    func testFailureClosesRealtimeBeforeStartingFileFallbackExactlyOnce() async throws {
        let effects = RealtimeFallbackEffectRecorder()

        let result = try await RealtimeFallbackCoordinator.resolve(
            realtime: {
                await effects.append("realtime")
                throw URLError(.timedOut)
            },
            closeRealtime: {
                await effects.append("close")
            },
            fileFallback: {
                await effects.append("file")
                return "fallback"
            }
        )

        XCTAssertEqual(result, "fallback")
        let snapshot = await effects.snapshot()
        XCTAssertEqual(snapshot, ["realtime", "close", "file"])
    }

    func testCancellationClosesRealtimeAndNeverStartsFileFallback() async {
        let effects = RealtimeFallbackEffectRecorder()

        do {
            _ = try await RealtimeFallbackCoordinator.resolve(
                realtime: {
                    await effects.append("realtime")
                    throw CancellationError()
                },
                closeRealtime: {
                    await effects.append("close")
                },
                fileFallback: {
                    await effects.append("file")
                    return "must not run"
                }
            )
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let snapshot = await effects.snapshot()
        XCTAssertEqual(snapshot, ["realtime", "close"])
    }
}

final class TranscriptionResponseEnvelopeTests: XCTestCase {
    func testAcceptsAJSONTextEnvelope() throws {
        let data = Data(#"{"text":"hello"}"#.utf8)
        XCTAssertEqual(try TranscriptionResponseEnvelope.text(from: data), "hello")
        XCTAssertEqual(
            try TranscriptionResponseEnvelope.text(from: Data(#"{"text":""}"#.utf8)),
            ""
        )
    }

    func testRejectsMalformedSuccessfulBodies() {
        for data in [
            Data("plain response body".utf8),
            Data(#"{"message":"ok"}"#.utf8),
            Data(#"{"text":42}"#.utf8),
            Data(#"["unexpected"]"#.utf8),
            Data()
        ] {
            XCTAssertThrowsError(try TranscriptionResponseEnvelope.text(from: data))
        }
    }
}

final class ContextCaptureGenerationTests: XCTestCase {
    func testOnlyTheCurrentCaptureCanPublish() {
        var gate = ContextCaptureGenerationGate()
        let first = gate.begin()
        let second = gate.begin()

        XCTAssertFalse(gate.accepts(first))
        XCTAssertTrue(gate.accepts(second))
        gate.invalidate(second)
        XCTAssertFalse(gate.accepts(second))
    }
}

final class ContextTextPolicyTests: XCTestCase {
    func testUTF8CapPreservesWholeExtendedGraphemes() {
        let result = ContextTextPolicy.cap("ab👨🏽‍💻cd", maximumUTF8Bytes: 8)

        XCTAssertEqual(result.text, "ab")
        XCTAssertTrue(result.wasTruncated)
        XCTAssertLessThanOrEqual(result.text.utf8.count, 8)
    }

    func testContextAndEditBudgetsArePurposeSpecific() {
        let oversizedContext = String(repeating: "x", count: ContextTextPolicy.contextSelectionMaximumUTF8Bytes + 1)
        XCTAssertTrue(ContextTextPolicy.contextSelection(oversizedContext).wasTruncated)

        let oversizedEdit = String(repeating: "x", count: ContextTextPolicy.editSelectionMaximumUTF8Bytes + 1)
        XCTAssertFalse(ContextTextPolicy.isValidEditSelection(oversizedEdit))
        XCTAssertTrue(ContextTextPolicy.isValidEditSelection("small selection"))
    }
}

final class ProviderEndpointTests: XCTestCase {
    func testProductionRequiresHTTPSAndRejectsAuthorityConfusion() throws {
        XCTAssertNoThrow(try ProviderEndpoint.parse("https://api.example.com/v1", mode: .production))
        for raw in [
            "http://api.example.com/v1",
            "ws://api.example.com/v1",
            "https://user:pass@api.example.com/v1",
            "https://api.example.com/v1#fragment",
            "https://api.example.com:99999/v1",
            "https://api.example.com:999999999999999999999/v1",
            "https://api.example.com:/v1",
            "https://api.example.com:abc/v1",
            "https://api.example.com/%zz",
            "https://api.example.com/%",
            "https://api.example.com/%ＦＦ",
            "file:///tmp/provider",
            "/relative/path",
        ] {
            XCTAssertThrowsError(try ProviderEndpoint.parse(raw, mode: .production), raw)
        }
    }

    func testLocalDevelopmentAllowsOnlyExplicitLoopbackHTTP() throws {
        XCTAssertThrowsError(try ProviderEndpoint.parse("http://localhost:8080/v1", mode: .production))
        XCTAssertNoThrow(try ProviderEndpoint.parse("http://localhost:8080/v1", mode: .localDevelopment))
        XCTAssertNoThrow(try ProviderEndpoint.parse("http://127.0.0.1:8080/v1", mode: .localDevelopment))
        XCTAssertNoThrow(try ProviderEndpoint.parse("http://[::1]:8080/v1", mode: .localDevelopment))
        XCTAssertThrowsError(try ProviderEndpoint.parse("http://192.168.1.2:8080/v1", mode: .localDevelopment))
        XCTAssertThrowsError(try ProviderEndpoint.parse("http://127.evil.com:8080/v1", mode: .localDevelopment))
        XCTAssertThrowsError(try ProviderEndpoint.parse("http://127.0.0.1.evil:8080/v1", mode: .localDevelopment))
    }

    func testRESTAndRealtimeDerivationSharePrefixAndQuery() throws {
        let endpoint = try ProviderEndpoint.parse(
            "https://api.example.com/proxy/v1?region=in",
            mode: .production
        )
        XCTAssertEqual(
            endpoint.restURL(appending: ["audio", "transcriptions"]).absoluteString,
            "https://api.example.com/proxy/v1/audio/transcriptions?region=in"
        )
        XCTAssertEqual(
            endpoint.realtimeURL().absoluteString,
            "wss://api.example.com/proxy/v1/realtime?region=in&intent=transcription"
        )
    }

    func testEncodedPathsRemainEncodedWithoutCrashingOrChangingMeaning() throws {
        let cases = [
            ("a%20b", "a%20b"),
            ("%2Fsecret", "%2Fsecret"),
            ("a%252Fb", "a%252Fb"),
        ]

        for (input, expected) in cases {
            let endpoint = try ProviderEndpoint.parse(
                "https://api.example.com/\(input)",
                mode: .production
            )
            XCTAssertEqual(
                endpoint.restURL(appending: ["models"]).absoluteString,
                "https://api.example.com/\(expected)/models"
            )
            XCTAssertEqual(
                endpoint.realtimeURL().absoluteString,
                "wss://api.example.com/\(expected)/v1/realtime?intent=transcription"
            )
        }
    }

    func testAllTrailingSlashesAreNormalized() throws {
        for raw in [
            "https://api.example.com/v1/",
            "https://api.example.com/v1///",
        ] {
            let endpoint = try ProviderEndpoint.parse(raw, mode: .production)
            XCTAssertEqual(
                endpoint.restURL(appending: ["models"]).absoluteString,
                "https://api.example.com/v1/models"
            )
            XCTAssertEqual(
                endpoint.realtimeURL().absoluteString,
                "wss://api.example.com/v1/realtime?intent=transcription"
            )
        }
    }
}

final class ProviderRedirectPolicyTests: XCTestCase {
    func testAllowsOnlySameOriginSecureRedirects() {
        XCTAssertTrue(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "https://api.example.com/v1/request"),
            to: URL(string: "https://api.example.com/v1/redirected")
        ))
        XCTAssertFalse(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "https://api.example.com/v1/request"),
            to: URL(string: "http://api.example.com/v1/redirected")
        ))
        XCTAssertFalse(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "https://api.example.com/v1/request"),
            to: URL(string: "https://attacker.example/v1/redirected")
        ))
        XCTAssertFalse(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "https://api.example.com/v1/request"),
            to: URL(string: "https://user:pass@api.example.com/v1/redirected")
        ))
        XCTAssertFalse(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "https://api.example.com/v1/request"),
            to: URL(string: "https://api.example.com/v1/redirected#fragment")
        ))
    }

    func testWebSocketRedirectsUseTheSameOriginPolicy() {
        XCTAssertTrue(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "wss://api.example.com/v1/realtime"),
            to: URL(string: "wss://api.example.com/v1/realtime-next")
        ))
        XCTAssertFalse(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "wss://api.example.com/v1/realtime"),
            to: URL(string: "wss://attacker.example/v1/realtime")
        ))
        XCTAssertFalse(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "wss://api.example.com/v1/realtime"),
            to: URL(string: "ws://api.example.com/v1/realtime")
        ))
    }

    func testAllowsSameOriginLoopbackDevelopmentRedirectOnly() {
        XCTAssertTrue(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "http://127.0.0.1:8080/v1/request"),
            to: URL(string: "http://127.0.0.1:8080/v1/redirected")
        ))
        XCTAssertFalse(ProviderRedirectPolicy.allowsRedirect(
            from: URL(string: "http://127.0.0.1:8080/v1/request"),
            to: URL(string: "http://127.0.0.1:8081/v1/redirected")
        ))
    }
}

final class ProviderValidationCommitPolicyTests: XCTestCase {
    func testValidationResultMustStillMatchTheCurrentModeAtCommitTime() {
        let localURL = "http://localhost:8080/v1"
        XCTAssertTrue(ProviderValidationCommitPolicy.canCommit(
            localURL,
            currentMode: .localDevelopment
        ))
        XCTAssertFalse(ProviderValidationCommitPolicy.canCommit(
            localURL,
            currentMode: .production
        ))
    }
}

final class TargetedTextMutationTests: XCTestCase {
    func testReplacesUTF16SelectionAndPlacesCursorAfterReplacement() {
        let source = "Hello 👩🏽‍💻 world"
        let selectedRange = (source as NSString).range(of: "👩🏽‍💻")
        let mutation = TargetedTextMutation.replacingSelection(
            in: source,
            selectedRange: selectedRange,
            with: "there"
        )

        XCTAssertEqual(mutation?.value, "Hello there world")
        XCTAssertEqual(mutation?.cursorLocation, ("Hello there" as NSString).length)
    }

    func testRejectsInvalidOrOutOfBoundsSelections() {
        XCTAssertNil(TargetedTextMutation.replacingSelection(
            in: "hello",
            selectedRange: NSRange(location: 6, length: 0),
            with: "x"
        ))
        XCTAssertNil(TargetedTextMutation.replacingSelection(
            in: "hello",
            selectedRange: NSRange(location: NSNotFound, length: 0),
            with: "x"
        ))
        XCTAssertNil(TargetedTextMutation.replacingSelection(
            in: "hello",
            selectedRange: NSRange(location: Int.max, length: 1),
            with: "x"
        ))
        XCTAssertNil(TargetedTextMutation.replacingSelection(
            in: "hello",
            selectedRange: NSRange(location: 1, length: Int.max),
            with: "x"
        ))
    }
}

final class ClipboardRetentionActionTests: XCTestCase {
    func testAllSettingCombinationsHaveExplicitBehavior() {
        XCTAssertEqual(
            ClipboardRetentionAction.resolve(
                preserveClipboard: true,
                keepDictationInHistory: false
            ),
            .leaveUnchanged
        )
        XCTAssertEqual(
            ClipboardRetentionAction.resolve(
                preserveClipboard: true,
                keepDictationInHistory: true
            ),
            .publishToHistoryAndRestore
        )
        XCTAssertEqual(
            ClipboardRetentionAction.resolve(
                preserveClipboard: false,
                keepDictationInHistory: false
            ),
            .leaveTranscript(recordInHistory: false)
        )
        XCTAssertEqual(
            ClipboardRetentionAction.resolve(
                preserveClipboard: false,
                keepDictationInHistory: true
            ),
            .leaveTranscript(recordInHistory: true)
        )
    }

    func testRestoreNeverOverwritesANewerClipboardValue() {
        XCTAssertTrue(ClipboardRestorePolicy.shouldRestore(
            expectedChangeCount: 10,
            currentChangeCount: 10,
            expectedOwnershipToken: "owned",
            currentOwnershipToken: "owned"
        ))
        XCTAssertFalse(ClipboardRestorePolicy.shouldRestore(
            expectedChangeCount: 10,
            currentChangeCount: 11,
            expectedOwnershipToken: "owned",
            currentOwnershipToken: "owned"
        ))
        XCTAssertFalse(ClipboardRestorePolicy.shouldRestore(
            expectedChangeCount: 10,
            currentChangeCount: 10,
            expectedOwnershipToken: "owned",
            currentOwnershipToken: nil
        ))
        XCTAssertFalse(ClipboardRestorePolicy.shouldRestore(
            expectedChangeCount: 10,
            currentChangeCount: 10,
            expectedOwnershipToken: "owned",
            currentOwnershipToken: "new owner"
        ))
    }
}

final class DeliveryPolicyTests: XCTestCase {
    private let target = DeliveryTarget(
        focusIdentity: UUID(uuidString: "E9A562ED-179D-49D0-A6D9-B3A74D8810B7")!,
        processIdentifier: 42,
        bundleIdentifier: "com.example.editor",
        windowTitle: "Document",
        focusedElement: .init(
            role: "AXTextArea",
            subrole: nil,
            identifier: "editor",
            frame: .init(x: 10, y: 20, width: 300, height: 200),
            selectionState: .init(location: 5, length: 0, valueDigest: "digest")
        )
    )

    func testExactTargetAllowsDelivery() {
        XCTAssertEqual(DeliveryPolicy.decision(expected: target, current: target), .deliver)
    }

    func testAnyFocusIdentityChangeBlocksSyntheticInput() {
        XCTAssertEqual(DeliveryPolicy.decision(expected: target, current: nil), .copyOnly)
        XCTAssertEqual(
            DeliveryPolicy.decision(
                expected: target,
                current: DeliveryTarget(
                    focusIdentity: target.focusIdentity,
                    processIdentifier: 99,
                    bundleIdentifier: target.bundleIdentifier,
                    windowTitle: target.windowTitle,
                    focusedElement: target.focusedElement
                )
            ),
            .copyOnly
        )
        XCTAssertEqual(
            DeliveryPolicy.decision(
                expected: target,
                current: DeliveryTarget(
                    focusIdentity: target.focusIdentity,
                    processIdentifier: target.processIdentifier,
                    bundleIdentifier: target.bundleIdentifier,
                    windowTitle: "Other Document",
                    focusedElement: target.focusedElement
                )
            ),
            .copyOnly
        )
    }

    func testDistinctFocusedElementsWithIdenticalMetadataAreRejected() {
        let replacement = DeliveryTarget(
            focusIdentity: UUID(uuidString: "5975894D-3C17-48F9-B7E2-F2AE8F836EF4")!,
            processIdentifier: target.processIdentifier,
            bundleIdentifier: target.bundleIdentifier,
            windowTitle: target.windowTitle,
            focusedElement: target.focusedElement
        )

        XCTAssertEqual(
            DeliveryPolicy.decision(expected: target, current: replacement),
            .copyOnly
        )
    }

    func testSelectionOrEditorContentChangeBlocksDelivery() {
        let changedElement = DeliveryFocusedElement(
            role: target.focusedElement.role,
            subrole: target.focusedElement.subrole,
            identifier: target.focusedElement.identifier,
            frame: target.focusedElement.frame,
            selectionState: .init(location: 8, length: 3, valueDigest: "changed")
        )
        let changedTarget = DeliveryTarget(
            focusIdentity: target.focusIdentity,
            processIdentifier: target.processIdentifier,
            bundleIdentifier: target.bundleIdentifier,
            windowTitle: target.windowTitle,
            focusedElement: changedElement
        )

        XCTAssertEqual(
            DeliveryPolicy.decision(expected: target, current: changedTarget),
            .copyOnly
        )
        XCTAssertEqual(
            DeliveryPolicy.decision(expected: changedTarget, current: changedTarget),
            .deliver,
            "Post-insertion confirm must validate against the post-insertion target"
        )
    }

    func testOnlyTheLatestDeliveryGenerationCanRunDelayedEffects() {
        var gate = DeliveryGenerationGate()
        let stale = gate.begin()
        let current = gate.begin()

        XCTAssertFalse(gate.accepts(stale))
        XCTAssertTrue(gate.accepts(current))
        gate.invalidate(current)
        XCTAssertFalse(gate.accepts(current))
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

final class TemporaryAudioFileLeaseTests: XCTestCase {
    private let fileURL = URL(fileURLWithPath: "/tmp/freeflow-recording.wav")

    func testSuccessfulRecordingRetainsTheFileWithoutDeletingIt() {
        var removedURLs: [URL] = []
        var lease = TemporaryAudioFileLease(fileURL: fileURL)

        let result = lease.finalize(
            discardRequested: false,
            recordedFrameCount: 1,
            hasWriteError: false,
            removeItem: { removedURLs.append($0) }
        )

        XCTAssertEqual(result.retainedURL, fileURL)
        XCTAssertNil(result.cleanupError)
        XCTAssertEqual(lease.fileURL, fileURL)
        XCTAssertEqual(removedURLs, [])
    }

    func testCancellationDeletesTheOriginalURLExactlyOnce() {
        var removedURLs: [URL] = []
        var lease = TemporaryAudioFileLease(fileURL: fileURL)

        let first = lease.finalize(
            discardRequested: true,
            recordedFrameCount: 100,
            hasWriteError: false,
            removeItem: { removedURLs.append($0) }
        )
        let second = lease.finalize(
            discardRequested: true,
            recordedFrameCount: 100,
            hasWriteError: false,
            removeItem: { removedURLs.append($0) }
        )

        XCTAssertNil(first.retainedURL)
        XCTAssertNil(first.cleanupError)
        XCTAssertNil(second.retainedURL)
        XCTAssertNil(lease.fileURL)
        XCTAssertEqual(removedURLs, [fileURL])
    }

    func testZeroFramesAndWriteFailureDiscardTheOriginalURL() {
        var zeroFrameRemovals: [URL] = []
        var zeroFrameLease = TemporaryAudioFileLease(fileURL: fileURL)
        let zeroFrames = zeroFrameLease.finalize(
            discardRequested: false,
            recordedFrameCount: 0,
            hasWriteError: false,
            removeItem: { zeroFrameRemovals.append($0) }
        )

        var writeFailureRemovals: [URL] = []
        var writeFailureLease = TemporaryAudioFileLease(fileURL: fileURL)
        let writeFailure = writeFailureLease.finalize(
            discardRequested: false,
            recordedFrameCount: 100,
            hasWriteError: true,
            removeItem: { writeFailureRemovals.append($0) }
        )

        XCTAssertNil(zeroFrames.retainedURL)
        XCTAssertNil(writeFailure.retainedURL)
        XCTAssertEqual(zeroFrameRemovals, [fileURL])
        XCTAssertEqual(writeFailureRemovals, [fileURL])
    }

    func testMissingFileProducesNoRetainedOrDiscardedURL() {
        var removedURLs: [URL] = []
        var lease = TemporaryAudioFileLease()
        let result = lease.finalize(
            discardRequested: true,
            recordedFrameCount: 0,
            hasWriteError: false,
            removeItem: { removedURLs.append($0) }
        )

        XCTAssertNil(result.retainedURL)
        XCTAssertNil(result.cleanupError)
        XCTAssertEqual(removedURLs, [])
    }

    func testDeletionFailureRemainsOwnedAndCleanupCanRetry() {
        enum TestError: Error { case deletionFailed }
        var lease = TemporaryAudioFileLease(fileURL: fileURL)

        let failed = lease.finalize(
            discardRequested: true,
            recordedFrameCount: 0,
            hasWriteError: false,
            removeItem: { _ in throw TestError.deletionFailed }
        )

        XCTAssertNotNil(failed.cleanupError)
        XCTAssertEqual(lease.fileURL, fileURL)

        var removedURLs: [URL] = []
        XCTAssertNoThrow(try lease.cleanup { removedURLs.append($0) })
        XCTAssertNil(lease.fileURL)
        XCTAssertEqual(removedURLs, [fileURL])
    }

    func testCleanupRemovesASuccessfullyRetainedFileOnce() throws {
        var removedURLs: [URL] = []
        var lease = TemporaryAudioFileLease(fileURL: fileURL)
        _ = lease.finalize(
            discardRequested: false,
            recordedFrameCount: 1,
            hasWriteError: false,
            removeItem: { removedURLs.append($0) }
        )

        try lease.cleanup { removedURLs.append($0) }
        try lease.cleanup { removedURLs.append($0) }

        XCTAssertEqual(removedURLs, [fileURL])
        XCTAssertNil(lease.fileURL)
    }

    func testVerifiedRemovalTreatsAnAlreadyAbsentFileAsSuccess() {
        var removeCallCount = 0

        XCTAssertNoThrow(try TemporaryAudioFileRemoval.removeAndVerify(
            fileURL,
            fileExists: { _ in false },
            removeItem: { _ in removeCallCount += 1 }
        ))
        XCTAssertEqual(removeCallCount, 0)
    }

    func testVerifiedRemovalRejectsAFileThatStillExistsAfterRemoval() {
        XCTAssertThrowsError(try TemporaryAudioFileRemoval.removeAndVerify(
            fileURL,
            fileExists: { _ in true },
            removeItem: { _ in }
        )) { error in
            XCTAssertEqual(error as? TemporaryAudioFileRemoval.Error, .fileStillExists(fileURL))
        }
    }

    func testReconciliationSelectsOnlyOwnedRecordingFiles() {
        let directory = URL(fileURLWithPath: "/tmp/freeflow", isDirectory: true)
        let urls = [
            directory.appendingPathComponent("recording-old.wav"),
            directory.appendingPathComponent("recording-old.txt"),
            directory.appendingPathComponent("foreign.wav"),
            URL(fileURLWithPath: "/tmp/recording-outside.wav"),
        ]

        XCTAssertEqual(
            TemporaryAudioFileRemoval.ownedRecordingURLs(in: directory, candidates: urls),
            [directory.appendingPathComponent("recording-old.wav")]
        )
    }

    func testReconciliationSelectsOnlyExclusivelyLockableOwnedProcessDirectories() {
        let root = URL(fileURLWithPath: "/tmp/freeflow", isDirectory: true)
        let live = root.appendingPathComponent("process-42-live", isDirectory: true)
        let dead = root.appendingPathComponent("process-77-dead", isDirectory: true)
        let reusedCurrentPID = root.appendingPathComponent("process-99-old", isDirectory: true)
        let malformed = root.appendingPathComponent("recordings", isDirectory: true)

        XCTAssertEqual(
            TemporaryAudioFileRemoval.staleProcessDirectories(
                in: root,
                candidates: [live, dead, reusedCurrentPID, malformed],
                canAcquireExclusiveOwnership: { $0 != live }
            ),
            [dead, reusedCurrentPID]
        )
    }

    func testReconciliationActuallyDeletesOwnedWAVAndPreservesForeignFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("freeflow-reconcile-\(UUID().uuidString)", isDirectory: true)
        let processDirectory = root.appendingPathComponent("process-77-dead", isDirectory: true)
        try FileManager.default.createDirectory(at: processDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let ownedWAV = processDirectory.appendingPathComponent("recording-old.wav")
        let foreignFile = processDirectory.appendingPathComponent("keep.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: ownedWAV.path, contents: Data("wav".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: foreignFile.path, contents: Data("keep".utf8)))

        let candidates = try FileManager.default.contentsOfDirectory(
            at: processDirectory,
            includingPropertiesForKeys: nil
        )
        for url in TemporaryAudioFileRemoval.ownedRecordingURLs(
            in: processDirectory,
            candidates: candidates
        ) {
            try TemporaryAudioFileRemoval.removeAndVerify(
                url,
                fileExists: { FileManager.default.fileExists(atPath: $0.path) },
                removeItem: { try FileManager.default.removeItem(at: $0) }
            )
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: ownedWAV.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreignFile.path))
    }
}

final class RecordingLifecycleTests: XCTestCase {
    func testCancelReservedStartInvalidatesDelayedBegin() throws {
        var lifecycle = RecordingLifecycle()
        let session = try XCTUnwrap(lifecycle.reserveStart())

        XCTAssertEqual(lifecycle.requestCancel(session), .cancelReserved)
        XCTAssertEqual(lifecycle.beginStart(session), .ignore)
        XCTAssertEqual(lifecycle.phase, .idle)
    }

    func testRepeatedStartIsRejectedWithoutDisturbingActiveSession() throws {
        var lifecycle = RecordingLifecycle()
        let first = try XCTUnwrap(lifecycle.reserveStart())

        XCTAssertNil(lifecycle.reserveStart())
        XCTAssertEqual(lifecycle.beginStart(first), .begin)
        XCTAssertEqual(lifecycle.didStart(first), .accept)
        XCTAssertNil(lifecycle.reserveStart())
        XCTAssertTrue(lifecycle.acceptsEvents(for: first))
    }

    func testCancelDuringStartupMakesLateDidStartStopAndDiscard() throws {
        var lifecycle = RecordingLifecycle()
        let session = try XCTUnwrap(lifecycle.reserveStart())
        XCTAssertEqual(lifecycle.beginStart(session), .begin)

        XCTAssertEqual(lifecycle.requestCancel(session), .finish(.discard))
        XCTAssertEqual(lifecycle.didStart(session), .stopAndDiscard)
        XCTAssertEqual(lifecycle.dispositionForFinalization(session), .discard)
    }

    func testStopBeforeDelayedStartInvalidatesReservation() throws {
        var lifecycle = RecordingLifecycle()
        let session = try XCTUnwrap(lifecycle.reserveStart())

        XCTAssertEqual(lifecycle.requestStop(session), .cancelReserved)
        XCTAssertEqual(lifecycle.beginStart(session), .ignore)
        XCTAssertEqual(lifecycle.phase, .idle)
    }

    func testStopDuringDriverStartupMakesLateStartDiscard() throws {
        var lifecycle = RecordingLifecycle()
        let session = try XCTUnwrap(lifecycle.reserveStart())
        XCTAssertEqual(lifecycle.beginStart(session), .begin)

        XCTAssertEqual(lifecycle.requestStop(session), .finish(.discard))
        XCTAssertEqual(lifecycle.didStart(session), .stopAndDiscard)
        XCTAssertEqual(lifecycle.didFinalize(session), .discard)
        XCTAssertNil(lifecycle.didFinalize(session))
    }

    func testStopIsAcceptedExactlyOnce() throws {
        var lifecycle = RecordingLifecycle()
        let session = try XCTUnwrap(lifecycle.reserveStart())
        XCTAssertEqual(lifecycle.beginStart(session), .begin)
        XCTAssertEqual(lifecycle.didStart(session), .accept)

        XCTAssertEqual(lifecycle.requestStop(session), .finish(.retain))
        XCTAssertEqual(lifecycle.requestStop(session), .none)
        XCTAssertEqual(lifecycle.didFinalize(session), .retain)
        XCTAssertNil(lifecycle.didFinalize(session))
        XCTAssertEqual(lifecycle.phase, .idle)
    }

    func testCancelCanUpgradePendingStopToDiscard() throws {
        var lifecycle = RecordingLifecycle()
        let session = try XCTUnwrap(lifecycle.reserveStart())
        XCTAssertEqual(lifecycle.beginStart(session), .begin)
        XCTAssertEqual(lifecycle.didStart(session), .accept)

        XCTAssertEqual(lifecycle.requestStop(session), .finish(.retain))
        XCTAssertEqual(lifecycle.requestCancel(session), .upgradeToDiscard)
        XCTAssertEqual(lifecycle.dispositionForFinalization(session), .discard)
        XCTAssertEqual(lifecycle.didFinalize(session), .discard)
    }

    func testStaleEventsCannotAffectReplacementSession() throws {
        var lifecycle = RecordingLifecycle()
        let first = try XCTUnwrap(lifecycle.reserveStart())
        XCTAssertEqual(lifecycle.requestCancel(first), .cancelReserved)

        let second = try XCTUnwrap(lifecycle.reserveStart())
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(lifecycle.beginStart(second), .begin)
        XCTAssertEqual(lifecycle.didStart(second), .accept)

        XCTAssertEqual(lifecycle.didStart(first), .ignore)
        XCTAssertEqual(lifecycle.requestStop(first), .none)
        XCTAssertEqual(lifecycle.requestCancel(first), .none)
        XCTAssertFalse(lifecycle.acceptsEvents(for: first))
        XCTAssertTrue(lifecycle.acceptsEvents(for: second))
    }

    func testStartupFailureFinalizesOnlyMatchingSession() throws {
        var lifecycle = RecordingLifecycle()
        let session = try XCTUnwrap(lifecycle.reserveStart())
        XCTAssertEqual(lifecycle.beginStart(session), .begin)

        XCTAssertEqual(lifecycle.failStart(session), .discard)
        XCTAssertEqual(lifecycle.phase, .idle)
        XCTAssertNil(lifecycle.failStart(session))
    }

    func testActiveSessionIDTracksEveryNonIdlePhase() throws {
        var lifecycle = RecordingLifecycle()
        let session = try XCTUnwrap(lifecycle.reserveStart())
        XCTAssertEqual(lifecycle.activeSessionID, session)
        _ = lifecycle.beginStart(session)
        XCTAssertEqual(lifecycle.activeSessionID, session)
        _ = lifecycle.didStart(session)
        XCTAssertEqual(lifecycle.activeSessionID, session)
        _ = lifecycle.requestStop(session)
        XCTAssertEqual(lifecycle.activeSessionID, session)
        _ = lifecycle.didFinalize(session)
        XCTAssertNil(lifecycle.activeSessionID)
    }
}

final class ShortcutMonitoringShutdownPolicyTests: XCTestCase {
    func testPendingStartIsCancelledBeforeBackendAndCallbacks() {
        let plan = ShortcutMonitoringShutdownPolicy.plan(
            pendingStart: true,
            isRecording: false,
            isTranscribing: false
        )

        XCTAssertEqual(plan, [
            .cancelPendingStart,
            .resetShortcutSession,
            .stopBackend,
            .clearCallbacks,
        ])
    }

    func testRecordingIsCancelledBeforeBackendAndCallbacks() {
        let plan = ShortcutMonitoringShutdownPolicy.plan(
            pendingStart: false,
            isRecording: true,
            isTranscribing: false
        )

        XCTAssertEqual(plan, [
            .cancelRecording,
            .stopBackend,
            .clearCallbacks,
        ])
    }

    func testTranscriptionCancellationWinsOverRecordingState() {
        let plan = ShortcutMonitoringShutdownPolicy.plan(
            pendingStart: true,
            isRecording: true,
            isTranscribing: true
        )

        XCTAssertEqual(plan, [
            .cancelPendingStart,
            .cancelTranscription,
            .stopBackend,
            .clearCallbacks,
        ])
    }
}

final class OutputMuteInterruptionPolicyTests: XCTestCase {
    func testPreviouslyMutedDeviceIsRememberedButNeverUnmuted() {
        let snapshot = OutputMuteSnapshot(deviceID: 41, wasMuted: true)

        XCTAssertEqual(OutputMuteInterruptionPolicy.beginAction(for: snapshot), .none)
        XCTAssertEqual(
            OutputMuteInterruptionPolicy.activeSnapshot(after: .none, snapshot: snapshot, succeeded: true),
            snapshot
        )
        XCTAssertEqual(OutputMuteInterruptionPolicy.restoreAction(for: snapshot), .none)
    }

    func testKnownUnmutedDeviceIsMutedAndRestoredByOriginalID() {
        let snapshot = OutputMuteSnapshot(deviceID: 41, wasMuted: false)
        let begin = OutputMuteInterruptionPolicy.beginAction(for: snapshot)

        XCTAssertEqual(begin, .setMuted(deviceID: 41, muted: true))
        XCTAssertEqual(
            OutputMuteInterruptionPolicy.activeSnapshot(after: begin, snapshot: snapshot, succeeded: true),
            snapshot
        )
        XCTAssertEqual(
            OutputMuteInterruptionPolicy.restoreAction(for: snapshot),
            .setMuted(deviceID: 41, muted: false)
        )
    }

    func testUnknownMuteReadAndFailedMuteCreateNoRestoration() {
        XCTAssertEqual(OutputMuteInterruptionPolicy.beginAction(for: nil), .none)
        XCTAssertNil(
            OutputMuteInterruptionPolicy.activeSnapshot(
                after: .setMuted(deviceID: 41, muted: true),
                snapshot: OutputMuteSnapshot(deviceID: 41, wasMuted: false),
                succeeded: false
            )
        )
    }
}

final class AudioBufferWatchdogPolicyTests: XCTestCase {
    func testNewBuffersAdvanceTheBaseline() {
        XCTAssertEqual(
            AudioBufferWatchdogPolicy.evaluate(
                previousBufferCount: 3,
                currentBufferCount: 8,
                interruptionDuration: nil,
                maximumInterruptionDuration: 10
            ),
            .healthy(newBaseline: 8)
        )
    }

    func testStoppedBuffersFailEvenAfterEarlierHealthyBuffers() {
        XCTAssertEqual(
            AudioBufferWatchdogPolicy.evaluate(
                previousBufferCount: 8,
                currentBufferCount: 8,
                interruptionDuration: nil,
                maximumInterruptionDuration: 10
            ),
            .fail
        )
    }

    func testInterruptionWaitIsBounded() {
        XCTAssertEqual(
            AudioBufferWatchdogPolicy.evaluate(
                previousBufferCount: 8,
                currentBufferCount: 8,
                interruptionDuration: 9,
                maximumInterruptionDuration: 10
            ),
            .waitingForInterruption
        )
        XCTAssertEqual(
            AudioBufferWatchdogPolicy.evaluate(
                previousBufferCount: 8,
                currentBufferCount: 8,
                interruptionDuration: 10,
                maximumInterruptionDuration: 10
            ),
            .fail
        )
    }
}

final class TransientPresentationGateTests: XCTestCase {
    func testInvalidatedTimeoutCannotAffectLaterPresentation() {
        var gate = TransientPresentationGate()
        let old = gate.begin()
        gate.invalidate()
        let current = gate.begin()

        XCTAssertFalse(gate.consume(old))
        XCTAssertTrue(gate.consume(current))
        XCTAssertFalse(gate.consume(current))
    }
}

final class SetupWindowLifecyclePolicyTests: XCTestCase {
    func testFirstRunCloseStaysIncompleteAndReopensOnDockActivation() {
        XCTAssertEqual(
            SetupWindowLifecyclePolicy.closeAction(
                wasCompletedBeforePresentation: false,
                isCompletedNow: false
            ),
            .leaveIncomplete
        )
        XCTAssertTrue(
            SetupWindowLifecyclePolicy.shouldOpenOnReopen(
                hasCompletedSetup: false,
                hasVisibleWindows: false
            )
        )
    }

    func testRerunCloseRestoresPreviousCompletedState() {
        XCTAssertEqual(
            SetupWindowLifecyclePolicy.closeAction(
                wasCompletedBeforePresentation: true,
                isCompletedNow: false
            ),
            .restoreCompletedState
        )
    }

    func testCompletedWizardCloseNeedsNoRestoration() {
        XCTAssertEqual(
            SetupWindowLifecyclePolicy.closeAction(
                wasCompletedBeforePresentation: true,
                isCompletedNow: true
            ),
            .none
        )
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

final class RetainedAudioStoreTests: XCTestCase {
    private enum InjectedError: Error {
        case history
        case cleanup
    }

    func testOwnershipRequiresCanonicalGeneratedUUIDWAVName() throws {
        let identifier = UUID()
        let owned = identifier.uuidString + ".wav"

        XCTAssertTrue(RetainedAudioStore.isOwnedFileName(owned))
        XCTAssertFalse(RetainedAudioStore.isOwnedFileName(identifier.uuidString.lowercased() + ".wav"))
        XCTAssertFalse(RetainedAudioStore.isOwnedFileName("../\(owned)"))
        XCTAssertFalse(RetainedAudioStore.isOwnedFileName(identifier.uuidString + ".txt"))
        XCTAssertThrowsError(try RetainedAudioStore.read(
            fileName: "../\(owned)",
            from: URL(fileURLWithPath: "/tmp/audio", isDirectory: true)
        ))
    }

    func testCopyUsesRestrictivePermissionsAndVerifiedRemoval() throws {
        let root = temporaryDirectory(prefix: "retained-audio-copy")
        let source = root.appendingPathComponent("source.wav")
        let retained = root.appendingPathComponent("retained", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: root) }

        let copied = try RetainedAudioStore.copy(from: source, to: retained)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: retained.path)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: copied.fileURL.path)

        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try Data(contentsOf: copied.fileURL), Data("audio".utf8))

        try RetainedAudioStore.remove(fileName: copied.fileName, from: retained)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copied.fileURL.path))
        XCTAssertNoThrow(try RetainedAudioStore.remove(fileName: copied.fileName, from: retained))
    }

    func testHistoryFailureCompensatesRetainedAudioAndReportsCleanupFailure() throws {
        let fileName = UUID().uuidString + ".wav"
        var compensatedNames: [String] = []

        XCTAssertThrowsError(
            try RetainedAudioHistoryTransaction.commit(
                audioFileName: fileName,
                appendHistory: { throw InjectedError.history },
                compensateAudio: { compensatedNames.append($0) }
            ) as Int
        ) { error in
            let transactionError = error as? RetainedAudioHistoryCommitError
            XCTAssertNotNil(transactionError)
            XCTAssertNil(transactionError?.compensationError)
        }
        XCTAssertEqual(compensatedNames, [fileName])

        XCTAssertThrowsError(
            try RetainedAudioHistoryTransaction.commit(
                audioFileName: fileName,
                appendHistory: { throw InjectedError.history },
                compensateAudio: { _ in throw InjectedError.cleanup }
            ) as Int
        ) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("History commit failed"))
            XCTAssertTrue(message.contains("cleanup also failed"))
        }
    }

    func testHistoryFailureRemovesActualCopiedAudio() throws {
        let root = temporaryDirectory(prefix: "retained-audio-transaction")
        let source = root.appendingPathComponent("source.wav")
        let retained = root.appendingPathComponent("retained", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: root) }
        let copied = try RetainedAudioStore.copy(from: source, to: retained)

        XCTAssertThrowsError(
            try RetainedAudioHistoryTransaction.commit(
                audioFileName: copied.fileName,
                appendHistory: { throw InjectedError.history },
                compensateAudio: {
                    try RetainedAudioStore.remove(fileName: $0, from: retained)
                }
            ) as Int
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: copied.fileURL.path))
    }

    func testReconciliationPreservesReferencesAndForeignFilesWhileQuarantiningOrphans() throws {
        let root = temporaryDirectory(prefix: "retained-audio-reconcile")
        let quarantine = root.appendingPathComponent(
            RetainedAudioStore.quarantineDirectoryName,
            isDirectory: true
        )
        try RetainedAudioStore.prepareDirectory(quarantine)
        defer { try? FileManager.default.removeItem(at: root) }

        let referenced = UUID().uuidString + ".wav"
        let orphan = UUID().uuidString + ".wav"
        let restore = UUID().uuidString + ".wav"
        let expired = UUID().uuidString + ".wav"
        let recent = UUID().uuidString + ".wav"
        let legacyWithoutMarker = UUID().uuidString + ".wav"
        let symlinkName = UUID().uuidString + ".wav"
        let now = Date(timeIntervalSince1970: 2_000_000_000)

        try writeFixture(named: referenced, in: root)
        try writeFixture(named: orphan, in: root)
        try writeFixture(named: "foreign.wav", in: root)
        try writeFixture(named: "foreign.txt", in: root)
        try writeFixture(named: restore, in: quarantine)
        try writeFixture(named: expired, in: quarantine)
        try writeFixture(named: recent, in: quarantine)
        try writeFixture(named: legacyWithoutMarker, in: quarantine)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-30 * 24 * 60 * 60)],
            ofItemAtPath: quarantine.appendingPathComponent(legacyWithoutMarker).path
        )
        try Data(String(now.addingTimeInterval(-8 * 24 * 60 * 60).timeIntervalSince1970).utf8)
            .write(to: quarantine.appendingPathComponent(
                RetainedAudioStore.quarantineMarkerFileName(for: expired)
            ))
        try Data(String(now.addingTimeInterval(-60).timeIntervalSince1970).utf8)
            .write(to: quarantine.appendingPathComponent(
                RetainedAudioStore.quarantineMarkerFileName(for: recent)
            ))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(symlinkName),
            withDestinationURL: root.appendingPathComponent("foreign.txt")
        )

        let report = try RetainedAudioStore.reconcile(
            directory: root,
            referencedFileNames: [referenced, restore],
            now: now
        )

        XCTAssertEqual(report.restoredFileNames, [restore])
        XCTAssertEqual(report.quarantinedFileNames, [orphan])
        XCTAssertEqual(report.deletedFileNames, [expired])
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(referenced).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(restore).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("foreign.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("foreign.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(symlinkName).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantine.appendingPathComponent(orphan).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantine.appendingPathComponent(recent).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: quarantine.appendingPathComponent(legacyWithoutMarker).path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: quarantine.appendingPathComponent(
                RetainedAudioStore.quarantineMarkerFileName(for: legacyWithoutMarker)
            ).path
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantine.appendingPathComponent(expired).path))
        let referencedAttributes = try FileManager.default.attributesOfItem(
            atPath: root.appendingPathComponent(referenced).path
        )
        XCTAssertEqual((referencedAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let recentAttributes = try FileManager.default.attributesOfItem(
            atPath: quarantine.appendingPathComponent(recent).path
        )
        XCTAssertEqual((recentAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testNewlyQuarantinedAudioIsNeverDeletedInTheSameRun() throws {
        let root = temporaryDirectory(prefix: "retained-audio-new-quarantine")
        try RetainedAudioStore.prepareDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let orphan = UUID().uuidString + ".wav"
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let quarantine = root.appendingPathComponent(
            RetainedAudioStore.quarantineDirectoryName,
            isDirectory: true
        )
        try RetainedAudioStore.prepareDirectory(quarantine)
        let marker = quarantine.appendingPathComponent(
            RetainedAudioStore.quarantineMarkerFileName(for: orphan)
        )
        try Data("0".utf8).write(to: marker)
        try writeFixture(named: orphan, in: root)

        let report = try RetainedAudioStore.reconcile(
            directory: root,
            referencedFileNames: [],
            now: now,
            quarantineRetentionInterval: 0
        )

        XCTAssertEqual(report.quarantinedFileNames, [orphan])
        XCTAssertTrue(report.deletedFileNames.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: quarantine.appendingPathComponent(orphan).path
        ))
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), String(now.timeIntervalSince1970))
    }

    func testSymlinkedQuarantineDirectoryIsRejectedWithoutTouchingTarget() throws {
        let root = temporaryDirectory(prefix: "retained-audio-symlink-root")
        let outside = temporaryDirectory(prefix: "retained-audio-symlink-outside")
        try RetainedAudioStore.prepareDirectory(root)
        try RetainedAudioStore.prepareDirectory(outside)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let outsideAudio = UUID().uuidString + ".wav"
        try writeFixture(named: outsideAudio, in: outside)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(RetainedAudioStore.quarantineDirectoryName),
            withDestinationURL: outside
        )

        XCTAssertThrowsError(try RetainedAudioStore.reconcile(
            directory: root,
            referencedFileNames: [],
            now: Date(timeIntervalSince1970: 2_000_000_000),
            quarantineRetentionInterval: 0
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent(outsideAudio).path))
    }

    func testReadAndRemovalRejectUUIDNamedSymlinksAndDirectories() throws {
        let root = temporaryDirectory(prefix: "retained-audio-leaf-types")
        let outside = temporaryDirectory(prefix: "retained-audio-leaf-target")
        try RetainedAudioStore.prepareDirectory(root)
        try RetainedAudioStore.prepareDirectory(outside)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let symlinkName = UUID().uuidString + ".wav"
        let directoryName = UUID().uuidString + ".wav"
        let target = outside.appendingPathComponent("private.txt")
        try Data("private".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(symlinkName),
            withDestinationURL: target
        )
        let namedDirectory = root.appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: namedDirectory, withIntermediateDirectories: true)
        let nested = namedDirectory.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: nested)

        XCTAssertThrowsError(try RetainedAudioStore.read(fileName: symlinkName, from: root))
        XCTAssertThrowsError(try RetainedAudioStore.remove(fileName: symlinkName, from: root))
        XCTAssertThrowsError(try RetainedAudioStore.read(fileName: directoryName, from: root))
        XCTAssertThrowsError(try RetainedAudioStore.remove(fileName: directoryName, from: root))
        XCTAssertEqual(try Data(contentsOf: target), Data("private".utf8))
        XCTAssertEqual(try Data(contentsOf: nested), Data("keep".utf8))
    }

    private func temporaryDirectory(prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    private func writeFixture(named fileName: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(fileName.utf8).write(to: directory.appendingPathComponent(fileName))
    }
}

final class PipelineHistoryStoreCharacterizationTests: XCTestCase {
    private struct InjectedFailure: LocalizedError {
        var errorDescription: String? { "injected failure" }
    }

    func testFreshInMemoryStoreIsEmptyAndIsolatedFromAnotherStore() throws {
        let first = PipelineHistoryStore(storage: .inMemory)
        let second = PipelineHistoryStore(storage: .inMemory)

        XCTAssertNoThrow(try first.append(makeItem(index: 1), maxCount: 10))
        XCTAssertEqual(try first.loadAllHistory().map(\.rawTranscript), ["raw-1"])
        XCTAssertTrue(try second.loadAllHistory().isEmpty)
    }

    func testAppendRoundTripsEveryPersistedField() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        let original = makeItem(index: 7, audioFileName: "seven.wav")

        XCTAssertEqual(try store.append(original, maxCount: 10), [])
        let loaded = try XCTUnwrap(try store.loadAllHistory().first)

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

        XCTAssertEqual(try store.loadAllHistory().map(\.rawTranscript), ["raw-3", "raw-2", "raw-1"])
    }

    func testAppendTrimsOldestRowsAndReturnsTheirAudioNames() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        _ = try store.append(makeItem(index: 1, audioFileName: "one.wav"), maxCount: 2)
        _ = try store.append(makeItem(index: 2), maxCount: 2)

        let dropped = try store.append(makeItem(index: 3, audioFileName: "three.wav"), maxCount: 2)

        XCTAssertEqual(dropped, ["one.wav"])
        XCTAssertEqual(try store.loadAllHistory().map(\.rawTranscript), ["raw-3", "raw-2"])
    }

    func testDeleteReturnsAudioNameAndMissingDeleteIsInert() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        let item = makeItem(index: 1, audioFileName: "one.wav")
        _ = try store.append(item, maxCount: 10)

        XCTAssertEqual(try store.delete(id: item.id), "one.wav")
        XCTAssertNil(try store.delete(id: UUID()))
        XCTAssertTrue(try store.loadAllHistory().isEmpty)
    }

    func testClearAndNonpositiveTrimReturnOwnedAudioNames() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        _ = try store.append(makeItem(index: 1, audioFileName: "one.wav"), maxCount: 10)
        _ = try store.append(makeItem(index: 2), maxCount: 10)
        _ = try store.append(makeItem(index: 3, audioFileName: "three.wav"), maxCount: 10)

        XCTAssertEqual(try store.trim(to: 0), ["three.wav", "one.wav"])
        XCTAssertTrue(try store.loadAllHistory().isEmpty)

        _ = try store.append(makeItem(index: 4, audioFileName: "four.wav"), maxCount: 10)
        XCTAssertEqual(try store.trim(to: -1), ["four.wav"])
        XCTAssertTrue(try store.loadAllHistory().isEmpty)
    }

    func testHistoryRejectsOversizedSensitiveSelections() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        let oversizedEdit = String(
            repeating: "x",
            count: ContextTextPolicy.editSelectionMaximumUTF8Bytes + 1
        )
        let oversizedContext = String(
            repeating: "y",
            count: ContextTextPolicy.contextSelectionMaximumUTF8Bytes + 1
        )

        XCTAssertThrowsError(try store.append(
            PipelineHistoryItem(
                intent: .commandManual,
                selectedText: oversizedEdit,
                timestamp: Date(),
                rawTranscript: "rewrite",
                postProcessedTranscript: "result",
                postProcessingPrompt: nil,
                contextSummary: "",
                contextScreenshotDataURL: nil,
                contextScreenshotStatus: "none",
                postProcessingStatus: "complete",
                debugStatus: "",
                customVocabulary: ""
            ),
            maxCount: 10
        ))
        XCTAssertThrowsError(try store.append(
            PipelineHistoryItem(
                capturedSelection: oversizedContext,
                timestamp: Date(),
                rawTranscript: "hello",
                postProcessedTranscript: "Hello.",
                postProcessingPrompt: nil,
                contextSummary: "",
                contextScreenshotDataURL: nil,
                contextScreenshotStatus: "none",
                postProcessingStatus: "complete",
                debugStatus: "",
                customVocabulary: ""
            ),
            maxCount: 10
        ))
        XCTAssertTrue(try store.loadAllHistory().isEmpty)
    }

    func testPersistentLoadFailurePreservesTheOriginalSQLiteFileAndSurfaces() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("PipelineHistory.sqlite")
        let original = Data("preserve me".utf8)
        try original.write(to: storeURL)

        let store = PipelineHistoryStore(storage: .sqlite(storeURL)) { operation in
            operation == .persistentStoreLoad ? InjectedFailure() : nil
        }

        XCTAssertThrowsError(try store.loadAllHistory())
        XCTAssertThrowsError(try store.append(makeItem(index: 1), maxCount: 10))
        XCTAssertEqual(try Data(contentsOf: storeURL), original)
    }

    func testInjectedLoadFailureIsNotReportedAsEmptyHistory() throws {
        let store = PipelineHistoryStore(storage: .inMemory) { operation in
            operation == .historyFetch ? InjectedFailure() : nil
        }
        _ = try store.append(makeItem(index: 1), maxCount: 10)

        XCTAssertThrowsError(try store.loadAllHistory())
    }

    func testAppendSaveFailureRollsBackTheEntry() throws {
        var shouldFailSave = true
        let store = PipelineHistoryStore(storage: .inMemory) { operation in
            operation == .save && shouldFailSave ? InjectedFailure() : nil
        }

        XCTAssertThrowsError(try store.append(makeItem(index: 1), maxCount: 10))
        shouldFailSave = false
        XCTAssertTrue(try store.loadAllHistory().isEmpty)
    }

    func testAppendAndTrimSaveFailureRollsBackInsertionAndOldRowDeletion() throws {
        var shouldFailSave = false
        let store = PipelineHistoryStore(storage: .inMemory) { operation in
            operation == .save && shouldFailSave ? InjectedFailure() : nil
        }
        _ = try store.append(makeItem(index: 1, audioFileName: "one.wav"), maxCount: 2)
        _ = try store.append(makeItem(index: 2, audioFileName: "two.wav"), maxCount: 2)

        shouldFailSave = true
        XCTAssertThrowsError(
            try store.append(makeItem(index: 3, audioFileName: "three.wav"), maxCount: 2)
        )
        shouldFailSave = false

        let retained = try store.loadAllHistory()
        XCTAssertEqual(retained.map(\.rawTranscript), ["raw-2", "raw-1"])
        XCTAssertEqual(retained.compactMap(\.audioFileName), ["two.wav", "one.wav"])
    }

    func testTrimAndClearSaveFailuresRollBackStagedDeletions() throws {
        var shouldFailSave = false
        let store = PipelineHistoryStore(storage: .inMemory) { operation in
            operation == .save && shouldFailSave ? InjectedFailure() : nil
        }
        _ = try store.append(makeItem(index: 1, audioFileName: "one.wav"), maxCount: 10)
        _ = try store.append(makeItem(index: 2, audioFileName: "two.wav"), maxCount: 10)

        shouldFailSave = true
        XCTAssertThrowsError(try store.trim(to: 1))
        shouldFailSave = false
        XCTAssertEqual(try store.loadAllHistory().count, 2)

        shouldFailSave = true
        XCTAssertThrowsError(try store.clearAll())
        shouldFailSave = false
        XCTAssertEqual(try store.loadAllHistory().count, 2)
    }

    func testInjectedTrimAndClearFailuresLeaveHistoryIntact() throws {
        var failMutation = false
        let store = PipelineHistoryStore(storage: .inMemory) { operation in
            operation == .mutationFetch && failMutation ? InjectedFailure() : nil
        }
        _ = try store.append(makeItem(index: 1), maxCount: 10)
        _ = try store.append(makeItem(index: 2), maxCount: 10)
        failMutation = true

        XCTAssertThrowsError(try store.trim(to: 1))
        XCTAssertThrowsError(try store.clearAll())
        failMutation = false
        XCTAssertEqual(try store.loadAllHistory().count, 2)
    }

    func testDuplicateIdentifiersAreRejectedWithoutReplacingHistory() throws {
        let store = PipelineHistoryStore(storage: .inMemory)
        let item = makeItem(index: 1)
        _ = try store.append(item, maxCount: 10)

        XCTAssertThrowsError(try store.append(item, maxCount: 10))
        XCTAssertEqual(try store.loadAllHistory().count, 1)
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

// MARK: - Credential storage

final class CredentialMigrationPrecedenceTests: XCTestCase {
    func testAnExistingDestinationValueWinsAndNeedsNoMigration() {
        let resolution = CredentialMigration.resolve(
            destination: "current",
            plaintextFile: "file",
            legacyKeychain: "legacy"
        )

        XCTAssertEqual(resolution.value, "current")
        XCTAssertEqual(resolution.source, .destination)
        XCTAssertFalse(resolution.requiresMigration)
    }

    func testThePlaintextFileWinsOverTheLegacyKeychain() {
        let resolution = CredentialMigration.resolve(
            destination: nil,
            plaintextFile: "file",
            legacyKeychain: "legacy"
        )

        XCTAssertEqual(resolution.value, "file")
        XCTAssertEqual(resolution.source, .plaintextFile)
        XCTAssertTrue(resolution.requiresMigration)
    }

    func testTheLegacyKeychainIsUsedWhenNoOtherSourceExists() {
        let resolution = CredentialMigration.resolve(
            destination: nil,
            plaintextFile: nil,
            legacyKeychain: "legacy"
        )

        XCTAssertEqual(resolution.value, "legacy")
        XCTAssertEqual(resolution.source, .legacyKeychain)
    }

    func testWhitespaceOnlyValuesAreTreatedAsAbsent() {
        let resolution = CredentialMigration.resolve(
            destination: "   \n ",
            plaintextFile: "  ",
            legacyKeychain: "legacy"
        )

        XCTAssertEqual(resolution.value, "legacy")
        XCTAssertEqual(resolution.source, .legacyKeychain)
    }

    func testValuesAreTrimmed() {
        let resolution = CredentialMigration.resolve(
            destination: nil,
            plaintextFile: "  spaced-key \n",
            legacyKeychain: nil
        )

        XCTAssertEqual(resolution.value, "spaced-key")
    }

    func testNoSourceResolvesToAbsent() {
        XCTAssertEqual(
            CredentialMigration.resolve(destination: nil, plaintextFile: nil, legacyKeychain: nil),
            .absent
        )
    }
}

final class CredentialMigratorTests: XCTestCase {
    private func makeSettingsFile(_ contents: [String: String]) throws -> PlaintextCredentialFile {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(".settings")
        try JSONEncoder().encode(contents).write(to: url)
        return PlaintextCredentialFile(url: url)
    }

    /// Regression: the previous implementation stored a single `keychain_migration_done`
    /// marker, so examining the first account permanently stranded every other account.
    func testEveryAccountMigratesRatherThanOnlyTheFirst() throws {
        let destination = InMemoryCredentialStore()
        let legacy = InMemoryCredentialStore(values: [
            "groq_api_key": "legacy-groq",
            "transcription_api_key": "legacy-transcription"
        ])

        let report = CredentialMigrator(
            destination: destination,
            legacyKeychain: legacy,
            plaintextFile: nil
        )
        .migrate(accounts: ["groq_api_key", "transcription_api_key"])

        XCTAssertEqual(destination.value(for: "groq_api_key"), "legacy-groq")
        XCTAssertEqual(destination.value(for: "transcription_api_key"), "legacy-transcription")
        XCTAssertEqual(Set(report.migratedAccounts), ["groq_api_key", "transcription_api_key"])
        XCTAssertTrue(report.isClean)
        XCTAssertTrue(legacy.storedAccounts.isEmpty)
    }

    func testAFailedDestinationWriteLeavesTheSourceIntact() throws {
        let destination = InMemoryCredentialStore(
            failureProvider: { operation, _ in
                operation == .save ? CredentialStoreError.writeFailed(account: "groq_api_key", status: -25299) : nil
            }
        )
        let legacy = InMemoryCredentialStore(values: ["groq_api_key": "legacy-groq"])

        let report = CredentialMigrator(
            destination: destination,
            legacyKeychain: legacy,
            plaintextFile: nil
        )
        .migrate(accounts: ["groq_api_key"])

        XCTAssertEqual(legacy.value(for: "groq_api_key"), "legacy-groq")
        XCTAssertTrue(legacy.deletedAccounts.isEmpty)
        XCTAssertTrue(report.migratedAccounts.isEmpty)
        XCTAssertEqual(report.failures.count, 1)
    }

    /// A store that reports success but does not persist must not cause source deletion.
    func testAWriteThatDoesNotReadBackLeavesTheSourceIntact() throws {
        let destination = InMemoryCredentialStore(silentlyDroppedAccounts: ["groq_api_key"])
        let legacy = InMemoryCredentialStore(values: ["groq_api_key": "legacy-groq"])

        let report = CredentialMigrator(
            destination: destination,
            legacyKeychain: legacy,
            plaintextFile: nil
        )
        .migrate(accounts: ["groq_api_key"])

        XCTAssertNil(destination.value(for: "groq_api_key"))
        XCTAssertEqual(legacy.value(for: "groq_api_key"), "legacy-groq")
        XCTAssertTrue(legacy.deletedAccounts.isEmpty)
        XCTAssertTrue(report.migratedAccounts.isEmpty)
        XCTAssertEqual(report.failures.count, 1)
    }

    func testAnUnreadableDestinationNeitherWritesNorDeletes() throws {
        let destination = InMemoryCredentialStore(
            failureProvider: { operation, _ in
                operation == .load ? CredentialStoreError.readFailed(account: "groq_api_key", status: -25300) : nil
            }
        )
        let legacy = InMemoryCredentialStore(values: ["groq_api_key": "legacy-groq"])

        let report = CredentialMigrator(
            destination: destination,
            legacyKeychain: legacy,
            plaintextFile: nil
        )
        .migrate(accounts: ["groq_api_key"])

        XCTAssertEqual(legacy.value(for: "groq_api_key"), "legacy-groq")
        XCTAssertTrue(legacy.deletedAccounts.isEmpty)
        XCTAssertEqual(report.failures.count, 1)
    }

    func testAnExistingDestinationValueIsNotOverwrittenByAStaleSource() throws {
        let destination = InMemoryCredentialStore(values: ["groq_api_key": "current"])
        let legacy = InMemoryCredentialStore(values: ["groq_api_key": "stale"])
        let settings = try makeSettingsFile(["groq_api_key": "also-stale"])

        let report = CredentialMigrator(
            destination: destination,
            legacyKeychain: legacy,
            plaintextFile: settings
        )
        .migrate(accounts: ["groq_api_key"])

        XCTAssertEqual(destination.value(for: "groq_api_key"), "current")
        XCTAssertTrue(report.migratedAccounts.isEmpty)
        // The stale cleartext copies are still erased, since the destination is proven good.
        XCTAssertNil(legacy.value(for: "groq_api_key"))
        XCTAssertFalse(settings.exists)
    }

    func testMigratedPlaintextCredentialsAreErasedFromDisk() throws {
        let destination = InMemoryCredentialStore()
        let settings = try makeSettingsFile([
            "groq_api_key": "file-groq",
            "keychain_migration_done": "true"
        ])

        let report = CredentialMigrator(
            destination: destination,
            legacyKeychain: nil,
            plaintextFile: settings
        )
        .migrate(accounts: ["groq_api_key"])

        XCTAssertEqual(destination.value(for: "groq_api_key"), "file-groq")
        XCTAssertTrue(report.isClean)
        // Nothing but the legacy marker would remain, so the file is removed entirely.
        XCTAssertFalse(settings.exists)
    }

    func testACorruptSettingsFileIsReportedAndPreserved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(".settings")
        let original = Data("{ not json".utf8)
        try original.write(to: url)

        let destination = InMemoryCredentialStore()
        let legacy = InMemoryCredentialStore(values: ["groq_api_key": "legacy-groq"])

        let report = CredentialMigrator(
            destination: destination,
            legacyKeychain: legacy,
            plaintextFile: PlaintextCredentialFile(url: url)
        )
        .migrate(accounts: ["groq_api_key"])

        XCTAssertEqual(report.failures.count, 1)
        // The corrupt file is preserved byte for byte for inspection.
        XCTAssertEqual(try Data(contentsOf: url), original)
        // A corrupt file does not block migrating the legacy Keychain item.
        XCTAssertEqual(destination.value(for: "groq_api_key"), "legacy-groq")
    }

    func testMigrationIsIdempotent() throws {
        let destination = InMemoryCredentialStore()
        let legacy = InMemoryCredentialStore(values: ["groq_api_key": "legacy-groq"])
        let migrator = CredentialMigrator(
            destination: destination,
            legacyKeychain: legacy,
            plaintextFile: nil
        )

        _ = migrator.migrate(accounts: ["groq_api_key"])
        let second = migrator.migrate(accounts: ["groq_api_key"])

        XCTAssertEqual(destination.value(for: "groq_api_key"), "legacy-groq")
        XCTAssertTrue(second.migratedAccounts.isEmpty)
        XCTAssertTrue(second.isClean)
    }

    func testAnAbsentCredentialIsNotInvented() throws {
        let destination = InMemoryCredentialStore()

        let report = CredentialMigrator(
            destination: destination,
            legacyKeychain: InMemoryCredentialStore(),
            plaintextFile: nil
        )
        .migrate(accounts: ["groq_api_key"])

        XCTAssertTrue(destination.storedAccounts.isEmpty)
        XCTAssertTrue(report.migratedAccounts.isEmpty)
        XCTAssertTrue(report.isClean)
    }
}

final class PlaintextCredentialFileTests: XCTestCase {
    private func makeFile(_ contents: [String: String]) throws -> PlaintextCredentialFile {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(".settings")
        try JSONEncoder().encode(contents).write(to: url)
        return PlaintextCredentialFile(url: url)
    }

    func testAMissingFileIsNotAnError() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(".settings")

        XCTAssertEqual(try PlaintextCredentialFile(url: url).loadAll(), [:])
    }

    func testTheLegacyMigrationMarkerIsNotTreatedAsACredential() throws {
        let file = try makeFile([
            "groq_api_key": "value",
            "keychain_migration_done": "true"
        ])

        XCTAssertEqual(try file.loadAll(), ["groq_api_key": "value"])
    }

    func testRemainingCredentialsSurviveAPartialRemoval() throws {
        let file = try makeFile([
            "groq_api_key": "value",
            "transcription_api_key": "other"
        ])

        try file.removeAccounts(["groq_api_key"])

        XCTAssertEqual(try file.loadAll(), ["transcription_api_key": "other"])
    }

    func testARewrittenFileIsOwnerOnlyFromCreation() throws {
        let file = try makeFile([
            "groq_api_key": "value",
            "transcription_api_key": "other"
        ])

        try file.removeAccounts(["groq_api_key"])

        let attributes = try FileManager.default.attributesOfItem(atPath: file.url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testTheFileIsDeletedOnceNoCredentialRemains() throws {
        let file = try makeFile(["groq_api_key": "value"])

        try file.removeAccounts(["groq_api_key"])

        XCTAssertFalse(file.exists)
    }

    func testACorruptFileThrowsAndIsPreserved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(".settings")
        try Data("{".utf8).write(to: url)
        let file = PlaintextCredentialFile(url: url)

        XCTAssertThrowsError(try file.loadAll()) { error in
            XCTAssertEqual(error as? PlaintextCredentialFileError, .corrupt(path: url.path))
        }
        XCTAssertTrue(file.exists)
    }
}
