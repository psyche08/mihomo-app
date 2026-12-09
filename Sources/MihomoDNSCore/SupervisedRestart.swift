import Foundation

/// Restart bookkeeping for a supervised child whose circuit must not end
/// supervision: the daemon's `mihomo-agent`. It holds intent, the backoff, the
/// circuit and the one pending restart. The caller owns the process, the
/// timers and the serial queue, and calls every method on that queue.
///
/// Only `stop()` ends supervision. An open circuit first has the caller bring
/// the network to its verified safe state, then waits for a half-open attempt
/// (`RestartBackoffPolicy.circuitRetryDelayMilliseconds`). A token on the one
/// pending restart, and an epoch on the open circuit, make work scheduled
/// before a later `start()` or `stop()` do nothing.
public struct SupervisedRestartState: Equatable {
    public enum ExitPlan: Equatable, Sendable {
        /// Supervision is not armed: leave the child stopped.
        case stay
        /// Relaunch after the delay, then call `beginScheduledRestart(token:childRunning:)`.
        case retry(delayMilliseconds: Int, failures: Int, token: UInt64)
        /// Bring the network to its safe state if `isCurrentCircuit(epoch)`,
        /// then call `circuitRestored(epoch:)` for the half-open attempt.
        case openCircuit(failures: Int, epoch: UInt64, retryDelayMilliseconds: Int)
    }

    public struct HalfOpenPlan: Equatable, Sendable {
        public let delayMilliseconds: Int
        public let failures: Int
        public let token: UInt64
    }

    public struct Attempt: Equatable, Sendable {
        /// The attempt closes an open circuit.
        public let halfOpen: Bool
        public let failures: Int
    }

    public private(set) var desiredRunning = false
    public private(set) var circuitOpen = false
    public private(set) var pendingRestartToken: UInt64?
    private var circuitEpoch: UInt64 = 0
    private var lastToken: UInt64 = 0
    private var backoff: RestartBackoffPolicy

    public init(backoff: RestartBackoffPolicy = RestartBackoffPolicy()) {
        self.backoff = backoff
    }

    public var consecutiveFailures: Int { backoff.consecutiveFailures }

    /// An explicit start: supervision is armed with a fresh failure sequence.
    public mutating func start() {
        desiredRunning = true
        disarmPendingRecovery()
    }

    /// An explicit stop (user stop, profile or component transaction, daemon
    /// shutdown). Cancels any pending restart and any open circuit.
    public mutating func stop() {
        desiredRunning = false
        disarmPendingRecovery()
    }

    public mutating func childExited(runtimeMilliseconds: Int) -> ExitPlan {
        guard desiredRunning else { return .stay }
        return plan(backoff.recordFailure(runtimeMilliseconds: runtimeMilliseconds))
    }

    public mutating func launchFailed() -> ExitPlan {
        guard desiredRunning else { return .stay }
        return plan(backoff.recordFailure(runtimeMilliseconds: 0))
    }

    /// Whether work begun for this circuit, such as its safe-network restore,
    /// may still act. A later start or stop, or a newer circuit, supersedes it.
    public func isCurrentCircuit(_ epoch: UInt64) -> Bool {
        desiredRunning && circuitOpen && epoch == circuitEpoch
    }

    /// The safe-network restore for the circuit has finished; schedule the
    /// half-open attempt. Returns nil when the circuit was superseded.
    public mutating func circuitRestored(epoch: UInt64) -> HalfOpenPlan? {
        guard isCurrentCircuit(epoch), pendingRestartToken == nil else { return nil }
        return HalfOpenPlan(
            delayMilliseconds: backoff.circuitRetryDelayMilliseconds,
            failures: backoff.consecutiveFailures,
            token: issueToken()
        )
    }

    /// A scheduled restart fired. Returns the attempt to launch, or nil when
    /// its token is stale, supervision ended, or a child already runs.
    public mutating func beginScheduledRestart(token: UInt64, childRunning: Bool) -> Attempt? {
        guard pendingRestartToken == token else { return nil }
        pendingRestartToken = nil
        guard desiredRunning, !childRunning else { return nil }
        let halfOpen = circuitOpen
        circuitOpen = false
        return Attempt(halfOpen: halfOpen, failures: backoff.consecutiveFailures)
    }

    private mutating func plan(_ decision: RestartBackoffDecision) -> ExitPlan {
        switch decision {
        case let .retry(delayMilliseconds, failures):
            return .retry(delayMilliseconds: delayMilliseconds, failures: failures, token: issueToken())
        case let .open(failures):
            pendingRestartToken = nil
            circuitOpen = true
            circuitEpoch &+= 1
            return .openCircuit(
                failures: failures,
                epoch: circuitEpoch,
                retryDelayMilliseconds: backoff.circuitRetryDelayMilliseconds
            )
        }
    }

    private mutating func issueToken() -> UInt64 {
        lastToken &+= 1
        pendingRestartToken = lastToken
        return lastToken
    }

    private mutating func disarmPendingRecovery() {
        circuitOpen = false
        circuitEpoch &+= 1
        pendingRestartToken = nil
        backoff.reset()
    }
}
