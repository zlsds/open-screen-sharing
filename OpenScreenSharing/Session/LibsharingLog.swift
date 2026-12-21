import Foundation
import Libsharing
import os

nonisolated final class LibsharingLog: LogHandler {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "OpenScreenSharing", category: "libsharing")

    static let defaultLevel: Int32 = {
        if ProcessInfo.processInfo.environment["OSS_VERBOSE_LOGS"] == "1"
            || UserDefaults.standard.bool(forKey: "verboseLibsharingLogs")
        {
            return -4
        }
        return 0
    }()

    static func install() {
        _ = installed
    }

    static let installed: Void = setLogHandler(LibsharingLog(), defaultLevel)

    func log(_ level: Int32, _ message: String) {
        Diagnostics.recordLog(level: level, message: message)
        switch level {
        case ..<0: Self.logger.debug("\(message, privacy: .public)")
        case ..<4: Self.logger.info("\(message, privacy: .public)")
        case ..<8: Self.logger.warning("\(message, privacy: .public)")
        default: Self.logger.error("\(message, privacy: .public)")
        }
    }
}
