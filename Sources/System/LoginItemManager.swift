import Foundation
import ServiceManagement

enum LoginItemError: LocalizedError, Sendable {
    case appNotInApplications

    var errorDescription: String? {
        switch self {
        case .appNotInApplications:
            return "Move Maskerade to Applications before enabling Launch at Login."
        }
    }
}

@MainActor
protocol LoginItemManaging: Sendable {
    var status: SMAppService.Status { get }
    var isEnabled: Bool { get }
    var requiresApproval: Bool { get }
    func setEnabled(_ enabled: Bool) throws
    func openSystemSettings()
}

@MainActor
struct LoginItemManager: LoginItemManaging {
    private let bundleURL: URL

    init(bundleURL: URL = Bundle.main.bundleURL) {
        self.bundleURL = bundleURL
    }

    var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    var isEnabled: Bool {
        status == .enabled
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            let path = bundleURL.path
            if path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") {
                throw LoginItemError.appNotInApplications
            }
            try SMAppService.mainApp.register()
        } else {
            guard status != .notRegistered else { return }
            try SMAppService.mainApp.unregister()
        }
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
