import Foundation

struct RecordingSessionID: Hashable, Sendable {
    fileprivate let rawValue: UInt64
}

struct RecordingLifecycle: Sendable {
    enum FinalDisposition: Equatable, Sendable {
        case retain
        case discard
    }

    enum Phase: Equatable, Sendable {
        case idle
        case startReserved(RecordingSessionID)
        case starting(RecordingSessionID)
        case recording(RecordingSessionID)
        case finishing(RecordingSessionID, FinalDisposition)
    }

    enum BeginStartDecision: Equatable, Sendable {
        case begin
        case ignore
    }

    enum DidStartDecision: Equatable, Sendable {
        case accept
        case stopAndDiscard
        case ignore
    }

    enum FinishDecision: Equatable, Sendable {
        case finish(FinalDisposition)
        case cancelReserved
        case upgradeToDiscard
        case none
    }

    private(set) var phase: Phase = .idle
    private var nextSessionValue: UInt64 = 1

    var activeSessionID: RecordingSessionID? {
        switch phase {
        case .idle:
            return nil
        case .startReserved(let session),
             .starting(let session),
             .recording(let session),
             .finishing(let session, _):
            return session
        }
    }

    mutating func reserveStart() -> RecordingSessionID? {
        guard phase == .idle else { return nil }
        let session = RecordingSessionID(rawValue: nextSessionValue)
        nextSessionValue &+= 1
        phase = .startReserved(session)
        return session
    }

    mutating func beginStart(_ session: RecordingSessionID) -> BeginStartDecision {
        guard phase == .startReserved(session) else { return .ignore }
        phase = .starting(session)
        return .begin
    }

    mutating func didStart(_ session: RecordingSessionID) -> DidStartDecision {
        switch phase {
        case .starting(session):
            phase = .recording(session)
            return .accept
        case .finishing(session, .discard):
            return .stopAndDiscard
        default:
            return .ignore
        }
    }

    mutating func requestStop(_ session: RecordingSessionID) -> FinishDecision {
        switch phase {
        case .startReserved(session):
            phase = .idle
            return .cancelReserved
        case .starting(session):
            phase = .finishing(session, .discard)
            return .finish(.discard)
        case .recording(session):
            phase = .finishing(session, .retain)
            return .finish(.retain)
        default:
            return .none
        }
    }

    mutating func requestCancel(_ session: RecordingSessionID) -> FinishDecision {
        switch phase {
        case .startReserved(session):
            phase = .idle
            return .cancelReserved
        case .starting(session), .recording(session):
            phase = .finishing(session, .discard)
            return .finish(.discard)
        case .finishing(session, .retain):
            phase = .finishing(session, .discard)
            return .upgradeToDiscard
        default:
            return .none
        }
    }

    mutating func failStart(_ session: RecordingSessionID) -> FinalDisposition? {
        switch phase {
        case .starting(session), .finishing(session, .discard):
            phase = .idle
            return .discard
        default:
            return nil
        }
    }

    func acceptsEvents(for session: RecordingSessionID) -> Bool {
        phase == .recording(session)
    }

    func dispositionForFinalization(_ session: RecordingSessionID) -> FinalDisposition? {
        guard case .finishing(session, let disposition) = phase else { return nil }
        return disposition
    }

    mutating func didFinalize(_ session: RecordingSessionID) -> FinalDisposition? {
        guard case .finishing(session, let disposition) = phase else { return nil }
        phase = .idle
        return disposition
    }
}
