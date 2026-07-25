import Foundation

enum SetupWindowLifecyclePolicy {
    enum CloseAction: Equatable, Sendable {
        case none
        case leaveIncomplete
        case restoreCompletedState
    }

    static func closeAction(
        wasCompletedBeforePresentation: Bool,
        isCompletedNow: Bool
    ) -> CloseAction {
        guard !isCompletedNow else { return .none }
        return wasCompletedBeforePresentation
            ? .restoreCompletedState
            : .leaveIncomplete
    }

    static func shouldOpenOnReopen(
        hasCompletedSetup: Bool,
        hasVisibleWindows: Bool
    ) -> Bool {
        !hasCompletedSetup && !hasVisibleWindows
    }
}
