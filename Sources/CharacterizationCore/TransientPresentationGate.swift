import Foundation

struct TransientPresentationGate: Sendable {
    private var activeToken: UUID?

    mutating func begin() -> UUID {
        let token = UUID()
        activeToken = token
        return token
    }

    mutating func invalidate() {
        activeToken = nil
    }

    mutating func consume(_ token: UUID) -> Bool {
        guard activeToken == token else { return false }
        activeToken = nil
        return true
    }
}
