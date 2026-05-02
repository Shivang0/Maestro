import Foundation
import os

enum Logger {
    private static let log = OSLog(subsystem: "ai.maestro.app", category: "maestro")
    static func info(_ msg: String)  { os_log("%{public}@", log: log, type: .info, msg) }
    static func error(_ msg: String) { os_log("%{public}@", log: log, type: .error, msg) }
    static func debug(_ msg: String) { os_log("%{public}@", log: log, type: .debug, msg) }
}
