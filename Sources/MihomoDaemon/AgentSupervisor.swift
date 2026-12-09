import CMihomoDNSSystem
import Darwin
import Foundation
import MihomoDNSCore

final class AgentSupervisor: @unchecked Sendable {
    private static let stoppedVerificationTimeout: TimeInterval = 6
    // A long-running agent tearing down TUN and DNS under load can need more than a
    // few seconds after SIGTERM, and SIGKILL waits for an uninterruptible system call.
    private static let terminateGrace: TimeInterval = 6
    private static let killGrace: TimeInterval = 4
    private static let stoppedVerificationPollMicroseconds: useconds_t = 250_000
    private let queue = DispatchQueue(label: "dev.linsheng.mihomo.daemon.agent")
    private let agentPath: String
    private let configPath: String
    private let agentPIDPath: String
    private var process: Process?
    private var ownedTUN: DaemonOwnedTUN?
    private var startedAt: Date?
    private var expectedHealthGeneration: String?
    private var verifiedStoppedHealth: NetworkConsistencyHealth?
    /// Intent, backoff, circuit and the one pending restart. Only `stop()`
    /// ends supervision; an open circuit retries half-open.
    private var supervision = SupervisedRestartState()
    /// Runs automatic recovery the daemon did not request: an open circuit's
    /// safe-network restore and its half-open launch. See `setRecoveryExclusion`.
    private var recoveryExclusion: (() -> Void) -> Void = { $0() }

    init(
        agentPath: String = "/Library/Application Support/Mihomo App/mihomo-agent",
        configPath: String = "/Library/Application Support/Mihomo App/daemon.json"
    ) {
        self.agentPath = agentPath
        self.configPath = configPath
        agentPIDPath = URL(fileURLWithPath: configPath)
            .deletingLastPathComponent()
            .appendingPathComponent("mihomo-agent.pid")
            .path
    }

    var isRunning: Bool {
        queue.sync { process?.isRunning == true }
    }

    var managesSystemDNS: Bool {
        (try? ProxyConfiguration.load(path: configPath).manageSystemDNS) ?? true
    }

    var globalDNSFallbackConfigured: Bool {
        guard let configuration = try? ProxyConfiguration.load(path: configPath) else {
            return false
        }
        return configuration.usesGlobalDNSFallback
            && configuration.manageSystemDNS
            && configuration.expectsEnhancedTUN
    }

    var expectsEnhancedTUN: Bool {
        (try? ProxyConfiguration.load(path: configPath).expectsEnhancedTUN) ?? true
    }

    var requestsSystemProxy: Bool {
        (try? ProxyConfiguration.load(path: configPath).systemProxyEnabled) ?? false
    }

    var resumesEnhancedTUN: Bool {
        (try? ProxyConfiguration.load(path: configPath).resumesEnhancedTUN) ?? false
    }

    /// The daemon passes its mutation lock, so an open circuit's restore and
    /// half-open launch never interleave with a control request, a profile
    /// transaction or a component update. Every such request that changes the
    /// runtime starts or stops the agent first, which supersedes that work.
    /// Ordinary backoff restarts still run on the agent queue, as before.
    func setRecoveryExclusion(_ run: @escaping (() -> Void) -> Void) {
        queue.sync { recoveryExclusion = run }
    }

    func start() throws {
        try queue.sync {
            supervision.start()
            if process?.isRunning == true {
                ServiceLog.info("event=agent_start_skipped reason=already_running")
                return
            }
            try launchLocked()
        }
    }

    /// An explicit stop: ends supervision, including a pending restart or an
    /// open circuit's half-open attempt.
    @discardableResult
    func stop() -> Bool {
        queue.sync {
            supervision.stop()
            verifiedStoppedHealth = nil
            return terminateLocked()
        }
    }

    /// Ends the current child and removes the owned TUN state without changing
    /// supervision. Call on `queue`.
    private func terminateLocked() -> Bool {
        guard let process, process.isRunning else {
            let orphanStopped = stopOwnedAgentFromPIDFile()
            self.process = nil
            startedAt = nil
            expectedHealthGeneration = nil
            do { try ownedTUN?.deactivate() } catch { return false }
            ServiceLog.info("event=agent_stop_completed running=false")
            return orphanStopped
        }
        ServiceLog.info("event=agent_stop_started pid=\(process.processIdentifier)")
        process.terminate()
        let terminateDeadline = Date().addingTimeInterval(Self.terminateGrace)
        while process.isRunning, Date() < terminateDeadline {
            usleep(50_000)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            let killDeadline = Date().addingTimeInterval(Self.killGrace)
            while process.isRunning, Date() < killDeadline {
                usleep(50_000)
            }
        }
        guard !process.isRunning else {
            ServiceLog.error("event=agent_stop_completed running=true")
            return false
        }
        self.process = nil
        startedAt = nil
        expectedHealthGeneration = nil
        removeAgentPIDIfMatching(process.processIdentifier)
        do { try ownedTUN?.deactivate() } catch { return false }
        ServiceLog.info("event=agent_stop_completed running=false")
        return true
    }

    /// Stops the supervised agent, removes an orphaned managed Mihomo process,
    /// restores only a legacy root-owned system-DNS backup when one exists, and
    /// inspects live state without consulting the six-second health cache.
    func stopAndRestoreVerified() -> Bool {
        restoreVerified(stopRequested: stop())
    }

    private func restoreVerified(stopRequested initialStopRequested: Bool) -> Bool {
        var stopRequested = initialStopRequested
        guard let configuration = try? ProxyConfiguration.load(path: configPath) else {
            ServiceLog.error(
                "event=network_restore_verification result=failed blockers=configuration"
            )
            return false
        }
        if let mihomo = configuration.mihomoProcess {
            MihomoSupervisor.stopOwnedProcess(configuration: mihomo)
        }
        HealthSnapshotStore.remove(at: configuration.healthSnapshotPath)
        RuntimeReloadRequestStore.remove(at: configuration.runtimeReloadRequestPath)
        do {
            try ProxyService.restoreSystemDNS(configuration: configuration)
        } catch {
            ServiceLog.error(
                "event=network_restore_verification result=failed blockers=system_dns_restore"
            )
            return false
        }

        let deadline = Date().addingTimeInterval(Self.stoppedVerificationTimeout)
        var attempts = 0
        var lastBlockers: [String] = []
        while true {
            attempts += 1
            // A stop that timed out can still complete within this window; a single
            // slow exit must not turn a verifiable stop into a fail-closed result.
            if !stopRequested { stopRequested = confirmLateStop() }
            let observed = ProxyService.networkHealth(configuration: configuration)
            let systemDNSRestored =
                (try? ProxyService.isSystemDNSRestored(configuration: configuration)) == true
            let agentStopped = stopRequested && !isRunning
            lastBlockers = StoppedRuntimeVerification.blockers(
                agentStopped: agentStopped,
                systemDNSRestored: systemDNSRestored,
                health: observed
            )
            if lastBlockers.isEmpty {
                do {
                    if let process = configuration.mihomoProcess,
                       FileManager.default.fileExists(atPath: process.configPath) {
                        let file = URL(fileURLWithPath: process.configPath)
                        let current = try String(contentsOf: file, encoding: .utf8)
                        let portable = try MihomoConfigurator.detachingDaemonTUN(
                            current, enabled: configuration.expectsEnhancedTUN
                        )
                        if portable != current {
                            try Data(portable.utf8).write(to: file, options: .atomic)
                            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                        }
                    }
                } catch {
                    ServiceLog.error("event=network_restore_verification result=failed blockers=profile_detach")
                    return false
                }
                queue.sync { verifiedStoppedHealth = observed }
                ServiceLog.info(
                    "event=network_restore_verification result=success attempts=\(attempts)"
                )
                return true
            }
            guard Date() < deadline else { break }
            usleep(Self.stoppedVerificationPollMicroseconds)
        }
        queue.sync { verifiedStoppedHealth = nil }
        ServiceLog.error(
            "event=network_restore_verification result=failed attempts=\(attempts) " +
            "blockers=\(lastBlockers.joined(separator: ","))"
        )
        return false
    }

    /// Completes a stop that `stop()` gave up on once the agent has actually exited.
    private func confirmLateStop() -> Bool {
        queue.sync {
            if let process {
                guard !process.isRunning else { return false }
                self.process = nil
                startedAt = nil
                expectedHealthGeneration = nil
                removeAgentPIDIfMatching(process.processIdentifier)
                ServiceLog.info("event=agent_stop_completed running=false late=true")
                return true
            }
            guard let value = try? String(contentsOfFile: agentPIDPath, encoding: .utf8),
                  let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)),
                  mihomo_dns_pid_executable_matches(pid, agentPath) == 1 else {
                try? FileManager.default.removeItem(atPath: agentPIDPath)
                return true
            }
            return false
        }
    }

    func restart() throws {
        ServiceLog.info("event=agent_restart_started")
        guard stop() else {
            throw supervisorError("installed mihomo-agent did not stop")
        }
        try start()
    }

    /// Requests a child-only reload from the supervised agent and records the
    /// exact health generation that must become ready before the mutation can
    /// commit. The fixed request file is root-only; SIGUSR1 is only a wakeup.
    func restartMihomoChild() throws {
        try requestRuntimeReload(residentTransition: false)
    }

    func reconfigureResidentMihomo() throws {
        try requestRuntimeReload(residentTransition: true)
    }

    private func requestRuntimeReload(residentTransition: Bool) throws {
        try queue.sync {
            guard let process, process.isRunning else {
                throw supervisorError("mihomo-agent is not running")
            }
            let configuration = try ProxyConfiguration.load(path: configPath)
            let generation = UUID().uuidString
            try RuntimeReloadRequestStore.publish(
                RuntimeReloadRequest(generation: generation, residentTransition: residentTransition),
                to: configuration.runtimeReloadRequestPath
            )
            guard kill(process.processIdentifier, SIGUSR1) == 0 else {
                RuntimeReloadRequestStore.remove(at: configuration.runtimeReloadRequestPath)
                throw supervisorError("mihomo-agent did not accept the reload request")
            }
            expectedHealthGeneration = generation
            ServiceLog.info(
                "event=agent_reload_requested pid=\(process.processIdentifier) generation=changed"
            )
        }
    }

    /// Reads only the agent-published snapshot for the current launch/reload.
    /// Unlike `diagnosticHealth()`, this never falls back to active DNS probes,
    /// because it is called repeatedly by startup transaction validation.
    func healthSnapshotChanges() throws -> HealthSnapshotChanges? {
        HealthSnapshotChanges(path: try ProxyConfiguration.load(path: configPath).healthSnapshotPath)
    }

    func expectedHealthSnapshot() throws -> HealthSnapshot? {
        let expected = queue.sync { expectedHealthGeneration }
        guard let expected else { return nil }
        let configuration = try ProxyConfiguration.load(path: configPath)
        guard let snapshot = HealthSnapshotStore.readSnapshot(
            from: configuration.healthSnapshotPath
        ), snapshot.generation == expected else {
            return nil
        }
        return snapshot
    }

    /// Explicit status diagnostics may inspect live state when the observer has
    /// not published a fresh snapshot. Do not use this from periodic UI paths.
    func diagnosticHealth() throws -> Data {
        let configuration = try ProxyConfiguration.load(path: configPath)
        if let published = HealthSnapshotStore.read(from: configuration.healthSnapshotPath) {
            return try encodeHealth(published)
        }
        return try encodeHealth(ProxyService.networkHealth(configuration: configuration))
    }

    /// Passive UI reads consume only the observer's fresh snapshot. They never
    /// turn a stale/missing file into repeated DNS and route probes. A stopped
    /// runtime may reuse the exact result already proved by stop-and-restore;
    /// otherwise the caller receives no health rather than stale confidence.
    func passiveHealth() throws -> Data? {
        let configuration = try ProxyConfiguration.load(path: configPath)
        if let published = HealthSnapshotStore.read(from: configuration.healthSnapshotPath) {
            return try encodeHealth(published)
        }
        let stopped = queue.sync { process?.isRunning == true ? nil : verifiedStoppedHealth }
        guard let stopped else { return nil }
        return try encodeHealth(stopped)
    }

    private func encodeHealth(_ health: NetworkConsistencyHealth) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(health)
    }

    private func launchLocked() throws {
        guard FileManager.default.isExecutableFile(atPath: agentPath) else {
            throw supervisorError("installed mihomo-agent is missing")
        }
        guard stopOwnedAgentFromPIDFile() else {
            throw supervisorError("a previous mihomo-agent did not stop")
        }
        let configuration = try ProxyConfiguration.load(path: configPath)
        let generation = UUID().uuidString
        if let kernel = configuration.mihomoProcess { MihomoSupervisor.stopOwnedProcess(configuration: kernel) }
        if ownedTUN == nil { ownedTUN = try DaemonOwnedTUN() }
        try ownedTUN?.deactivate()
        try ownedTUN?.publishOwner()
        verifiedStoppedHealth = nil
        HealthSnapshotStore.remove(at: configuration.healthSnapshotPath)
        RuntimeReloadRequestStore.remove(at: configuration.runtimeReloadRequestPath)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: agentPath)
        child.arguments = [
            "--config", configPath,
            "--parent-pid", String(getpid()),
            "--runtime-generation", generation,
            "--daemon-owned-tun",
        ]
        child.standardInput = ownedTUN?.handle
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] terminated in
            self?.queue.async {
                guard let self else { return }
                guard self.process === terminated else { return }
                let runtime = self.startedAt.map {
                    max(0, Int(Date().timeIntervalSince($0) * 1_000))
                } ?? 0
                self.process = nil
                do { try self.ownedTUN?.deactivate() }
                catch {
                    // Routes may still point at the dead child: never relaunch.
                    self.supervision.stop()
                    ServiceLog.error("event=owned_tun_cleanup result=failed")
                }
                self.startedAt = nil
                self.expectedHealthGeneration = nil
                self.removeAgentPIDIfMatching(terminated.processIdentifier)
                let reason = terminated.terminationReason == .uncaughtSignal ? "signal" : "exit"
                let plan = self.supervision.childExited(runtimeMilliseconds: runtime)
                ServiceLog.error(
                    "event=agent_exited pid=\(terminated.processIdentifier) reason=\(reason) " +
                    "status=\(terminated.terminationStatus) runtime_ms=\(runtime) " +
                    "restart=\(plan != .stay)"
                )
                self.followLocked(plan)
            }
        }
        try child.run()
        process = child
        startedAt = Date()
        expectedHealthGeneration = generation
        do {
            try writeAgentPID(child.processIdentifier)
        } catch {
            child.terminate()
            let deadline = Date().addingTimeInterval(1)
            while child.isRunning, Date() < deadline { usleep(50_000) }
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            let killDeadline = Date().addingTimeInterval(1)
            while child.isRunning, Date() < killDeadline { usleep(50_000) }
            guard !child.isRunning else {
                throw supervisorError("mihomo-agent PID state failed and the child did not stop")
            }
            process = nil
            startedAt = nil
            expectedHealthGeneration = nil
            throw error
        }
        ServiceLog.info("event=agent_process_started pid=\(child.processIdentifier)")
    }

    private func followLocked(_ plan: SupervisedRestartState.ExitPlan) {
        switch plan {
        case .stay:
            break
        case let .retry(delayMilliseconds, failures, token):
            ServiceLog.info(
                "event=agent_restart_scheduled delay_ms=\(delayMilliseconds) failures=\(failures)"
            )
            queue.asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds)) { [weak self] in
                self?.runScheduledRestartLocked(token: token)
            }
        case let .openCircuit(failures, epoch, retryDelayMilliseconds):
            ServiceLog.error(
                "event=agent_circuit_open failures=\(failures) retry_ms=\(retryDelayMilliseconds)"
            )
            restoreSafeNetworkAfterCircuitOpen(epoch: epoch)
        }
    }

    private func runScheduledRestartLocked(token: UInt64) {
        guard let attempt = supervision.beginScheduledRestart(
            token: token,
            childRunning: process != nil
        ) else { return }
        if attempt.halfOpen {
            ServiceLog.info("event=agent_circuit_half_open failures=\(attempt.failures)")
        }
        do {
            try launchLocked()
        } catch {
            ServiceLog.error("event=agent_restart_failed reason=launch_failed")
            followLocked(supervision.launchFailed())
        }
    }

    /// An open circuit leaves the network in the verified safe state an
    /// explicit stop proves, but keeps supervision armed: once restored, the
    /// half-open attempt is scheduled. A start or stop since the circuit
    /// opened supersedes both steps.
    private func restoreSafeNetworkAfterCircuitOpen(epoch: UInt64) {
        let exclusive = recoveryExclusion
        DispatchQueue.global(qos: .utility).async { [weak self] in
            exclusive {
                guard let self else { return }
                let stopRequested: Bool? = self.queue.sync {
                    guard self.supervision.isCurrentCircuit(epoch) else { return nil }
                    self.verifiedStoppedHealth = nil
                    return self.terminateLocked()
                }
                guard let stopRequested else {
                    ServiceLog.info("event=agent_circuit_restore result=superseded")
                    return
                }
                let restored = self.restoreVerified(stopRequested: stopRequested)
                ServiceLog.info(
                    "event=agent_circuit_restore result=" +
                    (restored ? "success" : "restore_unconfirmed")
                )
                self.queue.sync { self.scheduleHalfOpenLocked(epoch: epoch) }
            }
        }
    }

    private func scheduleHalfOpenLocked(epoch: UInt64) {
        guard process == nil, let plan = supervision.circuitRestored(epoch: epoch) else { return }
        ServiceLog.info(
            "event=agent_restart_scheduled delay_ms=\(plan.delayMilliseconds) " +
            "failures=\(plan.failures) half_open=true"
        )
        let exclusive = recoveryExclusion
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(plan.delayMilliseconds)
        ) { [weak self] in
            exclusive {
                guard let self else { return }
                self.queue.sync { self.runScheduledRestartLocked(token: plan.token) }
            }
        }
    }

    private func stopOwnedAgentFromPIDFile() -> Bool {
        guard let value = try? String(contentsOfFile: agentPIDPath, encoding: .utf8),
              let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            try? FileManager.default.removeItem(atPath: agentPIDPath)
            return true
        }
        guard mihomo_dns_pid_executable_matches(pid, agentPath) == 1 else {
            try? FileManager.default.removeItem(atPath: agentPIDPath)
            return true
        }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(Self.terminateGrace)
        while mihomo_dns_pid_executable_matches(pid, agentPath) == 1, Date() < deadline {
            usleep(50_000)
        }
        if mihomo_dns_pid_executable_matches(pid, agentPath) == 1 {
            kill(pid, SIGKILL)
            let killDeadline = Date().addingTimeInterval(Self.killGrace)
            while mihomo_dns_pid_executable_matches(pid, agentPath) == 1,
                  Date() < killDeadline {
                usleep(50_000)
            }
        }
        guard mihomo_dns_pid_executable_matches(pid, agentPath) != 1 else { return false }
        try? FileManager.default.removeItem(atPath: agentPIDPath)
        return true
    }

    private func writeAgentPID(_ pid: Int32) throws {
        try Data("\(pid)\n".utf8).write(
            to: URL(fileURLWithPath: agentPIDPath),
            options: [.atomic]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: agentPIDPath
        )
    }

    private func removeAgentPIDIfMatching(_ pid: Int32) {
        guard let value = try? String(contentsOfFile: agentPIDPath, encoding: .utf8),
              Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)) == pid else {
            return
        }
        try? FileManager.default.removeItem(atPath: agentPIDPath)
    }

    private func supervisorError(_ message: String) -> Error {
        NSError(domain: "MihomoAgent", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
