import Foundation

public enum RestartBackoffDecision: Equatable {
    case retry(delayMilliseconds: Int, failures: Int)
    case open(failures: Int)
}

public struct RestartBackoffPolicy: Equatable {
    public let baseDelayMilliseconds: Int
    public let maximumDelayMilliseconds: Int
    public let maximumFailures: Int
    public let stableRuntimeMilliseconds: Int
    /// First delay before a half-open attempt once the circuit is open.
    public let circuitRetryBaseDelayMilliseconds: Int
    /// Upper bound of the half-open delay; it doubles per failed attempt.
    public let circuitRetryMaximumDelayMilliseconds: Int
    public private(set) var consecutiveFailures = 0

    public init(
        baseDelayMilliseconds: Int = 1_000,
        maximumDelayMilliseconds: Int = 30_000,
        maximumFailures: Int = 6,
        stableRuntimeMilliseconds: Int = 60_000,
        circuitRetryBaseDelayMilliseconds: Int = 60_000,
        circuitRetryMaximumDelayMilliseconds: Int = 300_000
    ) {
        self.baseDelayMilliseconds = max(1, baseDelayMilliseconds)
        self.maximumDelayMilliseconds = max(self.baseDelayMilliseconds, maximumDelayMilliseconds)
        self.maximumFailures = max(1, maximumFailures)
        self.stableRuntimeMilliseconds = max(1, stableRuntimeMilliseconds)
        self.circuitRetryBaseDelayMilliseconds = max(1, circuitRetryBaseDelayMilliseconds)
        self.circuitRetryMaximumDelayMilliseconds = max(
            self.circuitRetryBaseDelayMilliseconds,
            circuitRetryMaximumDelayMilliseconds
        )
    }

    public mutating func recordFailure(runtimeMilliseconds: Int) -> RestartBackoffDecision {
        if runtimeMilliseconds >= stableRuntimeMilliseconds {
            consecutiveFailures = 0
        }
        consecutiveFailures += 1
        guard consecutiveFailures < maximumFailures else {
            return .open(failures: consecutiveFailures)
        }
        let exponent = min(consecutiveFailures - 1, 20)
        let multiplier = 1 << exponent
        let delay = min(maximumDelayMilliseconds, baseDelayMilliseconds * multiplier)
        return .retry(delayMilliseconds: delay, failures: consecutiveFailures)
    }

    /// The delay before the next half-open attempt of an open circuit. An open
    /// circuit stops the restart storm; it must not stop the runtime for good.
    /// Each half-open attempt that fails again before it becomes stable opens
    /// the circuit with one more failure, which doubles this delay.
    public var circuitRetryDelayMilliseconds: Int {
        let exponent = min(max(0, consecutiveFailures - maximumFailures), 20)
        let (scaled, overflow) = circuitRetryBaseDelayMilliseconds
            .multipliedReportingOverflow(by: 1 << exponent)
        return overflow
            ? circuitRetryMaximumDelayMilliseconds
            : min(circuitRetryMaximumDelayMilliseconds, scaled)
    }

    public mutating func reset() {
        consecutiveFailures = 0
    }
}
