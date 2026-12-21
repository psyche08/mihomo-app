import CMihomoDNSSystem
import Foundation
import os

public final class RotatingFileWriter: @unchecked Sendable {
    public static let maximumFileBytes: UInt64 = 100 * 1_024 * 1_024
    public static let retainedFiles = 3
    public static let defaultFlushThresholdBytes = 64 * 1_024

    private let path: String
    private let maximumFileBytes: UInt64
    private let retainedFiles: Int
    private let flushThresholdBytes: Int
    private let lock = NSLock()
    private var pending = Data()
    private var timer: DispatchSourceTimer?

    public init(
        path: String,
        maximumFileBytes: UInt64 = RotatingFileWriter.maximumFileBytes,
        retainedFiles: Int = RotatingFileWriter.retainedFiles,
        flushThresholdBytes: Int = RotatingFileWriter.defaultFlushThresholdBytes,
        flushIntervalSeconds: TimeInterval = 1
    ) {
        self.path = path
        self.maximumFileBytes = max(1, maximumFileBytes)
        self.retainedFiles = max(1, retainedFiles)
        self.flushThresholdBytes = max(1, flushThresholdBytes)

        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "dev.linsheng.mihomo-app.log.\(UUID().uuidString)")
        )
        timer.schedule(
            deadline: .now() + flushIntervalSeconds,
            repeating: flushIntervalSeconds
        )
        timer.setEventHandler { [weak self] in
            _ = self?.flush()
        }
        timer.resume()
        self.timer = timer
    }

    deinit {
        timer?.cancel()
        _ = flush()
    }

    @discardableResult
    public func append(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        guard pending.count >= flushThresholdBytes else { return true }
        return flushLocked()
    }

    @discardableResult
    public func flush() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return flushLocked()
    }

    public func rotateIfNeeded(reservingBytes: UInt64 = 0) {
        lock.lock()
        defer { lock.unlock() }
        do {
            guard flushLocked() else { return }
            try prepareDirectory()
            if currentSize() > maximumFileBytes.saturatingSubtract(reservingBytes) { try rotate() }
        } catch {}
    }

    private func flushLocked() -> Bool {
        guard !pending.isEmpty else { return true }
        let data = pending
        do {
            try prepareDirectory()
            var offset = 0
            while offset < data.count {
                var size = currentSize()
                if size >= maximumFileBytes {
                    try rotate()
                    size = 0
                }
                let available = Int(min(maximumFileBytes - size, UInt64(data.count - offset)))
                let end = offset + available
                try appendChunk(data.subdata(in: offset..<end))
                offset = end
            }
            pending.removeAll(keepingCapacity: true)
            return true
        } catch {
            return false
        }
    }

    private func prepareDirectory() throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private func currentSize() -> UInt64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private func appendChunk(_ data: Data) throws {
        if !FileManager.default.fileExists(atPath: path) {
            guard FileManager.default.createFile(
                atPath: path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    private func rotate() throws {
        let manager = FileManager.default
        let oldest = "\(path).\(retainedFiles)"
        if manager.fileExists(atPath: oldest) { try manager.removeItem(atPath: oldest) }
        if retainedFiles > 1 {
            for index in stride(from: retainedFiles - 1, through: 1, by: -1) {
                let source = "\(path).\(index)"
                let destination = "\(path).\(index + 1)"
                if manager.fileExists(atPath: source) {
                    try manager.moveItem(atPath: source, toPath: destination)
                }
            }
        }
        if manager.fileExists(atPath: path) {
            try manager.moveItem(atPath: path, toPath: "\(path).1")
        }
    }
}

public final class SanitizedProcessLogAccumulator: @unchecked Sendable {
    private let maximumLines: Int
    private let maximumBytes: Int
    private var partial = Data()
    private var lines = 0
    private var bytes = 0
    private var infos = 0
    private var warnings = 0
    private var errors = 0
    private var retainedErrors = RetainedProcessLogSample()
    private let maximumRetainedErrors: Int
    private var retainedWarnings = RetainedProcessLogSample()
    private let maximumRetainedWarnings: Int

    public init(
        maximumLines: Int = 512,
        maximumBytes: Int = 256 * 1_024,
        maximumRetainedErrors: Int = 64,
        maximumRetainedWarnings: Int = 16
    ) {
        self.maximumLines = max(1, maximumLines)
        self.maximumBytes = max(1, maximumBytes)
        self.maximumRetainedErrors = max(0, maximumRetainedErrors)
        // Warnings outnumber errors by roughly two hundred to one, so they get
        // a much smaller share of each window. A sample is enough to recognise
        // what a fault looks like; the counts stay exact either way.
        self.maximumRetainedWarnings = max(0, maximumRetainedWarnings)
    }

    public func ingest(_ data: Data) -> Data? {
        partial.append(data)
        while let newline = partial.firstIndex(of: 0x0a) {
            let line = Data(partial[..<newline])
            partial.removeSubrange(...newline)
            consume(line)
        }
        if partial.count > 64 * 1_024 {
            consume(partial)
            partial.removeAll(keepingCapacity: true)
        }
        return shouldEmit ? emit()
            : nil
    }

    public func finish() -> Data? {
        if !partial.isEmpty {
            consume(partial)
            partial.removeAll(keepingCapacity: true)
        }
        return lines > 0 ? emit() : nil
    }

    private var shouldEmit: Bool {
        lines >= maximumLines || bytes >= maximumBytes
    }

    private func consume(_ line: Data) {
        lines += 1
        bytes += line.count + 1
        if line.range(of: Data("level=error".utf8)) != nil {
            errors += 1
            retainError(line)
        } else if line.range(of: Data("level=warning".utf8)) != nil {
            warnings += 1
            retainWarning(line)
        } else {
            infos += 1
        }
    }

    /// Keeps the text of error lines so a fault can be diagnosed after it has
    /// passed.
    ///
    /// Counting errors and discarding what they said meant an outage left
    /// behind a number and nothing else — enough to know something failed,
    /// never enough to know what. Error text may name a host, an address and
    /// the proxy that was in use, because that is what identifies the failure.
    /// Credentials are still stripped: see `SanitizedProcessLogRedaction`.
    ///
    /// Bounded per window so a persistent fault cannot fill the disk; the count
    /// remains exact even when the retained sample is capped.
    /// Keeps a sample of warning text.
    ///
    /// Counting warnings and discarding them is what made a real outage
    /// undiagnosable: a proxy that accepts connections and never completes one
    /// fails by timing out, the kernel reports that at warning, and the logs
    /// held a number and nothing else. Same redaction as errors.
    private func retainWarning(_ line: Data) {
        guard let text = String(data: line, encoding: .utf8) else { return }
        retainedWarnings.retain(text, limit: maximumRetainedWarnings)
    }

    private func retainError(_ line: Data) {
        guard let text = String(data: line, encoding: .utf8) else { return }
        retainedErrors.retain(text, limit: maximumRetainedErrors)
    }

    /// Returns the window's record for `mihomo.log`, or nil for a window that
    /// held nothing above info.
    ///
    /// A healthy kernel prints only info, which is counted and never kept, so
    /// writing its summary recorded nothing but a line count — every 512 lines,
    /// around the clock. Such a window now goes to the in-memory unified log
    /// only; a window with a warning or an error is written at that level.
    private func emit() -> Data? {
        let level: ServiceLogLevel = errors > 0 ? .error : warnings > 0 ? .warning : .info
        let summary =
            "event=mihomo_output_summary " +
            "lines=\(lines) bytes=\(bytes) info=\(infos) warning=\(warnings) error=\(errors)"
        // The retained errors follow the summary, so the counts stay the first
        // thing read while the detail sits with them.
        let detail = (retainedErrors.lines() + retainedWarnings.lines()).map { "\($0)\n" }.joined()
        retainedErrors = RetainedProcessLogSample()
        retainedWarnings = RetainedProcessLogSample()
        lines = 0
        bytes = 0
        infos = 0
        warnings = 0
        errors = 0
        guard ServiceLog.persists(level) else {
            ServiceLog.info(summary)
            return nil
        }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        return Data("\(timestamp) level=\(level.label) \(summary)\n\(detail)".utf8)
    }
}

/// The kept text of one level's lines in a window, one entry per kind of line.
///
/// A fault repeats: a switch of network interface produced about ten thousand
/// identical bind failures in twenty seconds, differing only in their time and
/// source port, and each window kept sixteen copies of the same sentence. Lines
/// that differ only in their timestamp and numbers are now kept once, with how
/// many times they occurred, so a window's sample shows distinct failures.
struct RetainedProcessLogSample {
    private var entries: [(text: String, key: String, count: Int)] = []

    mutating func retain(_ line: String, limit: Int) {
        let key = Self.key(for: line)
        if let index = entries.firstIndex(where: { $0.key == key }) {
            entries[index].count += 1
            return
        }
        guard entries.count < limit else { return }
        entries.append((SanitizedProcessLogRedaction.redact(line), key, 1))
    }

    func lines() -> [String] {
        entries.map { $0.count > 1 ? "\($0.text) repeated=\($0.count)" : $0.text }
    }

    /// The line without its `time="…"` field and with every run of digits
    /// replaced, so ports, addresses and durations do not split one fault into
    /// many.
    static func key(for line: String) -> String {
        var text = Substring(line)
        if let start = text.range(of: "time=\""),
           let end = text[start.upperBound...].firstIndex(of: "\"") {
            text.removeSubrange(start.lowerBound...end)
        }
        var key = ""
        key.reserveCapacity(text.utf8.count)
        var inDigits = false
        for character in text {
            if character.isASCII, character.isNumber {
                if !inDigits { key.append("#") }
                inDigits = true
            } else {
                key.append(character)
                inDigits = false
            }
        }
        return key
    }
}

public enum SanitizedProcessLogMigration {
    public static func prepare(logPath: String, retainedFiles: Int = 3) throws {
        let markerPath = "\(logPath).sanitized-v2"
        let legacyMarkerPath = "\(logPath).sanitized-v1"
        let manager = FileManager.default
        guard !manager.fileExists(atPath: markerPath) else { return }

        let directory = URL(fileURLWithPath: logPath).deletingLastPathComponent()
        try manager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        for generation in 0...max(0, retainedFiles) {
            let candidate = generation == 0 ? logPath : "\(logPath).\(generation)"
            if manager.fileExists(atPath: candidate) {
                try manager.removeItem(atPath: candidate)
            }
        }
        if manager.fileExists(atPath: legacyMarkerPath) {
            try manager.removeItem(atPath: legacyMarkerPath)
        }
        guard manager.createFile(
            atPath: markerPath,
            contents: Data("sanitized process logging v2 enabled\n".utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private extension UInt64 {
    func saturatingSubtract(_ value: UInt64) -> UInt64 {
        value > self ? 0 : self - value
    }
}

/// Severity of a root-service log record.
///
/// Only `notice` and above reach the log files. `info` is for routine access
/// and healthy periodic records — a tray poll, a read-only control request, a
/// healthy DNS minute — which describe nothing that changed and, written to
/// disk, made up nearly all of the daemon log while costing the most writes.
/// They still go to the in-memory unified log, so a live session can watch
/// them with `log stream --info`.
public enum ServiceLogLevel: Int, Comparable, Sendable {
    case info
    case notice
    case warning
    case error

    public var label: String {
        switch self {
        case .info: return "info"
        case .notice: return "notice"
        case .warning: return "warning"
        case .error: return "error"
        }
    }

    public static func < (lhs: ServiceLogLevel, rhs: ServiceLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum ServiceLog {
    /// The lowest level written to the log file.
    public static let minimumPersistedLevel = ServiceLogLevel.notice
    /// Unified-log subsystem for the root services. Records are emitted at the
    /// unified log's own info level, which macOS keeps in memory only: the log
    /// files are the durable record, so nothing is persisted twice.
    public static let subsystem = "dev.linsheng.mihomo.daemon"

    private static let lock = NSLock()
    private static var logPath = "/Library/Logs/Mihomo App/mihomo-daemon.log"
    private static var crashLogPath = "/Library/Logs/Mihomo App/mihomo-daemon-crash.log"
    private static var writer = RotatingFileWriter(path: logPath)
    private static var crashWriter = RotatingFileWriter(path: crashLogPath)
    private static var logger = Logger(subsystem: subsystem, category: "mihomo-daemon")

    public static func configure(logPath: String, crashLogPath: String) {
        lock.lock()
        self.logPath = logPath
        self.crashLogPath = crashLogPath
        writer = RotatingFileWriter(path: logPath)
        crashWriter = RotatingFileWriter(path: crashLogPath)
        logger = Logger(
            subsystem: subsystem,
            category: URL(fileURLWithPath: logPath).deletingPathExtension().lastPathComponent
        )
        lock.unlock()
    }

    /// Whether a record at `level` is written to the log file.
    public static func persists(_ level: ServiceLogLevel) -> Bool {
        level >= minimumPersistedLevel
    }

    /// A record whose level is decided at run time, such as a summary that is
    /// routine when healthy and a warning when not.
    public static func log(_ level: ServiceLogLevel, _ message: String) {
        write(level: level, message: message)
    }

    /// Routine access and healthy periodic records. Never written to disk.
    public static func info(_ message: String) {
        write(level: .info, message: message)
    }

    /// Lifecycle events and state changes: a start, a stop, a profile import,
    /// DNS taken over or released.
    public static func notice(_ message: String) {
        write(level: .notice, message: message)
    }

    /// Degraded or recovered conditions that did not fail an operation.
    public static func warning(_ message: String) {
        write(level: .warning, message: message)
    }

    public static func error(_ message: String) {
        write(level: .error, message: message)
    }

    public static func installCrashSignalHandlers() {
        lock.lock()
        crashWriter.rotateIfNeeded(reservingBytes: 1_024)
        let path = crashLogPath
        lock.unlock()
        path.withCString { path in
            mihomo_dns_install_crash_signal_handlers(path)
        }
    }

    public static func flush() {
        lock.lock()
        _ = writer.flush()
        lock.unlock()
    }

    private static func write(level: ServiceLogLevel, message: String) {
        lock.lock()
        defer { lock.unlock() }
        logger.info("level=\(level.label, privacy: .public) \(message, privacy: .public)")
        guard persists(level) else { return }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(timestamp) level=\(level.label) \(message)\n".utf8)
        if !writer.append(data) {
            FileHandle.standardError.write(data)
        }
    }
}
