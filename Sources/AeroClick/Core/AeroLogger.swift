import Foundation
import OSLog

/// Unified structured logger for AeroClick (P1: strictly 4 core categories, zero OSSignposter).
public enum AeroLogger: Sendable {
    public static let subsystem = "com.local.aeroclick"
    public static let coreCategories: [String] = ["trigger", "audio", "perception", "tcc"]

    public static let trigger = Logger(subsystem: subsystem, category: "trigger")
    public static let audio = Logger(subsystem: subsystem, category: "audio")
    public static let perception = Logger(subsystem: subsystem, category: "perception")
    public static let tcc = Logger(subsystem: subsystem, category: "tcc")
}
