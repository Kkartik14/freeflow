import Foundation
import ApplicationServices
import AppKit
import CryptoKit

struct AppSelectionSnapshot {
    let appName: String?
    let bundleIdentifier: String?
    let windowTitle: String?
    let selectedText: String?
    let deliveryTarget: DeliveryTarget?
}

struct AppContext {
    let appName: String?
    let bundleIdentifier: String?
    let windowTitle: String?
    let selectedText: String?
    let currentActivity: String
    let contextSystemPrompt: String?
    let contextPrompt: String?
    let screenshotDataURL: String?
    let screenshotMimeType: String?
    let screenshotError: String?

    var contextSummary: String {
        currentActivity
    }
}

final class AppContextService {
    static let defaultContextModel = "qwen/qwen3.6-27b"
    static let defaultContextPrompt = """
You are a context synthesis assistant for a speech-to-text pipeline.
Given app/window metadata and an optional screenshot, output exactly two sentences that describe what the user is doing right now and the likely writing intent in the current window.
Prioritize concrete details only from the context: for email, identify recipients, subject or thread cues, and whether the user is replying or composing; for terminal/code/text work, identify the active command, file, document title, or topic.
If details are missing, state uncertainty instead of inventing facts.
Return only two sentences, no labels, no markdown, no extra commentary.
"""
    static let defaultContextPromptDate = "2026-02-24"
    static let defaultScreenshotMaxDimension: CGFloat = 1024

    private let apiKey: String
    private let endpoint: ProviderEndpoint?
    private let customContextPrompt: String
    private let contextModel: String
    private let maxScreenshotDataURILength = 500_000
    private let screenshotCompressionPrimary = 0.5
    private let screenshotMaxDimension: CGFloat
    private struct RetainedDeliveryElements {
        let focusedElement: AXUIElement
        let focusedWindow: AXUIElement
        let windowIdentifier: CGWindowID?
    }
    private struct FocusedTextSnapshot {
        let value: String
        let range: CFRange
        let selectedText: String?
        let state: DeliveryFocusedElement.SelectionState
    }
    private let deliveryIdentityLock = NSLock()
    private var deliveryElements: [UUID: RetainedDeliveryElements] = [:]
    private var deliveryIdentityOrder: [UUID] = []
    private let maximumRetainedDeliveryIdentities = 16
    private var contextRequestTimeoutSeconds: TimeInterval {
        let override = UserDefaults.standard.double(forKey: "context_request_timeout_seconds")
        return override > 0 ? override : 20
    }

    init(
        apiKey: String,
        baseURL: String = "https://api.groq.com/openai/v1",
        customContextPrompt: String = "",
        contextModel: String = AppContextService.defaultContextModel,
        screenshotMaxDimension: CGFloat = AppContextService.defaultScreenshotMaxDimension,
        allowLocalDevelopmentHTTP: Bool = false
    ) {
        self.apiKey = apiKey
        self.endpoint = try? ProviderEndpoint.parse(
            baseURL,
            mode: allowLocalDevelopmentHTTP ? .localDevelopment : .production
        )
        self.customContextPrompt = customContextPrompt
        let trimmedModel = contextModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.contextModel = trimmedModel.isEmpty ? Self.defaultContextModel : trimmedModel
        self.screenshotMaxDimension = screenshotMaxDimension > 0
            ? screenshotMaxDimension
            : AppContextService.defaultScreenshotMaxDimension
    }

    private func resolveContextPrompt() -> String {
        let trimmedPrompt = customContextPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedPrompt.isEmpty ? Self.defaultContextPrompt : trimmedPrompt
    }

    func collectSelectionSnapshot() -> AppSelectionSnapshot {
        guard let frontmostApp = NSWorkspace.shared.frontmostApplication else {
            return AppSelectionSnapshot(
                appName: nil,
                bundleIdentifier: nil,
                windowTitle: nil,
                selectedText: nil,
                deliveryTarget: nil
            )
        }

        let appElement = AXUIElementCreateApplication(frontmostApp.processIdentifier)
        guard let focusedElement = accessibilityElement(
            from: appElement,
            attribute: kAXFocusedUIElementAttribute as CFString
        ), let focusedWindow = accessibilityElement(
            from: appElement,
            attribute: kAXFocusedWindowAttribute as CFString
        ) else {
            return AppSelectionSnapshot(
                appName: frontmostApp.localizedName,
                bundleIdentifier: frontmostApp.bundleIdentifier,
                windowTitle: frontmostApp.localizedName,
                selectedText: nil,
                deliveryTarget: nil
            )
        }
        if accessibilityString(
            from: focusedElement,
            attribute: kAXSubroleAttribute as CFString
        ) == kAXSecureTextFieldSubrole as String {
            return AppSelectionSnapshot(
                appName: frontmostApp.localizedName,
                bundleIdentifier: frontmostApp.bundleIdentifier,
                windowTitle: focusedWindowTitle(from: focusedWindow) ?? frontmostApp.localizedName,
                selectedText: nil,
                deliveryTarget: nil
            )
        }
        guard let textSnapshot = focusedTextSnapshot(from: focusedElement) else {
            return AppSelectionSnapshot(
                appName: frontmostApp.localizedName,
                bundleIdentifier: frontmostApp.bundleIdentifier,
                windowTitle: focusedWindowTitle(from: focusedWindow) ?? frontmostApp.localizedName,
                selectedText: nil,
                deliveryTarget: nil
            )
        }
        let windowTitle = focusedWindowTitle(from: focusedWindow) ?? frontmostApp.localizedName
        return AppSelectionSnapshot(
            appName: frontmostApp.localizedName,
            bundleIdentifier: frontmostApp.bundleIdentifier,
            windowTitle: windowTitle,
            selectedText: textSnapshot.selectedText,
            deliveryTarget: deliveryTarget(
                for: frontmostApp,
                windowTitle: windowTitle,
                focusedElement: focusedElement,
                focusedWindow: focusedWindow,
                selectionState: textSnapshot.state
            )
        )
    }

    func collectDeliveryTarget() -> DeliveryTarget? {
        guard let frontmostApp = NSWorkspace.shared.frontmostApplication else { return nil }
        let appElement = AXUIElementCreateApplication(frontmostApp.processIdentifier)
        guard let focusedElement = accessibilityElement(
            from: appElement,
            attribute: kAXFocusedUIElementAttribute as CFString
        ), let focusedWindow = accessibilityElement(
            from: appElement,
            attribute: kAXFocusedWindowAttribute as CFString
        ), let textSnapshot = focusedTextSnapshot(from: focusedElement) else { return nil }
        return deliveryTarget(
            for: frontmostApp,
            windowTitle: focusedWindowTitle(from: focusedWindow),
            focusedElement: focusedElement,
            focusedWindow: focusedWindow,
            selectionState: textSnapshot.state
        )
    }

    func revalidatedDeliveryTarget(matching expected: DeliveryTarget?) -> DeliveryTarget? {
        guard let expected,
              let frontmostApp = NSWorkspace.shared.frontmostApplication,
              frontmostApp.processIdentifier == expected.processIdentifier else {
            return nil
        }
        let expectedElements = retainedDeliveryElements(for: expected.focusIdentity)
        let appElement = AXUIElementCreateApplication(frontmostApp.processIdentifier)
        guard let expectedElements,
              let currentElement = accessibilityElement(
                from: appElement,
                attribute: kAXFocusedUIElementAttribute as CFString
              ),
              let currentWindow = accessibilityElement(
                from: appElement,
                attribute: kAXFocusedWindowAttribute as CFString
              ),
              CFEqual(expectedElements.focusedElement, currentElement),
              CFEqual(expectedElements.focusedWindow, currentWindow),
              let textSnapshot = focusedTextSnapshot(from: currentElement) else {
            return nil
        }
        return deliveryTarget(
            for: frontmostApp,
            windowTitle: focusedWindowTitle(from: currentWindow),
            focusedElement: currentElement,
            focusedWindow: currentWindow,
            selectionState: textSnapshot.state,
            focusIdentity: expected.focusIdentity,
            retainIdentity: false
        )
    }

    func insertTextAtSelection(
        _ text: String,
        matching expected: DeliveryTarget?
    ) -> TargetedTextInsertionOutcome {
        guard let expected,
              expected.focusedElement.role == kAXTextFieldRole as String,
              expected.focusedElement.subrole != kAXSecureTextFieldSubrole as String,
              let current = revalidatedDeliveryTarget(matching: expected),
              DeliveryPolicy.decision(expected: expected, current: current) == .deliver,
              let focusedElement = retainedDeliveryElements(for: expected.focusIdentity)?.focusedElement else {
            return .unsupported
        }
        guard let originalSnapshot = focusedTextSnapshot(from: focusedElement),
              originalSnapshot.state == expected.focusedElement.selectionState,
              let mutation = TargetedTextMutation.replacingSelection(
                in: originalSnapshot.value,
                selectedRange: NSRange(
                    location: originalSnapshot.range.location,
                    length: originalSnapshot.range.length
                ),
                with: text
              ) else {
            return .unsupported
        }
        var valueIsSettable = DarwinBoolean(false)
        var rangeIsSettable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(
            focusedElement,
            kAXValueAttribute as CFString,
            &valueIsSettable
        ) == .success,
        valueIsSettable.boolValue,
        AXUIElementIsAttributeSettable(
            focusedElement,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeIsSettable
        ) == .success,
        rangeIsSettable.boolValue,
        let currentSnapshot = focusedTextSnapshot(from: focusedElement),
        currentSnapshot.value == originalSnapshot.value,
        currentSnapshot.state == originalSnapshot.state else {
            return .unsupported
        }
        guard AXUIElementSetAttributeValue(
            focusedElement,
            kAXValueAttribute as CFString,
            mutation.value as CFTypeRef
        ) == .success else {
            return .unsupported
        }
        var cursorRange = CFRange(location: mutation.cursorLocation, length: 0)
        guard let cursorValue = AXValueCreate(.cfRange, &cursorRange) else {
            return .insertedCursorRestoreFailed
        }
        guard AXUIElementSetAttributeValue(
            focusedElement,
            kAXSelectedTextRangeAttribute as CFString,
            cursorValue
        ) == .success else {
            return .insertedCursorRestoreFailed
        }
        return .inserted
    }

    func performConfirmAction(matching expected: DeliveryTarget?) -> Bool {
        guard let expected,
              let current = revalidatedDeliveryTarget(matching: expected),
              DeliveryPolicy.decision(expected: expected, current: current) == .deliver,
              let focusedElement = retainedDeliveryElements(for: expected.focusIdentity)?.focusedElement else {
            return false
        }
        return AXUIElementPerformAction(
            focusedElement,
            kAXConfirmAction as CFString
        ) == .success
    }

    func releaseDeliveryTarget(_ target: DeliveryTarget?) {
        guard let target else { return }
        deliveryIdentityLock.lock()
        deliveryElements.removeValue(forKey: target.focusIdentity)
        deliveryIdentityOrder.removeAll { $0 == target.focusIdentity }
        deliveryIdentityLock.unlock()
    }

    func collectContext() async -> AppContext {
        let selectionSnapshot = collectSelectionSnapshot()
        defer { releaseDeliveryTarget(selectionSnapshot.deliveryTarget) }
        return await collectContext(for: selectionSnapshot)
    }

    func collectContext(for selectionSnapshot: AppSelectionSnapshot) async -> AppContext {
        let contextSystemPrompt = resolveContextPrompt()

        guard let deliveryTarget = selectionSnapshot.deliveryTarget,
              let currentDeliveryTarget = revalidatedDeliveryTarget(matching: deliveryTarget),
              DeliveryPolicy.decision(
                expected: deliveryTarget,
                current: currentDeliveryTarget
              ) == .deliver,
              let retainedElements = retainedDeliveryElements(for: deliveryTarget.focusIdentity) else {
            return AppContext(
                appName: selectionSnapshot.appName,
                bundleIdentifier: selectionSnapshot.bundleIdentifier,
                windowTitle: selectionSnapshot.windowTitle,
                selectedText: nil,
                currentActivity: "App context capture was skipped because the focused destination changed.",
                contextSystemPrompt: contextSystemPrompt,
                contextPrompt: nil,
                screenshotDataURL: nil,
                screenshotMimeType: nil,
                screenshotError: "Focus changed before context capture; screenshot and selected text were not collected."
            )
        }

        let appName = selectionSnapshot.appName
        let bundleIdentifier = selectionSnapshot.bundleIdentifier
        let windowTitle = selectionSnapshot.windowTitle
        let selectedText = selectionSnapshot.selectedText.map {
            ContextTextPolicy.contextSelection($0).text
        }
        let screenshot = captureActiveWindowScreenshot(
            processIdentifier: deliveryTarget.processIdentifier,
            windowIdentifier: retainedElements.windowIdentifier,
            focusedWindow: retainedElements.focusedWindow,
            focusedWindowTitle: windowTitle
        )
        guard let postCaptureTarget = revalidatedDeliveryTarget(matching: deliveryTarget),
              DeliveryPolicy.decision(
                expected: deliveryTarget,
                current: postCaptureTarget
              ) == .deliver else {
            return AppContext(
                appName: appName,
                bundleIdentifier: bundleIdentifier,
                windowTitle: windowTitle,
                selectedText: nil,
                currentActivity: "App context capture was discarded because the focused destination changed.",
                contextSystemPrompt: contextSystemPrompt,
                contextPrompt: nil,
                screenshotDataURL: nil,
                screenshotMimeType: nil,
                screenshotError: "Focus changed during context capture; captured data was discarded."
            )
        }
        let currentActivity: String
        let contextPrompt: String?
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let result = await inferActivityWithLLM(
                appName: appName,
                bundleIdentifier: bundleIdentifier,
                windowTitle: windowTitle,
                selectedText: selectedText,
                screenshotDataURL: screenshot.dataURL,
                contextSystemPrompt: contextSystemPrompt
            ) {
                currentActivity = result.activity
                contextPrompt = result.prompt
            } else {
                currentActivity = fallbackCurrentActivity(
                    appName: appName,
                    bundleIdentifier: bundleIdentifier,
                    selectedText: selectedText,
                    windowTitle: windowTitle,
                    screenshotAvailable: screenshot.dataURL != nil
                )
                contextPrompt = nil
            }
        } else {
            currentActivity = fallbackCurrentActivity(
                appName: appName,
                bundleIdentifier: bundleIdentifier,
                selectedText: selectedText,
                windowTitle: windowTitle,
                screenshotAvailable: screenshot.dataURL != nil
            )
            contextPrompt = nil
        }

        return AppContext(
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle,
            selectedText: selectedText,
            currentActivity: currentActivity,
            contextSystemPrompt: contextSystemPrompt,
            contextPrompt: contextPrompt,
            screenshotDataURL: screenshot.dataURL,
            screenshotMimeType: screenshot.mimeType,
            screenshotError: screenshot.error
        )
    }

    private func inferActivityWithLLM(
        appName: String?,
        bundleIdentifier: String?,
        windowTitle: String?,
        selectedText: String?,
        screenshotDataURL: String?,
        contextSystemPrompt: String
    ) async -> (activity: String, prompt: String)? {
        let attempts: [(model: String, screenshotDataURL: String?)] =
            if let screenshotDataURL {
                [
                    (contextModel, screenshotDataURL),
                    (contextModel, nil)
                ]
            } else {
                [
                    (contextModel, nil)
                ]
            }

        for attempt in attempts {
            if let inferred = await inferActivityWithLLM(
                appName: appName,
                bundleIdentifier: bundleIdentifier,
                windowTitle: windowTitle,
                selectedText: selectedText,
                screenshotDataURL: attempt.screenshotDataURL,
                contextSystemPrompt: contextSystemPrompt,
                model: attempt.model
            ) {
                return inferred
            }
        }

        return nil
    }

    private func inferActivityWithLLM(
        appName: String?,
        bundleIdentifier: String?,
        windowTitle: String?,
        selectedText: String?,
        screenshotDataURL: String?,
        contextSystemPrompt: String,
        model: String
    ) async -> (activity: String, prompt: String)? {
        do {
            guard let endpoint else { return nil }
            var request = URLRequest(url: endpoint.restURL(appending: ["chat", "completions"]))
            request.httpMethod = "POST"
            request.timeoutInterval = contextRequestTimeoutSeconds
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let metadata = """
App: \(appName ?? "Unknown")
Bundle ID: \(bundleIdentifier ?? "Unknown")
Window: \(windowTitle ?? "Unknown")
Selected text: \(selectedText ?? "None")
"""

            let textOnlyPrompt = "Analyze the context and infer the user's current activity in exactly two sentences.\n\n\(metadata)"
            var userMessageDescription: String
            var userMessage: Any = textOnlyPrompt

            if let screenshotDataURL {
                userMessageDescription = "[screenshot attached]\nAnalyze the screenshot plus metadata to infer current activity.\n\(metadata)"
                userMessage = [
                    [
                        "type": "text",
                        "text": "Analyze the screenshot plus metadata to infer current activity."
                    ],
                    [
                        "type": "text",
                        "text": metadata
                    ],
                    [
                        "type": "image_url",
                        "image_url": ["url": screenshotDataURL]
                    ]
                ]
            } else {
                userMessageDescription = textOnlyPrompt
            }

            let fullPrompt = "Model: \(model)\n\n[System]\n\(contextSystemPrompt)\n[User]\n\(userMessageDescription)"

            let payload: [String: Any] = [
                "model": model,
                "temperature": 0.2,
                "messages": [
                    ["role": "system", "content": contextSystemPrompt],
                    ["role": "user", "content": userMessage]
                ]
            ]

            request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])
            let (data, response) = try await LLMAPITransport.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return nil
            }
            guard httpResponse.statusCode == 200 else {
                return nil
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let firstChoice = choices.first,
                  let message = firstChoice["message"] as? [String: Any],
                  let content = message["content"] as? String else {
                return nil
            }

            guard let activity = Self.activitySummary(from: content, model: model) else { return nil }
            return (activity: activity, prompt: fullPrompt)
        } catch {
            return nil
        }
    }

    static func activitySummary(from rawContent: String, model: String) -> String? {
        var content = rawContent
        if ModelConfiguration.config(for: model).shouldStripThinkTags {
            content = ModelConfiguration.stripThinkTags(content)
        }

        let cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return normalizedActivitySummary(cleaned)
    }

    private static func normalizedActivitySummary(_ value: String) -> String {
        let sentences = value
            .split(whereSeparator: { $0 == "." || $0 == "。" || $0 == "!" || $0 == "?" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if sentences.count <= 2 {
            return value
        }

        let firstTwo = sentences.prefix(2)
        return firstTwo.joined(separator: ". ") + "."
    }

    private func fallbackCurrentActivity(
        appName: String?,
        bundleIdentifier: String?,
        selectedText: String?,
        windowTitle: String?,
        screenshotAvailable: Bool
    ) -> String {
        let activeApp = appName ?? "the active application"
        if screenshotAvailable {
            return "Could not reliably infer a two-sentence summary for \(activeApp) from the screenshot and metadata."
        }
        return "Could not reliably infer a two-sentence summary for \(activeApp) from the visible metadata."
    }

    private func focusedWindowTitle(from focusedWindow: AXUIElement) -> String? {
        if let windowTitle = accessibilityString(
            from: focusedWindow,
            attribute: kAXTitleAttribute as CFString
        ) {
            return trimmedText(windowTitle)
        }

        return nil
    }

    private func deliveryTarget(
        for app: NSRunningApplication,
        windowTitle: String?,
        focusedElement: AXUIElement,
        focusedWindow: AXUIElement,
        selectionState: DeliveryFocusedElement.SelectionState,
        focusIdentity suppliedFocusIdentity: UUID? = nil,
        retainIdentity: Bool = true
    ) -> DeliveryTarget? {
        guard let bundleIdentifier = trimmedText(app.bundleIdentifier),
              let windowTitle = trimmedText(windowTitle),
              let role = accessibilityString(
                from: focusedElement,
                attribute: kAXRoleAttribute as CFString
              ) else {
            return nil
        }
        let subrole = accessibilityString(
            from: focusedElement,
            attribute: kAXSubroleAttribute as CFString
        )

        let identifier = accessibilityString(
            from: focusedElement,
            attribute: kAXIdentifierAttribute as CFString
        )
        let frame: DeliveryFocusedElement.Frame?
        if let point = accessibilityPoint(
            from: focusedElement,
            attribute: kAXPositionAttribute as CFString
        ), let size = accessibilitySize(
            from: focusedElement,
            attribute: kAXSizeAttribute as CFString
        ) {
            frame = .init(
                x: point.x,
                y: point.y,
                width: size.width,
                height: size.height
            )
        } else {
            frame = nil
        }
        guard identifier != nil || frame != nil else { return nil }

        let focusIdentity = suppliedFocusIdentity ?? UUID()
        if retainIdentity {
            retainDeliveryElements(
                focusedElement: focusedElement,
                focusedWindow: focusedWindow,
                windowIdentifier: matchingWindowIdentifier(
                    processIdentifier: app.processIdentifier,
                    focusedWindow: focusedWindow,
                    focusedWindowTitle: windowTitle
                ),
                identity: focusIdentity
            )
        }

        return DeliveryTarget(
            focusIdentity: focusIdentity,
            processIdentifier: app.processIdentifier,
            bundleIdentifier: bundleIdentifier,
            windowTitle: windowTitle,
            focusedElement: DeliveryFocusedElement(
                role: role,
                subrole: subrole,
                identifier: identifier,
                frame: frame,
                selectionState: selectionState
            )
        )
    }

    private func retainDeliveryElements(
        focusedElement: AXUIElement,
        focusedWindow: AXUIElement,
        windowIdentifier: CGWindowID?,
        identity: UUID
    ) {
        deliveryIdentityLock.lock()
        deliveryElements[identity] = RetainedDeliveryElements(
            focusedElement: focusedElement,
            focusedWindow: focusedWindow,
            windowIdentifier: windowIdentifier
        )
        deliveryIdentityOrder.append(identity)
        while deliveryIdentityOrder.count > maximumRetainedDeliveryIdentities {
            let expiredIdentity = deliveryIdentityOrder.removeFirst()
            deliveryElements.removeValue(forKey: expiredIdentity)
        }
        deliveryIdentityLock.unlock()
    }

    private func retainedDeliveryElements(for identity: UUID) -> RetainedDeliveryElements? {
        deliveryIdentityLock.lock()
        let elements = deliveryElements[identity]
        deliveryIdentityLock.unlock()
        return elements
    }

    private func accessibilityElement(from element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success,
              let rawValue = value,
              CFGetTypeID(rawValue) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(rawValue, to: AXUIElement.self)
    }

    private func accessibilityString(from element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success, let stringValue = value as? String else { return nil }
        return trimmedText(stringValue)
    }

    private func accessibilityRawValueString(from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            element,
            kAXValueAttribute as CFString,
            &value
        )
        guard result == .success, let stringValue = value as? String else { return nil }
        return stringValue
    }

    private func focusedTextSnapshot(from element: AXUIElement) -> FocusedTextSnapshot? {
        guard let value = accessibilityRawValueString(from: element),
              value.utf8.count <= 1_000_000,
              let range = accessibilityRange(
                from: element,
                attribute: kAXSelectedTextRangeAttribute as CFString
              ),
              range.location >= 0,
              range.length >= 0,
              range.location <= (value as NSString).length,
              range.length <= (value as NSString).length - range.location else {
            return nil
        }
        let selectedText: String?
        if range.length > 0 {
            selectedText = (value as NSString).substring(
                with: NSRange(location: range.location, length: range.length)
            )
        } else {
            selectedText = nil
        }
        let digest = SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return FocusedTextSnapshot(
            value: value,
            range: range,
            selectedText: selectedText,
            state: .init(
                location: range.location,
                length: range.length,
                valueDigest: digest
            )
        )
    }

    private func accessibilityRange(from element: AXUIElement, attribute: CFString) -> CFRange? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success,
              let rawValue = value,
              CFGetTypeID(rawValue) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = unsafeBitCast(rawValue, to: AXValue.self)
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return range
    }

    private func accessibilityPoint(from element: AXUIElement, attribute: CFString) -> CGPoint? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success,
              let rawValue = value,
              CFGetTypeID(rawValue) == AXValueGetTypeID() else {
            return nil
        }

        let axValue = unsafeBitCast(rawValue, to: AXValue.self)
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func accessibilitySize(from element: AXUIElement, attribute: CFString) -> CGSize? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success,
              let rawValue = value,
              CFGetTypeID(rawValue) == AXValueGetTypeID() else {
            return nil
        }

        let axValue = unsafeBitCast(rawValue, to: AXValue.self)
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }

    private func captureActiveWindowScreenshot(
        processIdentifier: pid_t,
        windowIdentifier: CGWindowID?,
        focusedWindow: AXUIElement,
        focusedWindowTitle: String?
    ) -> (dataURL: String?, mimeType: String?, error: String?) {
        if !CGPreflightScreenCaptureAccess() {
            return (
                nil,
                nil,
                "Screen recording permission not granted. Enable in System Settings > Privacy & Security > Screen Recording."
            )
        }

        guard let windowIdentifier,
              matchingWindowIdentifier(
                processIdentifier: processIdentifier,
                focusedWindow: focusedWindow,
                focusedWindowTitle: focusedWindowTitle
              ) == windowIdentifier else {
            return (
                nil,
                nil,
                "The activation-time window could not be revalidated; broader screen capture is disabled."
            )
        }
        if let dataURL = captureWindowImage(
            windowID: windowIdentifier,
            fileType: .jpeg,
            mimeType: "image/jpeg",
            compression: screenshotCompressionPrimary,
            maxDimension: screenshotMaxDimension
        ) {
            return (dataURL, "image/jpeg", nil)
        }

        return (
            nil,
            nil,
            "Could not capture the active application window; broader screen capture is disabled."
        )
    }

    private func matchingWindowIdentifier(
        processIdentifier: pid_t,
        focusedWindow: AXUIElement,
        focusedWindowTitle: String?
    ) -> CGWindowID? {
        guard let focusedBounds = windowBounds(from: focusedWindow),
              !focusedBounds.isNull,
              let windows = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
              ) as? [[String: Any]] else {
            return nil
        }
        let matches: [(CGWindowID, CGFloat)] = windows.compactMap { windowInfo in
            guard let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? Int,
                  ownerPID == processIdentifier,
                  let isOnScreen = windowInfo[kCGWindowIsOnscreen as String] as? Bool,
                  isOnScreen,
                  (windowInfo[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let windowID = windowInfo[kCGWindowNumber as String] as? Int,
                  let candidateBounds = boundsRect(windowInfo[kCGWindowBounds as String]) else {
                return nil
            }
            let overlap = intersectionOverUnion(candidateBounds, focusedBounds)
            guard overlap >= 0.98 else { return nil }
            if let focusedWindowTitle {
                guard let candidateName = trimmedText(
                    windowInfo[kCGWindowName as String] as? String
                ), candidateName.caseInsensitiveCompare(focusedWindowTitle) == .orderedSame else {
                    return nil
                }
            }
            return (CGWindowID(windowID), overlap)
        }
        .sorted { $0.1 > $1.1 }

        guard let best = matches.first else { return nil }
        if matches.count > 1, best.1 - matches[1].1 < 0.02 {
            return nil
        }
        return best.0
    }

    private func intersectionOverUnion(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = (lhs.width * lhs.height) + (rhs.width * rhs.height) - intersectionArea
        guard unionArea > 0 else { return 0 }
        return intersectionArea / unionArea
    }

    private func captureWindowImage(
        windowID: CGWindowID,
        fileType: NSBitmapImageRep.FileType,
        mimeType: String,
        compression: Double? = nil,
        maxDimension: CGFloat? = nil
    ) -> String? {
        guard let image = CGWindowListCreateImage(
            .null,
            .optionIncludingWindow,
            windowID,
            [.bestResolution]
        ) else {
            return nil
        }

        if let dataURL = convertImageToDataURL(
            image,
            mimeType: mimeType,
            fileType: fileType,
            compression: compression,
            maxDimension: maxDimension
        ) {
            return dataURL
        }

        return nil
    }

    private func boundsValue(_ value: Any?) -> CGSize? {
        guard let bounds = value as? [String: Any],
              let width = bounds["Width"] as? CGFloat,
              let height = bounds["Height"] as? CGFloat else {
            return nil
        }

        return CGSize(width: width, height: height)
    }

    private func boundsRect(_ value: Any?) -> CGRect? {
        guard let bounds = value as? [String: Any],
              let x = bounds["X"] as? CGFloat,
              let y = bounds["Y"] as? CGFloat,
              let width = bounds["Width"] as? CGFloat,
              let height = bounds["Height"] as? CGFloat else {
            return nil
        }

        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func windowBounds(from focusedWindow: AXUIElement) -> CGRect? {
        guard let point = accessibilityPoint(from: focusedWindow, attribute: kAXPositionAttribute as CFString),
              let size = accessibilitySize(from: focusedWindow, attribute: kAXSizeAttribute as CFString) else {
            return nil
        }

        return CGRect(origin: point, size: size)
    }

    private func convertImageToDataURL(
        _ image: CGImage,
        mimeType: String,
        fileType: NSBitmapImageRep.FileType,
        compression: Double?,
        maxDimension: CGFloat?
    ) -> String? {
        let compressionSteps: [Double] = if let compression {
            [compression, compression * 0.5, compression * 0.25]
        } else {
            [1.0]
        }
        let dimensionSteps: [CGFloat?] = if let maxDimension {
            [maxDimension, maxDimension * 0.75, maxDimension * 0.5]
        } else {
            [nil]
        }

        for dim in dimensionSteps {
            let imageToEncode = dim.flatMap { resizedImage(for: image, maxDimension: $0) } ?? image
            let rep = NSBitmapImageRep(cgImage: imageToEncode)

            for comp in compressionSteps {
                guard let imageData = rep.representation(
                    using: fileType,
                    properties: [.compressionFactor: comp]
                ) else { continue }

                let base64 = imageData.base64EncodedString()
                if base64.count <= maxScreenshotDataURILength {
                    return "data:\(mimeType);base64,\(base64)"
                }
            }
        }

        return nil
    }

    private func resizedImage(for image: CGImage, maxDimension: CGFloat) -> CGImage? {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)

        guard width > maxDimension || height > maxDimension else {
            return image
        }

        let scale = min(maxDimension / width, maxDimension / height, 1.0)
        let targetSize = CGSize(width: width * scale, height: height * scale)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: Int(targetSize.width),
            height: Int(targetSize.height),
            bitsPerComponent: image.bitsPerComponent,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: image.bitmapInfo.rawValue
        ) else {
            return nil
        }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: targetSize))
        return context.makeImage()
    }

    private func trimmedText(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return trimmed.isEmpty ? nil : trimmed
    }
}
