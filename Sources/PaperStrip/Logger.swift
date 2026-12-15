import Foundation
import os

enum Log {
    private static let osLog = Logger(subsystem: "io.github.paperstrip", category: "daemon")

    static func info(_ message: String) {
        osLog.info("\(message, privacy: .public)")
        #if DEBUG
        fputs("[paperstrip INFO] \(message)\n", stderr)
        #endif
    }

    static func warn(_ message: String) {
        osLog.warning("\(message, privacy: .public)")
        fputs("[paperstrip WARN] \(message)\n", stderr)
    }

    static func error(_ message: String) {
        osLog.error("\(message, privacy: .public)")
        fputs("[paperstrip ERROR] \(message)\n", stderr)
    }
}
