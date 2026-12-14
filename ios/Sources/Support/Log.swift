import Foundation
import os

/// The only global in the app: `os.Logger` is already a process-wide, lock-free sink, so
/// wrapping it would only add a layer. Subsystems are split by concern so Console.app can
/// filter the video path from the control path while chasing a latency regression.
enum Log {
    private static let subsystem = "com.f0n3.Fone3"

    static let net = Logger(subsystem: subsystem, category: "net")
    static let video = Logger(subsystem: subsystem, category: "video")
    static let ui = Logger(subsystem: subsystem, category: "ui")
}
