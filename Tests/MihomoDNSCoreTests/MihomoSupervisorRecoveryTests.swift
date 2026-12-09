import Darwin
import Foundation
import XCTest
@testable import MihomoDNSCore

/// Drives a real `MihomoSupervisor` against a stand-in kernel: a shell script
/// that records each launch and, depending on marker files in its data
/// directory, ignores SIGTERM or exits at once.
final class MihomoSupervisorRecoveryTests: XCTestCase {
    private var directory: URL!

    private var serviceLogPath: String { directory.appendingPathComponent("service.log").path }
    private var launchesPath: String { directory.appendingPathComponent("launches").path }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mihomo-supervisor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // As root the default service log is the installed daemon's own log.
        ServiceLog.configure(
            logPath: serviceLogPath,
            crashLogPath: directory.appendingPathComponent("crash.log").path
        )
        let script = """
        #!/bin/sh
        # Stand-in kernel. The supervisor passes: -d <data directory> -f <config>.
        dir="$2"
        echo "$$" >> "$dir/launches"
        if [ -e "$dir/crash" ]; then exit 1; fi
        if [ -e "$dir/ignore-term" ]; then trap '' TERM; fi
        while :; do sleep 0.05; done
        """
        let binary = directory.appendingPathComponent("mihomo")
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try Data("mixed-port: 7890\n".utf8).write(to: directory.appendingPathComponent("config.yaml"))
    }

    override func tearDownWithError() throws {
        ServiceLog.flush()
        ServiceLog.configure(
            logPath: "/Library/Logs/Mihomo App/mihomo-daemon.log",
            crashLogPath: "/Library/Logs/Mihomo App/mihomo-daemon-crash.log"
        )
        try? FileManager.default.removeItem(at: directory)
    }

    /// The m4mini incident, 2026-12-09: under a load average of 90–335 the
    /// observer's recovery sent SIGTERM, the kernel did not exit within the
    /// grace window, and the protective stop that followed killed it with
    /// SIGKILL. That stop used to be `stop()`, so nothing started the kernel
    /// again. It must come back by itself.
    func testProtectiveStopAfterAnIgnoredRecoveryRestartsTheRuntime() throws {
        try setMarker("ignore-term")
        let supervisor = makeSupervisor()
        try supervisor.start()
        defer { supervisor.stop() }
        let first = try XCTUnwrap(waitForLaunches(1).first)
        XCTAssertEqual(supervisor.runningChildPID, first)

        // The observer's recovery: SIGTERM, which the starved kernel ignores.
        supervisor.requestRecovery()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertEqual(supervisor.runningChildPID, first, "the child does not exit in time")
        XCTAssertEqual(launches().count, 1)

        // The grace window expired: the observer has restored system DNS and
        // stops the runtime protectively.
        supervisor.protectiveStop()
        XCTAssertNotEqual(kill(first, 0), 0, "the protective stop killed the child")
        XCTAssertNotEqual(supervisor.runningChildPID, first)

        // ... and the runtime comes back later without anyone restarting it.
        let relaunched = waitUntil(timeout: 5) {
            self.launches().count == 2 && supervisor.runningChildPID == self.launches().last
        }
        XCTAssertTrue(relaunched, "the supervisor starts a fresh child after a protective stop")
        let second = try XCTUnwrap(launches().last)
        XCTAssertNotEqual(second, first)

        let log = serviceLog()
        XCTAssertTrue(log.contains("event=mihomo_recovery_requested action=restart pid=\(first)"))
        XCTAssertTrue(log.contains("event=mihomo_protective_stop pid=\(first) result=killed"))
        XCTAssertTrue(log.contains(
            "event=mihomo_exited pid=\(first) reason=signal status=\(SIGKILL)"
        ))
        XCTAssertTrue(log.contains("restart=true cause=protective_stop"))
        XCTAssertTrue(log.contains("event=mihomo_started pid=\(second)"))
    }

    /// An explicit stop (agent shutdown, the first half of a profile reload)
    /// ends supervision. The observer's recovery and protective stop must not
    /// bring the child back.
    func testExplicitStopStaysStopped() throws {
        let supervisor = makeSupervisor()
        try supervisor.start()
        let first = try XCTUnwrap(waitForLaunches(1).first)

        supervisor.stop()
        XCTAssertNil(supervisor.runningChildPID)
        XCTAssertNotEqual(kill(first, 0), 0)

        supervisor.requestRecovery()
        supervisor.protectiveStop()
        XCTAssertFalse(supervisor.isRestartPending)
        // Well past the restart delay and the circuit delay.
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(launches(), [first])
        XCTAssertNil(supervisor.runningChildPID)
    }

    /// A restart a protective stop already scheduled is cancelled by a later
    /// explicit stop; it must not fire after it.
    func testExplicitStopCancelsARestartScheduledByAProtectiveStop() throws {
        let supervisor = makeSupervisor(baseDelayMilliseconds: 400)
        try supervisor.start()
        let first = try XCTUnwrap(waitForLaunches(1).first)

        supervisor.protectiveStop()
        XCTAssertNotEqual(kill(first, 0), 0)
        XCTAssertTrue(supervisor.isRestartPending)

        supervisor.stop()
        XCTAssertFalse(supervisor.isRestartPending)
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(launches(), [first])
        XCTAssertNil(supervisor.runningChildPID)
    }

    /// After start() following an explicit stop, supervision is armed again.
    func testStartAfterExplicitStopRearmsSupervision() throws {
        let supervisor = makeSupervisor()
        try supervisor.start()
        _ = waitForLaunches(1)
        supervisor.stop()
        try supervisor.start()
        defer { supervisor.stop() }
        let second = try XCTUnwrap(waitForLaunches(2).last)

        supervisor.protectiveStop()
        XCTAssertTrue(waitUntil(timeout: 5) {
            self.launches().count == 3 && supervisor.runningChildPID == self.launches().last
        })
        XCTAssertNotEqual(launches().last, second)
    }

    /// An open circuit used to end supervision for good. It now holds the
    /// restart storm off and retries half-open after the circuit delay.
    func testOpenCircuitRetriesHalfOpenUntilTheRuntimeRuns() throws {
        try setMarker("crash")
        let supervisor = makeSupervisor(baseDelayMilliseconds: 20, circuitRetryMilliseconds: 600)
        try supervisor.start()
        defer { supervisor.stop() }

        XCTAssertEqual(waitForLaunches(3).count, 3, "three short-lived failures open the circuit")
        XCTAssertTrue(waitUntil(timeout: 2) {
            self.serviceLog().contains("event=mihomo_circuit_open failures=3 retry_ms=600")
        })
        // While the circuit is open nothing launches.
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(launches().count, 3)
        XCTAssertNil(supervisor.runningChildPID)
        XCTAssertTrue(supervisor.isRestartPending)

        // The fault clears; the half-open attempt brings the runtime back.
        try FileManager.default.removeItem(at: directory.appendingPathComponent("crash"))
        XCTAssertTrue(waitUntil(timeout: 5) {
            self.launches().count == 4 && supervisor.runningChildPID == self.launches().last
        })
        XCTAssertTrue(serviceLog().contains("event=mihomo_circuit_half_open failures=3"))
    }

    // MARK: - Policies

    func testCircuitRetryDelayDoublesPerFailedHalfOpenAttemptAndStableRuntimeClosesIt() {
        var policy = RestartBackoffPolicy(
            baseDelayMilliseconds: 100,
            maximumDelayMilliseconds: 250,
            maximumFailures: 2,
            stableRuntimeMilliseconds: 1_000,
            circuitRetryBaseDelayMilliseconds: 1_000,
            circuitRetryMaximumDelayMilliseconds: 3_000
        )
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .retry(delayMilliseconds: 100, failures: 1))
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .open(failures: 2))
        XCTAssertEqual(policy.circuitRetryDelayMilliseconds, 1_000)
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .open(failures: 3))
        XCTAssertEqual(policy.circuitRetryDelayMilliseconds, 2_000)
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .open(failures: 4))
        XCTAssertEqual(policy.circuitRetryDelayMilliseconds, 3_000)
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 1_000), .retry(delayMilliseconds: 100, failures: 1))
    }

    func testDefaultCircuitRetryStartsAtOneMinuteAndCapsAtFive() {
        var policy = RestartBackoffPolicy()
        for _ in 0 ..< 5 { _ = policy.recordFailure(runtimeMilliseconds: 0) }
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .open(failures: 6))
        XCTAssertEqual(policy.circuitRetryDelayMilliseconds, 60_000)
        for _ in 0 ..< 30 { _ = policy.recordFailure(runtimeMilliseconds: 0) }
        XCTAssertEqual(policy.circuitRetryDelayMilliseconds, 300_000)
    }

    /// Rollback restores system DNS, so the network is no longer owned. The
    /// observer used to stop caring about the runtime at that point; it now
    /// keeps recovering, at a growing interval, until the runtime is ready.
    func testRuntimeRecoveryKeepsRecoveringAfterRollbackUntilReady() {
        var policy = RuntimeRecoveryPolicy(
            graceSeconds: 8,
            requiredFailures: 1,
            minimumRestartIntervalSeconds: 60,
            maximumRestartIntervalSeconds: 150
        )
        let second: UInt64 = 1_000_000_000
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 0), .start)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 8 * second), .failed)
        XCTAssertTrue(policy.restorePending)

        // System DNS is back on the physical resolvers.
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 10 * second), .cooldown)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 60 * second), .start)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 68 * second), .failed)
        // The interval doubled to 120 seconds.
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 179 * second), .cooldown)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 180 * second), .start)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 188 * second), .failed)
        // 240 seconds is capped at 150.
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 329 * second), .cooldown)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 330 * second), .start)

        // The replacement child becomes ready.
        XCTAssertEqual(policy.decide(runtimeReady: true, networkOwned: false, nowNanoseconds: 332 * second), .recovered)
        XCTAssertFalse(policy.restorePending)
        XCTAssertEqual(policy.failedRecoveries, 0)
        // Without ownership and without a failed recovery it stays passive.
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 400 * second), .none)
    }

    /// A rolled-back runtime that becomes ready before the next recovery is
    /// reported recovered, so the observer logs it and re-acquires DNS.
    func testRuntimeReadyAfterRollbackIsReportedRecovered() {
        var policy = RuntimeRecoveryPolicy(graceSeconds: 1, requiredFailures: 1)
        let second: UInt64 = 1_000_000_000
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 0), .start)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: second), .failed)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 2 * second), .cooldown)
        XCTAssertEqual(policy.decide(runtimeReady: true, networkOwned: false, nowNanoseconds: 3 * second), .recovered)
        XCTAssertEqual(policy.decide(runtimeReady: true, networkOwned: true, nowNanoseconds: 4 * second), .none)
    }

    // MARK: - Helpers

    private func makeSupervisor(
        baseDelayMilliseconds: Int = 50,
        circuitRetryMilliseconds: Int = 300
    ) -> MihomoSupervisor {
        let configuration = MihomoProcessConfiguration(
            binaryPath: directory.appendingPathComponent("mihomo").path,
            configDirectory: directory.path,
            configPath: directory.appendingPathComponent("config.yaml").path,
            pidPath: directory.appendingPathComponent("mihomo.pid").path,
            logPath: directory.appendingPathComponent("mihomo.log").path,
            restartDelayMilliseconds: baseDelayMilliseconds
        )
        return MihomoSupervisor(
            configuration: configuration,
            ownedTUN: nil,
            restartBackoff: RestartBackoffPolicy(
                baseDelayMilliseconds: baseDelayMilliseconds,
                maximumDelayMilliseconds: 4 * baseDelayMilliseconds,
                maximumFailures: 3,
                stableRuntimeMilliseconds: 60_000,
                circuitRetryBaseDelayMilliseconds: circuitRetryMilliseconds,
                circuitRetryMaximumDelayMilliseconds: 2 * circuitRetryMilliseconds
            ),
            terminationGraceSeconds: 0.3
        )
    }

    private func setMarker(_ name: String) throws {
        try Data().write(to: directory.appendingPathComponent(name))
    }

    private func launches() -> [Int32] {
        guard let text = try? String(contentsOfFile: launchesPath, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { Int32($0) }
    }

    private func waitForLaunches(_ count: Int, timeout: TimeInterval = 5) -> [Int32] {
        _ = waitUntil(timeout: timeout) { self.launches().count >= count }
        return launches()
    }

    private func serviceLog() -> String {
        ServiceLog.flush()
        return (try? String(contentsOfFile: serviceLogPath, encoding: .utf8)) ?? ""
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return condition()
    }
}
