import XCTest
@testable import MihomoDNSCore

/// The daemon's agent supervisor drives `SupervisedRestartState`; the agent
/// itself needs root (it inherits a utun), so its decisions are tested here.
final class SupervisedRestartStateTests: XCTestCase {
    private struct SupervisionEnded: Error {}

    private func makeState() -> SupervisedRestartState {
        SupervisedRestartState(backoff: RestartBackoffPolicy(maximumFailures: 3))
    }

    /// Drives short-lived exits until the circuit opens and returns its epoch.
    private func openCircuit(_ state: inout SupervisedRestartState) throws -> UInt64 {
        while true {
            switch state.childExited(runtimeMilliseconds: 100) {
            case let .retry(_, _, token):
                XCTAssertNotNil(state.beginScheduledRestart(token: token, childRunning: false))
            case let .openCircuit(_, epoch, _):
                return epoch
            case .stay:
                throw SupervisionEnded()
            }
        }
    }

    func testOpenCircuitKeepsSupervisionAndRetriesHalfOpenUntilTheChildRuns() throws {
        var state = makeState()
        state.start()

        guard case let .retry(firstDelay, 1, firstToken) = state.childExited(runtimeMilliseconds: 100) else {
            return XCTFail("first short-lived exit must retry")
        }
        XCTAssertEqual(firstDelay, 1_000)
        XCTAssertEqual(
            state.beginScheduledRestart(token: firstToken, childRunning: false),
            .init(halfOpen: false, failures: 1)
        )
        guard case let .retry(_, 2, secondToken) = state.childExited(runtimeMilliseconds: 100) else {
            return XCTFail("second short-lived exit must retry")
        }
        XCTAssertNotNil(state.beginScheduledRestart(token: secondToken, childRunning: false))

        // The incident shape: the circuit opens. Supervision must stay armed.
        guard case let .openCircuit(3, epoch, 60_000) = state.childExited(runtimeMilliseconds: 100) else {
            return XCTFail("third short-lived exit must open the circuit")
        }
        XCTAssertTrue(state.desiredRunning)
        XCTAssertTrue(state.circuitOpen)
        XCTAssertTrue(state.isCurrentCircuit(epoch))
        XCTAssertNil(state.pendingRestartToken, "no attempt before the safe-network restore")

        let halfOpen = try XCTUnwrap(state.circuitRestored(epoch: epoch))
        XCTAssertEqual(halfOpen.delayMilliseconds, 60_000)
        XCTAssertEqual(halfOpen.failures, 3)
        XCTAssertNil(state.circuitRestored(epoch: epoch), "one pending attempt only")
        XCTAssertEqual(
            state.beginScheduledRestart(token: halfOpen.token, childRunning: false),
            .init(halfOpen: true, failures: 3)
        )
        XCTAssertFalse(state.circuitOpen)

        // The half-open child fails again quickly: the circuit reopens with a
        // doubled delay instead of ending supervision.
        guard case let .openCircuit(4, secondEpoch, 120_000) = state.childExited(runtimeMilliseconds: 100) else {
            return XCTFail("a failed half-open attempt must reopen the circuit")
        }
        XCTAssertNotEqual(secondEpoch, epoch)
        XCTAssertFalse(state.isCurrentCircuit(epoch))
        let secondHalfOpen = try XCTUnwrap(state.circuitRestored(epoch: secondEpoch))
        XCTAssertEqual(secondHalfOpen.delayMilliseconds, 120_000)
        XCTAssertNotNil(state.beginScheduledRestart(token: secondHalfOpen.token, childRunning: false))

        // This child stays up past the stable threshold: the failure sequence
        // starts over, so its later exit is an ordinary one-second retry.
        guard case let .retry(delay, 1, _) = state.childExited(runtimeMilliseconds: 60_000) else {
            return XCTFail("a stable child closes the circuit")
        }
        XCTAssertEqual(delay, 1_000)
        XCTAssertEqual(state.consecutiveFailures, 1)
    }

    func testHalfOpenDelayCapsAtFiveMinutes() throws {
        var state = makeState()
        state.start()
        var epoch = try openCircuit(&state)
        var delays: [Int] = []
        for _ in 0..<5 {
            let plan = try XCTUnwrap(state.circuitRestored(epoch: epoch))
            delays.append(plan.delayMilliseconds)
            XCTAssertNotNil(state.beginScheduledRestart(token: plan.token, childRunning: false))
            guard case let .openCircuit(_, next, _) = state.childExited(runtimeMilliseconds: 100) else {
                return XCTFail("a failed half-open attempt must reopen the circuit")
            }
            epoch = next
        }
        XCTAssertEqual(delays, [60_000, 120_000, 240_000, 300_000, 300_000])
        XCTAssertTrue(state.desiredRunning)
    }

    func testExplicitStopCancelsAPendingHalfOpenAttempt() throws {
        var state = makeState()
        state.start()
        let epoch = try openCircuit(&state)
        let halfOpen = try XCTUnwrap(state.circuitRestored(epoch: epoch))

        state.stop()

        XCTAssertNil(state.beginScheduledRestart(token: halfOpen.token, childRunning: false))
        XCTAssertFalse(state.desiredRunning)
        XCTAssertFalse(state.circuitOpen)
        XCTAssertEqual(state.childExited(runtimeMilliseconds: 100), .stay)
        XCTAssertEqual(state.launchFailed(), .stay)
    }

    func testExplicitStopSupersedesACircuitRestoreStillInFlight() throws {
        var state = makeState()
        state.start()
        let epoch = try openCircuit(&state)

        state.stop()

        XCTAssertFalse(state.isCurrentCircuit(epoch), "the restore must not run after a stop")
        XCTAssertNil(state.circuitRestored(epoch: epoch), "nor schedule a half-open attempt")
        XCTAssertNil(state.pendingRestartToken)
    }

    func testStartAfterStopRearmsWithAFreshSequenceAndIgnoresTheOldCircuit() throws {
        var state = makeState()
        state.start()
        let epoch = try openCircuit(&state)
        state.stop()

        state.start()

        XCTAssertTrue(state.desiredRunning)
        XCTAssertFalse(state.circuitOpen)
        XCTAssertFalse(state.isCurrentCircuit(epoch))
        XCTAssertNil(state.circuitRestored(epoch: epoch))
        guard case let .retry(delay, 1, _) = state.childExited(runtimeMilliseconds: 100) else {
            return XCTFail("a re-armed supervisor retries from the first failure")
        }
        XCTAssertEqual(delay, 1_000)
    }

    func testStartDuringAnOpenCircuitSupersedesItsPendingAttempt() throws {
        var state = makeState()
        state.start()
        let epoch = try openCircuit(&state)
        let halfOpen = try XCTUnwrap(state.circuitRestored(epoch: epoch))

        state.start()  // the user starts the runtime by hand while it waits

        XCTAssertNil(state.beginScheduledRestart(token: halfOpen.token, childRunning: true))
        XCTAssertFalse(state.circuitOpen)
        XCTAssertTrue(state.desiredRunning)
    }

    func testStaleRetryTokenFromBeforeARestartIsIgnored() {
        var state = makeState()
        state.start()
        guard case let .retry(_, _, staleToken) = state.childExited(runtimeMilliseconds: 100) else {
            return XCTFail("short-lived exit must retry")
        }
        state.stop()
        state.start()
        guard case let .retry(_, _, currentToken) = state.childExited(runtimeMilliseconds: 100) else {
            return XCTFail("short-lived exit must retry")
        }

        XCTAssertNil(state.beginScheduledRestart(token: staleToken, childRunning: false))
        XCTAssertNotNil(state.beginScheduledRestart(token: currentToken, childRunning: false))
    }

    func testScheduledRestartDoesNothingWhileAChildRuns() {
        var state = makeState()
        state.start()
        guard case let .retry(_, _, token) = state.childExited(runtimeMilliseconds: 100) else {
            return XCTFail("short-lived exit must retry")
        }
        XCTAssertNil(state.beginScheduledRestart(token: token, childRunning: true))
        XCTAssertNil(state.pendingRestartToken)
    }

    func testLaunchFailuresCountTowardTheCircuit() {
        var state = makeState()
        state.start()
        guard case .retry = state.launchFailed(), case .retry = state.launchFailed() else {
            return XCTFail("launch failures below the threshold retry")
        }
        guard case let .openCircuit(3, epoch, 60_000) = state.launchFailed() else {
            return XCTFail("the third launch failure opens the circuit")
        }
        XCTAssertTrue(state.isCurrentCircuit(epoch))
        XCTAssertTrue(state.desiredRunning)
    }

    /// The daemon code that drives this state needs root, so guard its two
    /// load-bearing choices at the source level, as `AppServicePolicyTests`
    /// does for other daemon invariants: the circuit's restore must not use
    /// the explicit stop, and it must run under the daemon's mutation lock.
    func testDaemonCircuitRestoreKeepsSupervisionAndRunsUnderTheMutationLock() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let supervisor = try String(
            contentsOf: repository.appendingPathComponent("Sources/MihomoDaemon/AgentSupervisor.swift"),
            encoding: .utf8
        )
        let server = try String(
            contentsOf: repository.appendingPathComponent("Sources/MihomoDaemon/ControlServer.swift"),
            encoding: .utf8
        )
        let restoreStart = try XCTUnwrap(
            supervisor.range(of: "private func restoreSafeNetworkAfterCircuitOpen(")
        )
        let restoreEnd = try XCTUnwrap(
            supervisor.range(
                of: "private func scheduleHalfOpenLocked(",
                range: restoreStart.upperBound..<supervisor.endIndex
            )
        )
        let restore = supervisor[restoreStart.lowerBound..<restoreEnd.lowerBound]
        XCTAssertFalse(restore.contains("stopAndRestoreVerified()"))
        XCTAssertFalse(restore.contains(".stop()"))
        XCTAssertTrue(restore.contains("isCurrentCircuit(epoch)"))
        XCTAssertTrue(restore.contains("exclusive {"))
        XCTAssertTrue(restore.contains("scheduleHalfOpenLocked(epoch: epoch)"))
        XCTAssertTrue(server.contains("agent.setRecoveryExclusion { [mutationLock] recovery in"))
    }
}
