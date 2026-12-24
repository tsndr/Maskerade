import Foundation
import os

enum Log {
    static let subsystem = AppPaths.defaultBundleIdentifier

    static let app = Logger(subsystem: subsystem, category: "app")
    static let display = Logger(subsystem: subsystem, category: "display")
    static let rendering = Logger(subsystem: subsystem, category: "rendering")
    static let wallpaper = Logger(subsystem: subsystem, category: "wallpaper")
    static let updates = Logger(subsystem: subsystem, category: "updates")
    static let ui = Logger(subsystem: subsystem, category: "ui")
}
