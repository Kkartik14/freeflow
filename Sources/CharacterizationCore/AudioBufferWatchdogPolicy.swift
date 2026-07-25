import Foundation

enum AudioBufferWatchdogPolicy {
    enum Decision: Equatable, Sendable {
        case healthy(newBaseline: Int)
        case waitingForInterruption
        case fail
    }

    static func evaluate(
        previousBufferCount: Int,
        currentBufferCount: Int,
        interruptionDuration: TimeInterval?,
        maximumInterruptionDuration: TimeInterval
    ) -> Decision {
        if let interruptionDuration {
            return interruptionDuration < maximumInterruptionDuration
                ? .waitingForInterruption
                : .fail
        }
        return currentBufferCount == previousBufferCount
            ? .fail
            : .healthy(newBaseline: currentBufferCount)
    }
}
