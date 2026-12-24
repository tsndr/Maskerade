import Foundation
import ServiceManagement

enum LoginItemError: LocalizedError, Equatable, Sendable {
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

extension LoginItemManaging {
    var isEnabled: Bool {
        status == .enabled
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }
}

@MainActor
struct LoginItemManager: LoginItemManaging {
    private let bundleURL: URL
    private let readStatus: @MainActor () -> SMAppService.Status
    private let registerService: @MainActor () throws -> Void
    private let unregisterService: @MainActor () throws -> Void
    private let openSettings: @MainActor () -> Void

    init(
        bundleURL: URL = Bundle.main.bundleURL,
        readStatus: @escaping @MainActor () -> SMAppService.Status = { SMAppService.mainApp.status },
        registerService: @escaping @MainActor () throws -> Void = { try SMAppService.mainApp.register() },
        unregisterService: @escaping @MainActor () throws -> Void = { try SMAppService.mainApp.unregister() },
        openSettings: @escaping @MainActor () -> Void = { SMAppService.openSystemSettingsLoginItems() }
    ) {
        self.bundleURL = bundleURL
        self.readStatus = readStatus
        self.registerService = registerService
        self.unregisterService = unregisterService
        self.openSettings = openSettings
    }

    var status: SMAppService.Status {
        readStatus()
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if AppPaths.isTranslocatedOrDiskImage(bundleURL: bundleURL) {
                throw LoginItemError.appNotInApplications
            }
            guard status != .enabled else { return }
            try registerService()
        } else {
            let current = status
            guard current == .enabled || current == .requiresApproval else { return }
            try unregisterService()
        }
    }

    func openSystemSettings() {
        openSettings()
    }
}
