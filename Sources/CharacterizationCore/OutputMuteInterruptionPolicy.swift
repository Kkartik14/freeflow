import Foundation

struct OutputMuteSnapshot: Equatable, Sendable {
    let deviceID: UInt32
    let wasMuted: Bool
}

enum OutputMuteInterruptionPolicy {
    enum Action: Equatable, Sendable {
        case none
        case setMuted(deviceID: UInt32, muted: Bool)
    }

    static func beginAction(for snapshot: OutputMuteSnapshot?) -> Action {
        guard let snapshot, !snapshot.wasMuted else { return .none }
        return .setMuted(deviceID: snapshot.deviceID, muted: true)
    }

    static func activeSnapshot(
        after action: Action,
        snapshot: OutputMuteSnapshot?,
        succeeded: Bool
    ) -> OutputMuteSnapshot? {
        guard let snapshot else { return nil }
        switch action {
        case .none:
            return snapshot.wasMuted ? snapshot : nil
        case .setMuted:
            return succeeded ? snapshot : nil
        }
    }

    static func restoreAction(for snapshot: OutputMuteSnapshot) -> Action {
        snapshot.wasMuted
            ? .none
            : .setMuted(deviceID: snapshot.deviceID, muted: false)
    }
}
