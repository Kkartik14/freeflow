import Foundation

enum ShortcutMonitoringShutdownPolicy {
    enum Effect: Equatable, Sendable {
        case cancelPendingStart
        case cancelRecording
        case cancelTranscription
        case resetShortcutSession
        case stopBackend
        case clearCallbacks
    }

    static func plan(
        pendingStart: Bool,
        isRecording: Bool,
        isTranscribing: Bool
    ) -> [Effect] {
        var effects: [Effect] = []
        if pendingStart {
            effects.append(.cancelPendingStart)
        }

        if isTranscribing {
            effects.append(.cancelTranscription)
        } else if isRecording {
            effects.append(.cancelRecording)
        } else {
            effects.append(.resetShortcutSession)
        }

        effects.append(.stopBackend)
        effects.append(.clearCallbacks)
        return effects
    }
}
