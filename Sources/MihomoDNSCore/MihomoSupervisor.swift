import CMihomoDNSSystem
import Darwin
import Foundation

public enum MihomoSupervisorError: Error, CustomStringConvertible {
    case binaryMissing(String)
    case configMissing(String)

    public var description: String {
        switch self {
        case .binaryMissing(let path): return "mihomo binary is missing: \(path)"
        case .configMissing(let path): return "mihomo config is missing: \(path)"
        }
    }
}

/// Why the supervisor ended a child itself, recorded before the signal so the
/// exit line names it.
private enum MihomoTerminationCause: String {
    /// `requestRecovery()`: SIGTERM so the child restarts.
    case recovery
    /// `protectiveStop()`: the observer gave up waiting for a recovery.
    case protectiveStop = "protective_stop"
}

/// The next automatic launch: its delay, the failure count it follows, and
/// whether this failure opened the circuit.
private struct MihomoRestartPlan {
    let delayMilliseconds: Int
    let failures: Int
    let opensCircuit: Bool
}

public final class MihomoSupervisor: @unchecked Sendable {
    private let configuration: MihomoProcessConfiguration
    private let ownedTUN: DaemonOwnedTUN?
    private let logWriter: RotatingFileWriter
    /// Guards the state below. Never held across a wait or a launch.
    private let lock = NSLock()
    /// Serializes `start()`, `stop()`, `protectiveStop()` and scheduled
    /// launches. An explicit stop therefore always lands after a launch that
    /// was already running, and ends that child too.
    private let lifecycleLock = NSLock()
    private let restartQueue = DispatchQueue(label: "dev.linsheng.mihomo-app.restart")
    private let terminationGraceSeconds: TimeInterval
    private var process: Process?
    private var startedAt: Date?
    /// Set by `stop()` (agent shutdown, the first half of a profile reload)
    /// and cleared only by `start()`. While it is set nothing automatic may
    /// launch a child. A protective stop never sets it.
    private var explicitlyStopped = false
    /// The last failure opened the circuit: the pending restart is a
    /// half-open attempt after the longer circuit delay.
    private var circuitOpen = false
    private var restartBackoff: RestartBackoffPolicy
    /// Token of the one scheduled restart, nil when none is pending. A block
    /// whose token no longer matches (stop or start ran since) does nothing.
    private var pendingRestartToken: UInt64?
    private var nextRestartToken: UInt64 = 0
    private var terminationCause: (pid: Int32, cause: MihomoTerminationCause)?

    public convenience init(configuration: MihomoProcessConfiguration, ownedTUN: DaemonOwnedTUN? = nil) {
        self.init(
            configuration: configuration,
            ownedTUN: ownedTUN,
            restartBackoff: RestartBackoffPolicy(
                baseDelayMilliseconds: configuration.restartDelayMilliseconds
            ),
            terminationGraceSeconds: 3
        )
    }

    init(
        configuration: MihomoProcessConfiguration,
        ownedTUN: DaemonOwnedTUN?,
        restartBackoff: RestartBackoffPolicy,
        terminationGraceSeconds: TimeInterval
    ) {
        self.configuration = configuration
        self.ownedTUN = ownedTUN
        self.restartBackoff = restartBackoff
        self.terminationGraceSeconds = max(0, terminationGraceSeconds)
        logWriter = RotatingFileWriter(path: configuration.logPath)
        ownedTUN?.bindKernel { [weak self] in
            guard let self else { return nil }
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.explicitlyStopped, let child = self.process, child.isRunning else { return nil }
            return child.processIdentifier
        }
    }

    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard FileManager.default.isExecutableFile(atPath: configuration.binaryPath) else {
            throw MihomoSupervisorError.binaryMissing(configuration.binaryPath)
        }
        guard FileManager.default.fileExists(atPath: configuration.configPath) else {
            throw MihomoSupervisorError.configMissing(configuration.configPath)
        }
        Self.stopOwnedProcess(configuration: configuration)
        try SanitizedProcessLogMigration.prepare(logPath: configuration.logPath)
        lock.lock()
        explicitlyStopped = false
        circuitOpen = false
        pendingRestartToken = nil
        restartBackoff.reset()
        lock.unlock()
        try launch()
    }

    /// Ends supervision: agent shutdown, or the first half of a profile
    /// reload. Nothing restarts the child until `start()` runs again — not a
    /// pending restart, a half-open circuit attempt, `requestRecovery()` or
    /// `protectiveStop()`.
    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        lock.lock()
        explicitlyStopped = true
        pendingRestartToken = nil
        let active = process
        lock.unlock()

        if let active {
            _ = terminate(active)
        }
        try? FileManager.default.removeItem(atPath: configuration.pidPath)
        lock.lock()
        if process?.processIdentifier == active?.processIdentifier {
            process = nil
            startedAt = nil
        }
        lock.unlock()
        _ = logWriter.flush()
    }

    /// Ends a child that the consistency observer gave up on: a recovery did
    /// not bring the runtime back within its grace window, and the observer
    /// has already put system DNS back on the physical resolvers.
    ///
    /// This is not `stop()`. The supervisor stays armed: the exit counts as a
    /// failure, and a fresh child starts under the same backoff and circuit
    /// as after a crash, while DNS stays on the real resolvers until the
    /// observer sees the new runtime ready.
    public func protectiveStop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        lock.lock()
        guard !explicitlyStopped else {
            lock.unlock()
            return
        }
        let active = process
        if let active {
            terminationCause = (active.processIdentifier, .protectiveStop)
        }
        let restartPending = pendingRestartToken != nil
        lock.unlock()

        guard let active else {
            ServiceLog.info("event=mihomo_protective_stop result=no_child restart_pending=\(restartPending)")
            if !restartPending {
                scheduleRecoveryStart()
            }
            return
        }
        let outcome = terminate(active)
        ServiceLog.error(
            "event=mihomo_protective_stop pid=\(active.processIdentifier) result=\(outcome.rawValue)"
        )
        // The termination handler may still be queued. Folding the exit in now
        // is idempotent per PID and does not make the restart wait for it.
        if !active.isRunning {
            processTerminated(
                pid: active.processIdentifier,
                status: active.terminationStatus,
                reason: active.terminationReason
            )
        }
    }

    public func requestRecovery() {
        lock.lock()
        guard !explicitlyStopped else {
            lock.unlock()
            return
        }
        let active = process
        let restartPending = pendingRestartToken != nil
        if let active, active.isRunning {
            terminationCause = (active.processIdentifier, .recovery)
        }
        lock.unlock()

        if let active, active.isRunning {
            ServiceLog.info("event=mihomo_recovery_requested action=restart pid=\(active.processIdentifier)")
            active.terminate()
        } else if !restartPending {
            ServiceLog.info("event=mihomo_recovery_requested action=start")
            scheduleRecoveryStart()
        }
        // Otherwise a restart (possibly a half-open circuit attempt) is
        // already scheduled.
    }

    /// Replaces only the child kernel while its owning agent and DNS bridges
    /// stay alive. The normal start path still validates the executable,
    /// clears any orphan recorded by the PID file, and resets crash backoff.
    public func restartForProfileReload() throws {
        ServiceLog.info("event=mihomo_profile_reload phase=restart_started")
        stop()
        try start()
        ServiceLog.info("event=mihomo_profile_reload phase=process_started")
    }

    /// The running child's PID, if any.
    var runningChildPID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    var isRestartPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingRestartToken != nil
    }

    private enum TerminationOutcome: String {
        case exited
        case killed
        case stillRunning = "still_running"
    }

    /// SIGTERM, a bounded grace, then SIGKILL and a short wait for it to land.
    private func terminate(_ child: Process) -> TerminationOutcome {
        guard child.isRunning else { return .exited }
        child.terminate()
        if Self.waitForExit(child, seconds: terminationGraceSeconds) {
            return .exited
        }
        kill(child.processIdentifier, SIGKILL)
        return Self.waitForExit(child, seconds: 2) ? .killed : .stillRunning
    }

    private static func waitForExit(_ child: Process, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while child.isRunning && Date() < deadline {
            usleep(50_000)
        }
        return !child.isRunning
    }

    private func launch() throws {
        if let ownedTUN {
            try ownedTUN.deactivate()
            let file = URL(fileURLWithPath: configuration.configPath)
            let text = try MihomoConfigurator.attachingDaemonTUN(
                String(contentsOf: file, encoding: .utf8), interfaceName: ownedTUN.interfaceName, enable: false
            )
            try Data(text.utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let pipe = Pipe()
        let logWriter = self.logWriter

        let child = Process()
        child.executableURL = URL(fileURLWithPath: configuration.binaryPath)
        child.arguments = ["-d", configuration.configDirectory, "-f", configuration.configPath]
        if let ownedTUN {
            guard configuration.binaryPath == "/Library/Application Support/Mihomo App/mihomo",
                  configuration.configPath == "/Library/Application Support/Mihomo App/mihomo-data/config.yaml" else {
                throw OwnedTUNError.invalidInheritance
            }
            child.executableURL = URL(fileURLWithPath: "/Library/Application Support/Mihomo App/mihomo-agent")
            child.arguments = ["--exec-mihomo-with-tun"]
            child.standardInput = ownedTUN.handle
        }
        child.environment = Self.processEnvironment(base: ProcessInfo.processInfo.environment)
        child.standardOutput = pipe.fileHandleForWriting
        child.standardError = pipe.fileHandleForWriting
        child.terminationHandler = { [weak self] terminated in
            self?.processTerminated(
                pid: terminated.processIdentifier,
                status: terminated.terminationStatus,
                reason: terminated.terminationReason
            )
        }
        do {
            try child.run()
        } catch {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
            throw error
        }
        try? pipe.fileHandleForWriting.close()
        DispatchQueue.global(qos: .utility).async {
            let accumulator = SanitizedProcessLogAccumulator()
            while true {
                guard let data = try? pipe.fileHandleForReading.read(upToCount: 64 * 1_024),
                      !data.isEmpty else {
                    break
                }
                if let summary = accumulator.ingest(data) {
                    _ = logWriter.append(summary)
                }
            }
            try? pipe.fileHandleForReading.close()
            if let summary = accumulator.finish() {
                _ = logWriter.append(summary)
            }
            if !logWriter.flush() {
                ServiceLog.error("event=mihomo_log_write_failed")
            }
        }

        lock.lock()
        process = child
        startedAt = Date()
        lock.unlock()
        try writePID(child.processIdentifier)
        ServiceLog.info("event=mihomo_started pid=\(child.processIdentifier)")
        if !child.isRunning {
            processTerminated(
                pid: child.processIdentifier,
                status: child.terminationStatus,
                reason: child.terminationReason
            )
        }
    }

    /// The managed Mihomo child never needs filesystem access outside its own
    /// data directory. Do not inherit a caller's SAFE_PATHS.
    static func processEnvironment(base: [String: String]) -> [String: String] {
        var environment = base
        environment.removeValue(forKey: "SAFE_PATHS")
        return environment
    }

    private func processTerminated(pid: Int32, status: Int32, reason: Process.TerminationReason) {
        lock.lock()
        guard process?.processIdentifier == pid else {
            lock.unlock()
            return
        }
        process = nil
        let runtimeMilliseconds = startedAt.map { max(0, Int(Date().timeIntervalSince($0) * 1_000)) }
        startedAt = nil
        let cause = terminationCause?.pid == pid ? terminationCause?.cause : nil
        terminationCause = nil
        let shouldRestart = !explicitlyStopped
        let plan = shouldRestart
            ? recordFailureLocked(runtimeMilliseconds: runtimeMilliseconds ?? 0)
            : nil
        lock.unlock()
        try? FileManager.default.removeItem(atPath: configuration.pidPath)
        do { try ownedTUN?.deactivate() }
        catch { ServiceLog.error("event=owned_tun_cleanup result=failed") }
        let reasonName = reason == .uncaughtSignal ? "signal" : "exit"
        let runtime = runtimeMilliseconds.map(String.init) ?? "unknown"
        let causeField = cause.map { " cause=\($0.rawValue)" } ?? ""
        ServiceLog.error(
            "event=mihomo_exited pid=\(pid) reason=\(reasonName) status=\(status) " +
            "runtime_ms=\(runtime) restart=\(shouldRestart)\(causeField)"
        )
        if let plan {
            schedule(plan)
        }
    }

    /// Records one failure. An open circuit no longer ends supervision: it
    /// replaces the short crash backoff with a longer half-open delay.
    /// The caller holds `lock`.
    private func recordFailureLocked(runtimeMilliseconds: Int) -> MihomoRestartPlan {
        switch restartBackoff.recordFailure(runtimeMilliseconds: runtimeMilliseconds) {
        case let .retry(delayMilliseconds, failures):
            return MihomoRestartPlan(delayMilliseconds: delayMilliseconds, failures: failures, opensCircuit: false)
        case let .open(failures):
            circuitOpen = true
            return MihomoRestartPlan(
                delayMilliseconds: restartBackoff.circuitRetryDelayMilliseconds,
                failures: failures,
                opensCircuit: true
            )
        }
    }

    private func schedule(_ plan: MihomoRestartPlan) {
        if plan.opensCircuit {
            ServiceLog.error(
                "event=mihomo_circuit_open failures=\(plan.failures) retry_ms=\(plan.delayMilliseconds)"
            )
        }
        scheduleRestart(delayMilliseconds: plan.delayMilliseconds, failures: plan.failures)
    }

    /// A start with no child to signal: after the base delay, or after the
    /// circuit delay while the circuit is open.
    private func scheduleRecoveryStart() {
        lock.lock()
        let delay = circuitOpen
            ? restartBackoff.circuitRetryDelayMilliseconds
            : restartBackoff.baseDelayMilliseconds
        let failures = restartBackoff.consecutiveFailures
        lock.unlock()
        scheduleRestart(delayMilliseconds: delay, failures: failures)
    }

    private func scheduleRestart(delayMilliseconds: Int, failures: Int) {
        lock.lock()
        guard !explicitlyStopped, process == nil, pendingRestartToken == nil else {
            lock.unlock()
            return
        }
        nextRestartToken &+= 1
        let token = nextRestartToken
        pendingRestartToken = token
        lock.unlock()
        ServiceLog.info(
            "event=mihomo_restart_scheduled delay_ms=\(delayMilliseconds) failures=\(failures)"
        )
        restartQueue.asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds)) { [weak self] in
            self?.runScheduledRestart(token: token)
        }
    }

    private func runScheduledRestart(token: UInt64) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        lock.lock()
        guard pendingRestartToken == token else {
            lock.unlock()
            return
        }
        pendingRestartToken = nil
        guard !explicitlyStopped, process == nil else {
            lock.unlock()
            return
        }
        let halfOpen = circuitOpen
        circuitOpen = false
        let failures = restartBackoff.consecutiveFailures
        lock.unlock()
        if halfOpen {
            ServiceLog.info("event=mihomo_circuit_half_open failures=\(failures)")
        }
        do {
            try launch()
        } catch {
            ServiceLog.error("event=mihomo_restart_failed reason=launch_failed")
            lock.lock()
            let plan = explicitlyStopped ? nil : recordFailureLocked(runtimeMilliseconds: 0)
            lock.unlock()
            if let plan {
                schedule(plan)
            }
        }
    }

    /// Terminates only the process recorded by the root-owned PID file when
    /// that PID still resolves to the configured Mihomo executable. The daemon
    /// uses this after an abnormal agent exit so an orphaned kernel cannot keep
    /// TUN/controller state alive after a fail-closed stop.
    public static func stopOwnedProcess(configuration: MihomoProcessConfiguration) {
        guard let value = try? String(contentsOfFile: configuration.pidPath, encoding: .utf8),
              let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              mihomo_dns_pid_executable_matches(pid, configuration.binaryPath) == 1 else {
            try? FileManager.default.removeItem(atPath: configuration.pidPath)
            return
        }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(2)
        while kill(pid, 0) == 0 && Date() < deadline {
            usleep(50_000)
        }
        if mihomo_dns_pid_executable_matches(pid, configuration.binaryPath) == 1 {
            kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(atPath: configuration.pidPath)
        ServiceLog.info("event=mihomo_stale_process_removed pid=\(pid)")
    }

    private func writePID(_ pid: Int32) throws {
        let url = URL(fileURLWithPath: configuration.pidPath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("\(pid)\n".utf8).write(to: url, options: .atomic)
    }
}
