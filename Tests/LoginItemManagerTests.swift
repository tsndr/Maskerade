import Foundation
import ServiceManagement
import XCTest
@testable import Maskerade

@MainActor
private final class MinimalLoginItemStub: LoginItemManaging {
    var status: SMAppService.Status

    init(status: SMAppService.Status) {
        self.status = status
    }

    func setEnabled(_ enabled: Bool) throws {}
    func openSystemSettings() {}
}

final class LoginItemManagerTests: XCTestCase {
    @MainActor
    func testRejectsDiskImageTranslocatedAndSymlinkedBundles() throws {
        var registerCalls = 0

        let dmgManager = LoginItemManager(
            bundleURL: URL(fileURLWithPath: "/Volumes/Maskerade/Maskerade.app"),
            readStatus: { .notRegistered },
            registerService: { registerCalls += 1 },
            unregisterService: {},
            openSettings: {}
        )
        XCTAssertThrowsError(try dmgManager.setEnabled(true)) { error in
            XCTAssertEqual(error as? LoginItemError, .appNotInApplications)
        }

        let translocatedManager = LoginItemManager(
            bundleURL: URL(fileURLWithPath: "/private/var/folders/ab/cd/AppTranslocation/1234/d/Maskerade.app"),
            readStatus: { .notRegistered },
            registerService: { registerCalls += 1 },
            unregisterService: {},
            openSettings: {}
        )
        XCTAssertThrowsError(try translocatedManager.setEnabled(true)) { error in
            XCTAssertEqual(error as? LoginItemError, .appNotInApplications)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeLoginItemTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volumesLink = tempDir.appendingPathComponent("MountedVolumes")
        try FileManager.default.createSymbolicLink(
            at: volumesLink,
            withDestinationURL: URL(fileURLWithPath: "/Volumes")
        )
        let symlinkedManager = LoginItemManager(
            bundleURL: volumesLink.appendingPathComponent("Maskerade/Maskerade.app"),
            readStatus: { .notRegistered },
            registerService: { registerCalls += 1 },
            unregisterService: {},
            openSettings: {}
        )
        XCTAssertThrowsError(try symlinkedManager.setEnabled(true)) { error in
            XCTAssertEqual(error as? LoginItemError, .appNotInApplications)
        }

        XCTAssertEqual(registerCalls, 0)
    }

    @MainActor
    func testRegisterIsSkippedWhenAlreadyEnabledAndCalledOtherwise() throws {
        @MainActor
        final class State {
            var status: SMAppService.Status = .enabled
            var registerCalls = 0
        }
        let state = State()

        let manager = LoginItemManager(
            bundleURL: URL(fileURLWithPath: "/Applications/Maskerade.app"),
            readStatus: { state.status },
            registerService: { state.registerCalls += 1 },
            unregisterService: {},
            openSettings: {}
        )

        try manager.setEnabled(true)
        XCTAssertEqual(state.registerCalls, 0)

        for status in [SMAppService.Status.notRegistered, .requiresApproval, .notFound] {
            state.status = status
            try manager.setEnabled(true)
        }
        XCTAssertEqual(state.registerCalls, 3)
    }

    @MainActor
    func testUnregisterIsOnlyCalledWhenEnabledOrRequiresApproval() throws {
        @MainActor
        final class State {
            var status: SMAppService.Status = .notRegistered
            var unregisterCalls = 0
        }
        let state = State()

        let manager = LoginItemManager(
            bundleURL: URL(fileURLWithPath: "/Applications/Maskerade.app"),
            readStatus: { state.status },
            registerService: {},
            unregisterService: { state.unregisterCalls += 1 },
            openSettings: {}
        )

        state.status = .notRegistered
        try manager.setEnabled(false)
        XCTAssertEqual(state.unregisterCalls, 0)

        state.status = .notFound
        try manager.setEnabled(false)
        XCTAssertEqual(state.unregisterCalls, 0)

        state.status = .enabled
        try manager.setEnabled(false)
        XCTAssertEqual(state.unregisterCalls, 1)

        state.status = .requiresApproval
        try manager.setEnabled(false)
        XCTAssertEqual(state.unregisterCalls, 2)
    }

    @MainActor
    func testDefaultProtocolExtensionComputesIsEnabledAndRequiresApproval() {
        let stub = MinimalLoginItemStub(status: .notRegistered)
        XCTAssertFalse(stub.isEnabled)
        XCTAssertFalse(stub.requiresApproval)

        stub.status = .enabled
        XCTAssertTrue(stub.isEnabled)
        XCTAssertFalse(stub.requiresApproval)

        stub.status = .requiresApproval
        XCTAssertFalse(stub.isEnabled)
        XCTAssertTrue(stub.requiresApproval)

        stub.status = .notFound
        XCTAssertFalse(stub.isEnabled)
        XCTAssertFalse(stub.requiresApproval)
    }

    @MainActor
    func testOpenSystemSettingsInvokesServiceHook() {
        var openCalls = 0
        let manager = LoginItemManager(
            bundleURL: URL(fileURLWithPath: "/Applications/Maskerade.app"),
            readStatus: { .notRegistered },
            registerService: {},
            unregisterService: {},
            openSettings: { openCalls += 1 }
        )

        manager.openSystemSettings()
        XCTAssertEqual(openCalls, 1)
    }
}
