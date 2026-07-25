import XCTest
@testable import FreeFlowShortcutCore

private struct ShortcutTraceHarness {
    var matcherState = ShortcutInputState()
    var sessionController = DictationShortcutSessionController()
    var isTranscribing = false
    let configuration: ShortcutConfiguration

    mutating func feed(_ event: ShortcutInputEvent) -> ([ShortcutEvent], [DictationShortcutAction]) {
        let result = ShortcutMatcher.reduce(
            state: matcherState,
            event: event,
            configuration: configuration
        )
        matcherState = result.state

        var actions: [DictationShortcutAction] = []
        for shortcutEvent in result.emittedEvents {
            if let action = sessionController.handle(
                event: shortcutEvent,
                isTranscribing: isTranscribing
            ) {
                actions.append(action)
                if action == .stop {
                    isTranscribing = true
                }
            }
        }
        return (result.emittedEvents, actions)
    }
}

final class ShortcutMatcherCharacterizationTests: XCTestCase {
    func testDefaultFnHoldActivatesAndDeactivates() {
        let configuration = ShortcutConfiguration(
            hold: .defaultHold,
            toggle: .defaultToggle
        )

        let pressed = ShortcutMatcher.reduce(
            state: ShortcutInputState(),
            event: .modifierChanged(keyCode: 63, isDown: true),
            configuration: configuration
        )

        XCTAssertEqual(pressed.emittedEvents, [.holdActivated])
        XCTAssertEqual(pressed.consumeDecision, .consume)
        XCTAssertTrue(pressed.state.holdIsActive)

        let released = ShortcutMatcher.reduce(
            state: pressed.state,
            event: .modifierChanged(keyCode: 63, isDown: false),
            configuration: configuration
        )

        XCTAssertEqual(released.emittedEvents, [.holdDeactivated])
        XCTAssertEqual(released.consumeDecision, .consume)
        XCTAssertFalse(released.state.holdIsActive)
    }

    func testCommandAddedWhileFnIsHeldActivatesToggleWithoutDroppingHold() {
        let configuration = ShortcutConfiguration(
            hold: .defaultHold,
            toggle: .defaultToggle
        )
        let holdingFn = ShortcutMatcher.reduce(
            state: ShortcutInputState(),
            event: .modifierChanged(keyCode: 63, isDown: true),
            configuration: configuration
        )

        let commandAdded = ShortcutMatcher.reduce(
            state: holdingFn.state,
            event: .modifierChanged(keyCode: 55, isDown: true),
            configuration: configuration
        )

        XCTAssertEqual(commandAdded.emittedEvents, [.toggleActivated])
        XCTAssertTrue(commandAdded.state.holdIsActive)
        XCTAssertTrue(commandAdded.state.toggleIsActive)
        XCTAssertEqual(commandAdded.consumeDecision, .consume)
    }

    func testCommandThenFnActivatesToggleBeforeHold() {
        let configuration = ShortcutConfiguration(
            hold: .defaultHold,
            toggle: .defaultToggle
        )
        let commandPressed = ShortcutMatcher.reduce(
            state: ShortcutInputState(),
            event: .modifierChanged(keyCode: 55, isDown: true),
            configuration: configuration
        )

        XCTAssertEqual(commandPressed.emittedEvents, [])
        XCTAssertEqual(commandPressed.consumeDecision, .passthrough)

        let fnPressed = ShortcutMatcher.reduce(
            state: commandPressed.state,
            event: .modifierChanged(keyCode: 63, isDown: true),
            configuration: configuration
        )

        XCTAssertEqual(fnPressed.emittedEvents, [.toggleActivated, .holdActivated])
        XCTAssertEqual(fnPressed.consumeDecision, .consume)
        XCTAssertTrue(fnPressed.state.toggleIsActive)
        XCTAssertTrue(fnPressed.state.holdIsActive)
    }

    func testReleasingFnFromCommandFnDeactivatesHoldBeforeToggle() {
        let configuration = ShortcutConfiguration(
            hold: .defaultHold,
            toggle: .defaultToggle
        )
        let active = ShortcutInputState(
            pressedKeyCodes: [],
            pressedModifierKeyCodes: [55, 63],
            holdIsActive: true,
            toggleIsActive: true,
            copyAgainIsActive: false
        )

        let released = ShortcutMatcher.reduce(
            state: active,
            event: .modifierChanged(keyCode: 63, isDown: false),
            configuration: configuration
        )

        XCTAssertEqual(released.emittedEvents, [.holdDeactivated, .toggleDeactivated])
        XCTAssertEqual(released.consumeDecision, .consume)
    }

    func testBackendResetReleasesEveryActiveBindingInLeastSpecificFirstOrder() {
        let configuration = ShortcutConfiguration(
            hold: .defaultHold,
            toggle: .defaultToggle
        )
        let bothActive = ShortcutInputState(
            pressedKeyCodes: [],
            pressedModifierKeyCodes: [55, 63],
            holdIsActive: true,
            toggleIsActive: true,
            copyAgainIsActive: false
        )

        let reset = ShortcutMatcher.reduce(
            state: bothActive,
            event: .backendReset,
            configuration: configuration
        )

        XCTAssertEqual(reset.emittedEvents, [.holdDeactivated, .toggleDeactivated])
        XCTAssertEqual(reset.consumeDecision, .passthrough)
        XCTAssertEqual(reset.state, ShortcutInputState())
    }

    func testUnrelatedKeyPassesThroughWithoutChangingState() {
        let initial = ShortcutInputState()
        let result = ShortcutMatcher.reduce(
            state: initial,
            event: .keyChanged(keyCode: 0, isDown: true, isRepeat: false),
            configuration: ShortcutConfiguration(hold: .defaultHold, toggle: .defaultToggle)
        )

        XCTAssertEqual(result.emittedEvents, [])
        XCTAssertEqual(result.consumeDecision, .passthrough)
        XCTAssertEqual(result.state.pressedKeyCodes, [0])
    }

    func testRepeatForActiveKeyBindingIsConsumedWithoutReactivation() {
        let f5 = ShortcutPreset.f5.binding
        let configuration = ShortcutConfiguration(hold: f5, toggle: .disabled)
        let pressed = ShortcutMatcher.reduce(
            state: ShortcutInputState(),
            event: .keyChanged(keyCode: 96, isDown: true, isRepeat: false),
            configuration: configuration
        )

        let repeated = ShortcutMatcher.reduce(
            state: pressed.state,
            event: .keyChanged(keyCode: 96, isDown: true, isRepeat: true),
            configuration: configuration
        )

        XCTAssertEqual(pressed.emittedEvents, [.holdActivated])
        XCTAssertEqual(repeated.emittedEvents, [])
        XCTAssertEqual(repeated.consumeDecision, .consume)
        XCTAssertEqual(repeated.state, pressed.state)
    }

    func testCopyAgainFiresOnlyOnEachLeadingEdge() {
        let f5 = ShortcutPreset.f5.binding
        let configuration = ShortcutConfiguration(
            hold: .disabled,
            toggle: .disabled,
            copyAgain: f5
        )
        let firstPress = ShortcutMatcher.reduce(
            state: ShortcutInputState(),
            event: .keyChanged(keyCode: 96, isDown: true, isRepeat: false),
            configuration: configuration
        )
        let repeated = ShortcutMatcher.reduce(
            state: firstPress.state,
            event: .keyChanged(keyCode: 96, isDown: true, isRepeat: true),
            configuration: configuration
        )
        let released = ShortcutMatcher.reduce(
            state: repeated.state,
            event: .keyChanged(keyCode: 96, isDown: false, isRepeat: false),
            configuration: configuration
        )
        let secondPress = ShortcutMatcher.reduce(
            state: released.state,
            event: .keyChanged(keyCode: 96, isDown: true, isRepeat: false),
            configuration: configuration
        )

        XCTAssertEqual(firstPress.emittedEvents, [.copyAgainTriggered])
        XCTAssertEqual(repeated.emittedEvents, [])
        XCTAssertEqual(released.emittedEvents, [])
        XCTAssertEqual(secondPress.emittedEvents, [.copyAgainTriggered])
    }

    func testExactModifierBindingRejectsTheWrongCommandKeySide() {
        let leftCommandFn = ShortcutBinding(
            keyCode: 63,
            keyDisplay: "Fn",
            modifiers: .command,
            kind: .modifierKey,
            preset: nil,
            exactModifierKeyCodes: [55, 63]
        )
        let configuration = ShortcutConfiguration(hold: .disabled, toggle: leftCommandFn)

        let wrongSide = ShortcutMatcher.reduce(
            state: ShortcutInputState(pressedModifierKeyCodes: [54]),
            event: .modifierChanged(keyCode: 63, isDown: true),
            configuration: configuration
        )
        XCTAssertEqual(wrongSide.emittedEvents, [])
        XCTAssertFalse(wrongSide.state.toggleIsActive)

        let exactSide = ShortcutMatcher.reduce(
            state: ShortcutInputState(pressedModifierKeyCodes: [55]),
            event: .modifierChanged(keyCode: 63, isDown: true),
            configuration: configuration
        )
        XCTAssertEqual(exactSide.emittedEvents, [.toggleActivated])
        XCTAssertTrue(exactSide.state.toggleIsActive)
    }

    func testPermittedAdditionalModifierDoesNotBreakAnExactBinding() {
        let leftCommandFn = ShortcutBinding(
            keyCode: 63,
            keyDisplay: "Fn",
            modifiers: .command,
            kind: .modifierKey,
            preset: nil,
            exactModifierKeyCodes: [55, 63]
        )
        let configuration = ShortcutConfiguration(
            hold: .disabled,
            toggle: leftCommandFn,
            permittedAdditionalExactMatchModifiers: .shift
        )

        let permitted = ShortcutMatcher.reduce(
            state: ShortcutInputState(pressedModifierKeyCodes: [55, 56]),
            event: .modifierChanged(keyCode: 63, isDown: true),
            configuration: configuration
        )
        XCTAssertEqual(permitted.emittedEvents, [.toggleActivated])

        let notPermitted = ShortcutMatcher.reduce(
            state: ShortcutInputState(pressedModifierKeyCodes: [55, 58]),
            event: .modifierChanged(keyCode: 63, isDown: true),
            configuration: configuration
        )
        XCTAssertEqual(notPermitted.emittedEvents, [])
    }

    func testPressedShortcutInputDetectionTracksOnlyReferencedInputs() {
        let configuration = ShortcutConfiguration(
            hold: .defaultHold,
            toggle: .defaultToggle,
            copyAgain: ShortcutPreset.f5.binding
        )

        XCTAssertTrue(
            ShortcutInputState(pressedModifierKeyCodes: [63])
                .hasPressedShortcutInputs(configuration: configuration)
        )
        XCTAssertTrue(
            ShortcutInputState(pressedModifierKeyCodes: [55])
                .hasPressedShortcutInputs(configuration: configuration)
        )
        XCTAssertTrue(
            ShortcutInputState(pressedKeyCodes: [96])
                .hasPressedShortcutInputs(configuration: configuration)
        )
        XCTAssertFalse(
            ShortcutInputState(pressedKeyCodes: [0], pressedModifierKeyCodes: [58])
                .hasPressedShortcutInputs(configuration: configuration)
        )
        XCTAssertFalse(ShortcutInputState().hasPressedShortcutInputs(configuration: configuration))
    }

    func testPhysicalCommandFnTraceStopsWithoutRestartingHold() {
        var harness = ShortcutTraceHarness(
            configuration: ShortcutConfiguration(hold: .defaultHold, toggle: .defaultToggle)
        )

        let commandDown = harness.feed(.modifierChanged(keyCode: 55, isDown: true))
        XCTAssertEqual(commandDown.0, [])
        XCTAssertEqual(commandDown.1, [])

        let firstFnDown = harness.feed(.modifierChanged(keyCode: 63, isDown: true))
        XCTAssertEqual(firstFnDown.0, [.toggleActivated, .holdActivated])
        XCTAssertEqual(firstFnDown.1, [.start(.toggle)])

        let fnUp = harness.feed(.modifierChanged(keyCode: 63, isDown: false))
        XCTAssertEqual(fnUp.0, [.holdDeactivated, .toggleDeactivated])
        XCTAssertEqual(fnUp.1, [])

        let secondFnDown = harness.feed(.modifierChanged(keyCode: 63, isDown: true))
        XCTAssertEqual(secondFnDown.0, [.toggleActivated, .holdActivated])
        XCTAssertEqual(secondFnDown.1, [.stop])
        XCTAssertTrue(harness.isTranscribing)
        XCTAssertNil(harness.sessionController.activeMode)
    }
}

final class DictationShortcutSessionCharacterizationTests: XCTestCase {
    func testHoldStartsOnActivationAndStopsOnRelease() {
        let controller = DictationShortcutSessionController()

        XCTAssertEqual(
            controller.handle(event: .holdActivated, isTranscribing: false),
            .start(.hold)
        )
        XCTAssertEqual(controller.activeMode, .hold)
        XCTAssertEqual(
            controller.handle(event: .holdDeactivated, isTranscribing: false),
            .stop
        )
        XCTAssertNil(controller.activeMode)
    }

    func testHoldCanLatchIntoToggleAndIgnoresOriginalHoldRelease() {
        let controller = DictationShortcutSessionController()
        _ = controller.handle(event: .holdActivated, isTranscribing: false)

        XCTAssertEqual(
            controller.handle(event: .toggleActivated, isTranscribing: false),
            .switchedToToggle
        )
        XCTAssertEqual(controller.activeMode, .toggle)
        XCTAssertNil(controller.handle(event: .toggleDeactivated, isTranscribing: false))
        XCTAssertTrue(controller.toggleStopArmed)
        XCTAssertNil(controller.handle(event: .holdDeactivated, isTranscribing: false))
        XCTAssertEqual(controller.activeMode, .toggle)
    }

    func testToggleRequiresReleaseBeforeSecondActivationStops() {
        let controller = DictationShortcutSessionController()

        XCTAssertEqual(
            controller.handle(event: .toggleActivated, isTranscribing: false),
            .start(.toggle)
        )
        XCTAssertNil(controller.handle(event: .toggleActivated, isTranscribing: false))
        XCTAssertNil(controller.handle(event: .toggleDeactivated, isTranscribing: false))
        XCTAssertEqual(
            controller.handle(event: .toggleActivated, isTranscribing: false),
            .stop
        )
        XCTAssertNil(controller.activeMode)
        XCTAssertFalse(controller.toggleStopArmed)
    }

    func testActiveTranscriptionBlocksStartingANewSession() {
        let controller = DictationShortcutSessionController()

        XCTAssertNil(controller.handle(event: .holdActivated, isTranscribing: true))
        XCTAssertNil(controller.handle(event: .toggleActivated, isTranscribing: true))
        XCTAssertNil(controller.activeMode)
    }

    func testCopyAgainNeverChangesDictationSessionState() {
        let controller = DictationShortcutSessionController()

        XCTAssertNil(controller.handle(event: .copyAgainTriggered, isTranscribing: false))
        XCTAssertNil(controller.activeMode)

        controller.beginManual(mode: .hold)
        XCTAssertNil(controller.handle(event: .copyAgainTriggered, isTranscribing: true))
        XCTAssertEqual(controller.activeMode, .hold)
    }

    func testBackendOwnerCanForceAndResetModesDeterministically() {
        let controller = DictationShortcutSessionController()

        controller.beginManual(mode: .hold)
        XCTAssertEqual(controller.activeMode, .hold)

        controller.forceToggleMode()
        XCTAssertEqual(controller.activeMode, .toggle)
        XCTAssertFalse(controller.toggleStopArmed)

        controller.reset()
        XCTAssertNil(controller.activeMode)
        XCTAssertFalse(controller.toggleStopArmed)
    }
}
