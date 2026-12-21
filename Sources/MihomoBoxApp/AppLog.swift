import AppKit
import Foundation
import MihomoDNSCore
import os

enum AppStartupTimeline {
  enum Phase: String {
    case processStarted = "process_started"
    case backgroundServicesStarted = "background_services_started"
    case statusItemReady = "status_item_ready"
    case firstControlSnapshot = "first_control_snapshot"
    case componentSyncComplete = "component_sync_complete"
  }

  private static let clock = MonotonicStartupClock()

  static func mark(_ phase: Phase) {
    AppLog.notice(
      "event=app_startup phase=\(phase.rawValue) elapsed_ms=\(clock.elapsedMilliseconds())"
    )
  }
}

enum AppLog {
  private static let logger = Logger(subsystem: "dev.linsheng.mihomo-app", category: "app")

  /// Routine records: kept in memory by the unified log, not on disk.
  static func info(_ message: String) {
    logger.info("\(message, privacy: .public)")
  }

  /// Lifecycle and state changes worth reading later; the unified log keeps
  /// these on disk.
  static func notice(_ message: String) {
    logger.notice("\(message, privacy: .public)")
  }

  /// Degraded or retried work that recovered or may recover on its own.
  static func warning(_ message: String) {
    logger.warning("\(message, privacy: .public)")
  }

  static func error(_ message: String) {
    logger.error("\(message, privacy: .public)")
  }

  static func openDiagnostics() {
    let workspace = NSWorkspace.shared
    workspace.open(URL(fileURLWithPath: "/Applications/Utilities/Console.app"))
    workspace.open(URL(fileURLWithPath: "/Library/Logs/Mihomo App", isDirectory: true))
  }
}
