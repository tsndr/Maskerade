import AppKit
import CoreGraphics
import Foundation
import os
import ServiceManagement
import XCTest
@testable import Maskerade

private struct MockTestError: LocalizedError, Equatable, Sendable {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}

@MainActor
private final class MockDisplayInspector: DisplayInspecting {
    var displays: [DisplayProfile]
    var isMenuBarAutoHiddenOnDesktop: Bool
    var screensHaveSeparateSpaces: Bool
    var connectedDisplaysCallCount: Int = 0

    init(
        displays: [DisplayProfile] = [],
        isMenuBarAutoHiddenOnDesktop: Bool = false,
        screensHaveSeparateSpaces: Bool = true
    ) {
        self.displays = displays
        self.isMenuBarAutoHiddenOnDesktop = isMenuBarAutoHiddenOnDesktop
        self.screensHaveSeparateSpaces = screensHaveSeparateSpaces
    }

    func connectedDisplays() -> [DisplayProfile] {
        connectedDisplaysCallCount += 1
        return displays
    }

    func screen(for uuid: String) -> NSScreen? {
        nil
    }
}

private final class MockWallpaperRenderer: WallpaperRendering, Sendable {
    struct RenderCall: Equatable, Sendable {
        let sourceURL: URL
        let display: DisplayProfile
        let destinationURL: URL
    }

    private struct State: Sendable {
        var calls: [RenderCall] = []
        var defaultWasUpscaled: Bool = false
        var upscaledByUUID: [String: Bool] = [:]
        var errorsByUUID: [String: MockTestError] = [:]
        var onRender: (@Sendable (DisplayProfile, URL) -> Void)?
    }

    let cornerRadiusPoints: CGFloat
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(cornerRadiusPoints: CGFloat = DisplayProfile.defaultCornerRadiusPoints) {
        self.cornerRadiusPoints = cornerRadiusPoints
    }

    var renderCalls: [RenderCall] {
        state.withLock { $0.calls }
    }

    func configure(
        defaultWasUpscaled: Bool? = nil,
        upscaledByUUID: [String: Bool]? = nil,
        errorsByUUID: [String: MockTestError]? = nil,
        onRender: (@Sendable (DisplayProfile, URL) -> Void)?? = nil
    ) {
        state.withLock { state in
            if let defaultWasUpscaled {
                state.defaultWasUpscaled = defaultWasUpscaled
            }
            if let upscaledByUUID {
                state.upscaledByUUID = upscaledByUUID
            }
            if let errorsByUUID {
                state.errorsByUUID = errorsByUUID
            }
            if let onRender {
                state.onRender = onRender
            }
        }
    }

    private struct RenderInvocation: Sendable {
        let wasUpscaled: Bool
        let error: MockTestError?
        let onRender: (@Sendable (DisplayProfile, URL) -> Void)?
    }

    func render(
        sourceURL: URL,
        for display: DisplayProfile,
        to destinationURL: URL
    ) throws -> RenderResult {
        let invocation = state.withLock { state -> RenderInvocation in
            state.calls.append(
                RenderCall(
                    sourceURL: sourceURL,
                    display: display,
                    destinationURL: destinationURL
                )
            )
            let wasUpscaled = state.upscaledByUUID[display.uuid] ?? state.defaultWasUpscaled
            return RenderInvocation(
                wasUpscaled: wasUpscaled,
                error: state.errorsByUUID[display.uuid],
                onRender: state.onRender
            )
        }

        invocation.onRender?(display, destinationURL)

        if let error = invocation.error {
            throw error
        }

        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("rendered-\(display.uuid)-\(display.geometryKey(cornerRadiusPoints: cornerRadiusPoints))".utf8)
            .write(to: destinationURL, options: .atomic)

        return RenderResult(
            outputURL: destinationURL,
            pixelWidth: display.pixelWidth,
            pixelHeight: display.pixelHeight,
            wasUpscaled: invocation.wasUpscaled
        )
    }
}

private final class MockWallpaperApplier: WallpaperApplying, Sendable {
    struct ApplyCall: Equatable, Sendable {
        let displayAssignments: [String: DisplayWallpaperAssignment]
        let force: Bool
        let preferSmoothApply: Bool
        let activeSpaces: ActiveSpaceSnapshot?

        init(
            displayAssignments: [String: DisplayWallpaperAssignment],
            force: Bool,
            preferSmoothApply: Bool = false,
            activeSpaces: ActiveSpaceSnapshot? = nil
        ) {
            self.displayAssignments = displayAssignments
            self.force = force
            self.preferSmoothApply = preferSmoothApply
            self.activeSpaces = activeSpaces
        }

        var assignments: [String: URL] {
            displayAssignments.compactMapValues(\.primaryURL)
        }
    }

    private struct State: Sendable {
        var hasBackup: Bool = false
        var setsBackupOnApply: Bool = false
        var nextApplyMode: WallpaperApplyMode = .indexPlistUpdated
        var restoreError: MockTestError?
        var onRestore: (@Sendable () async -> Void)?
        var catchUpReturnUUIDs: Set<String> = []
        var applyCalls: [ApplyCall] = []
        var catchUpCalls: [ApplyCall] = []
        var activeSpaceCalls: [([String: URL], Bool)] = []
        var restoreCalls: Int = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var hasBackup: Bool {
        state.withLock { $0.hasBackup }
    }

    var applyCalls: [ApplyCall] {
        state.withLock { $0.applyCalls }
    }

    var catchUpCalls: [ApplyCall] {
        state.withLock { $0.catchUpCalls }
    }

    var activeSpaceCalls: [([String: URL], Bool)] {
        state.withLock { $0.activeSpaceCalls }
    }

    var restoreCalls: Int {
        state.withLock { $0.restoreCalls }
    }

    func configure(
        hasBackup: Bool? = nil,
        setsBackupOnApply: Bool? = nil,
        nextApplyMode: WallpaperApplyMode? = nil,
        restoreError: MockTestError?? = nil,
        onRestore: (@Sendable () async -> Void)?? = nil,
        catchUpReturnUUIDs: Set<String>? = nil
    ) {
        state.withLock { state in
            if let hasBackup {
                state.hasBackup = hasBackup
            }
            if let setsBackupOnApply {
                state.setsBackupOnApply = setsBackupOnApply
            }
            if let nextApplyMode {
                state.nextApplyMode = nextApplyMode
            }
            if let restoreError {
                state.restoreError = restoreError
            }
            if let onRestore {
                state.onRestore = onRestore
            }
            if let catchUpReturnUUIDs {
                state.catchUpReturnUUIDs = catchUpReturnUUIDs
            }
        }
    }

    func applyAllSpaces(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool,
        preferSmoothApply: Bool,
        activeSpaces: ActiveSpaceSnapshot?
    ) async -> WallpaperApplyMode {
        state.withLock { state in
            state.applyCalls.append(
                ApplyCall(
                    displayAssignments: assignments,
                    force: force,
                    preferSmoothApply: preferSmoothApply,
                    activeSpaces: activeSpaces
                )
            )
            if state.setsBackupOnApply {
                state.hasBackup = true
            }
            return state.nextApplyMode
        }
    }

    @MainActor
    @discardableResult
    func catchUpActiveSpace(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool
    ) -> Set<String> {
        state.withLock { state in
            state.catchUpCalls.append(ApplyCall(displayAssignments: assignments, force: force))
            return state.catchUpReturnUUIDs
        }
    }

    @MainActor
    @discardableResult
    func applyActiveSpace(assignments: [String: URL], force: Bool) -> Set<String> {
        state.withLock { state in
            state.activeSpaceCalls.append((assignments, force))
        }
        return []
    }

    func restoreBackup() async throws {
        let onRestore = state.withLock { state -> (@Sendable () async -> Void)? in
            state.restoreCalls += 1
            return state.onRestore
        }
        if let onRestore {
            await onRestore()
        }
        let error: MockTestError? = state.withLock { state in
            if let restoreError = state.restoreError {
                return restoreError
            }
            state.hasBackup = false
            return nil
        }
        if let error {
            throw error
        }
    }
}

@MainActor
private final class MockLoginItemManager: LoginItemManaging {
    private var _status: SMAppService.Status = .notRegistered
    var statusReadCount: Int = 0
    var status: SMAppService.Status {
        get {
            statusReadCount += 1
            return _status
        }
        set {
            _status = newValue
        }
    }
    var resultStatusOnEnable: SMAppService.Status = .enabled
    var errorToThrow: Error?
    var setEnabledCalls: [Bool] = []
    var openSettingsCalls: Int = 0

    func setEnabled(_ enabled: Bool) throws {
        setEnabledCalls.append(enabled)
        if let errorToThrow {
            throw errorToThrow
        }
        status = enabled ? resultStatusOnEnable : .notRegistered
    }

    func openSystemSettings() {
        openSettingsCalls += 1
    }
}

final class WallpaperCoordinatorTests: XCTestCase {
    @MainActor
    private final class CoordinatorHarness {
        let suiteName: String
        let userDefaults: UserDefaults
        let tempDir: URL
        let store: SourceStore
        let inspector: MockDisplayInspector
        let renderer: MockWallpaperRenderer
        let applier: MockWallpaperApplier
        let loginItemManager: MockLoginItemManager
        let coordinator: WallpaperCoordinator

        init(
            suiteName: String,
            userDefaults: UserDefaults,
            tempDir: URL,
            store: SourceStore,
            inspector: MockDisplayInspector,
            renderer: MockWallpaperRenderer,
            applier: MockWallpaperApplier,
            loginItemManager: MockLoginItemManager,
            coordinator: WallpaperCoordinator
        ) {
            self.suiteName = suiteName
            self.userDefaults = userDefaults
            self.tempDir = tempDir
            self.store = store
            self.inspector = inspector
            self.renderer = renderer
            self.applier = applier
            self.loginItemManager = loginItemManager
            self.coordinator = coordinator
        }

        func cleanup() {
            coordinator.stop()
            userDefaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    @MainActor
    private func makeHarness(
        displays: [DisplayProfile] = [],
        isMenuBarAutoHiddenOnDesktop: Bool = false
    ) throws -> CoordinatorHarness {
        let suiteName = "dev.tsndr.maskerade.tests.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let store = SourceStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let inspector = MockDisplayInspector(
            displays: displays,
            isMenuBarAutoHiddenOnDesktop: isMenuBarAutoHiddenOnDesktop
        )
        let renderer = MockWallpaperRenderer()
        let applier = MockWallpaperApplier()
        let loginItemManager = MockLoginItemManager()
        let coordinator = WallpaperCoordinator(
            sourceStore: store,
            renderer: renderer,
            applier: applier,
            displayInspector: inspector,
            loginItemManager: loginItemManager,
            userDefaults: userDefaults
        )

        return CoordinatorHarness(
            suiteName: suiteName,
            userDefaults: userDefaults,
            tempDir: tempDir,
            store: store,
            inspector: inspector,
            renderer: renderer,
            applier: applier,
            loginItemManager: loginItemManager,
            coordinator: coordinator
        )
    }

    @MainActor
    private func seedStoredSource(
        in harness: CoordinatorHarness,
        fileName: String = "wallpaper.png"
    ) async throws -> SourceWallpaper {
        let imageURL = harness.tempDir.appendingPathComponent(fileName)
        try TestHelpers.writePNG(to: imageURL)
        let saved = try harness.store.saveSource(from: imageURL)
        await loadSavedSourceWithoutRunningInitialReconcile(into: harness.coordinator)
        return saved
    }

    @MainActor
    private func loadSavedSourceWithoutRunningInitialReconcile(into coordinator: WallpaperCoordinator) async {
        coordinator.start()
        coordinator.stop()
        await Task(priority: .low) { @MainActor in }.value
    }

    // MARK: - Preferences & Simple Actions

    @MainActor
    func testHideMenuBarIconDefaultsToFalsePersistsAndTurnsBackOffAfterReopen() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }

        XCTAssertFalse(harness.coordinator.hideMenuBarIcon)
        XCTAssertTrue(harness.coordinator.isMenuBarIconVisible)

        harness.coordinator.hideMenuBarIcon = true
        XCTAssertTrue(harness.coordinator.hideMenuBarIcon)
        XCTAssertFalse(harness.coordinator.isMenuBarIconVisible)
        XCTAssertEqual(
            harness.userDefaults.object(forKey: WallpaperCoordinator.hideMenuBarIconKey) as? Bool,
            true
        )

        let reloaded = WallpaperCoordinator(
            sourceStore: harness.store,
            renderer: harness.renderer,
            applier: harness.applier,
            displayInspector: harness.inspector,
            loginItemManager: harness.loginItemManager,
            userDefaults: harness.userDefaults
        )
        defer { reloaded.stop() }

        XCTAssertTrue(reloaded.hideMenuBarIcon)
        XCTAssertFalse(reloaded.isMenuBarIconVisible)

        reloaded.handleAppReopen()
        XCTAssertFalse(reloaded.hideMenuBarIcon)
        XCTAssertTrue(reloaded.isMenuBarIconVisible)
        XCTAssertEqual(
            harness.userDefaults.object(forKey: WallpaperCoordinator.hideMenuBarIconKey) as? Bool,
            false
        )
    }

    @MainActor
    func testDismissStatusMessageAndReportDropError() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }

        XCTAssertNil(harness.coordinator.statusMessage)

        harness.coordinator.reportDropError("Only image files are supported.")
        XCTAssertEqual(harness.coordinator.statusMessage, "Only image files are supported.")

        harness.coordinator.dismissStatusMessage()
        XCTAssertNil(harness.coordinator.statusMessage)
    }

    @MainActor
    func testToggleDisplayScopeHandlesSingleDisplayMultiDisplayAndExistingOverride() async throws {
        let displayA = TestHelpers.makeDisplay(id: 1, uuid: "DISP-A", name: "Built-in", isBuiltIn: true)
        let displayB = TestHelpers.makeDisplay(id: 2, uuid: "DISP-B", name: "Studio Display")

        let harness = try makeHarness(displays: [displayA])
        defer { harness.cleanup() }

        // Single display without an override is a no-op.
        harness.coordinator.refreshPopoverState()
        XCTAssertEqual(harness.coordinator.selectedScope, .allDisplays)
        harness.coordinator.toggleDisplayScope(displayA.uuid)
        XCTAssertEqual(harness.coordinator.selectedScope, .allDisplays)

        // Multi-display toggles between .allDisplays and .display(uuid).
        harness.inspector.displays = [displayA, displayB]
        harness.coordinator.refreshPopoverState()

        harness.coordinator.toggleDisplayScope(displayB.uuid)
        XCTAssertEqual(harness.coordinator.selectedScope, .display(uuid: displayB.uuid))

        harness.coordinator.toggleDisplayScope(displayA.uuid)
        XCTAssertEqual(harness.coordinator.selectedScope, .display(uuid: displayA.uuid))

        harness.coordinator.toggleDisplayScope(displayA.uuid)
        XCTAssertEqual(harness.coordinator.selectedScope, .allDisplays)

        // Single display with an existing override can still toggle its scope.
        let imgURL = harness.tempDir.appendingPathComponent("override.png")
        try TestHelpers.writePNG(to: imgURL, r: 0.7, g: 0.2, b: 0.3)
        harness.coordinator.importWallpapers(
            from: [imgURL],
            append: false,
            for: .display(uuid: displayA.uuid)
        )
        await TestHelpers.assertEventually("Override import should complete") {
            !harness.coordinator.isSyncing && harness.coordinator.hasOverride(for: displayA.uuid)
        }

        harness.inspector.displays = [displayA]
        harness.coordinator.refreshPopoverState()
        XCTAssertEqual(harness.coordinator.displays.count, 1)
        XCTAssertEqual(harness.coordinator.selectedScope, .allDisplays)

        harness.coordinator.toggleDisplayScope(displayA.uuid)
        XCTAssertEqual(harness.coordinator.selectedScope, .display(uuid: displayA.uuid))

        harness.coordinator.toggleDisplayScope(displayA.uuid)
        XCTAssertEqual(harness.coordinator.selectedScope, .allDisplays)
    }

    // MARK: - Reconciliation & Rendering Flows

    @MainActor
    func testReconcileFirstRenderAcrossMultipleDisplaysAppliesAndPrunesStaleFiles() async throws {
        let builtIn = TestHelpers.makeDisplay(
            id: 1,
            uuid: "DISP-BUILTIN",
            name: "Built-in Retina",
            width: 3456,
            height: 2234,
            scale: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )
        let external = TestHelpers.makeDisplay(
            id: 2,
            uuid: "DISP-EXTERNAL",
            name: "Studio Display",
            width: 5120,
            height: 2880,
            scale: 2.0,
            menuBarHeightPx: 50,
            isBuiltIn: false
        )

        let harness = try makeHarness(displays: [builtIn, external])
        defer { harness.cleanup() }

        harness.renderer.configure(upscaledByUUID: [
            builtIn.uuid: false,
            external.uuid: true,
        ])
        harness.applier.configure(setsBackupOnApply: true)

        let source = try await seedStoredSource(in: harness)

        let staleOldHashURL = harness.store.renderedDirectory
            .appendingPathComponent("deadbeef_3456x2234_s2_b74_r16.3.png")
        let disconnectedDisplayURL = harness.store.renderedDirectory
            .appendingPathComponent("\(source.sha256Prefix)_1920x1080_s1_b30_r16.3.png")
        try Data("old-hash".utf8).write(to: staleOldHashURL)
        try Data("disconnected-display".utf8).write(to: disconnectedDisplayURL)

        await harness.coordinator.reconcile(force: false)

        let expectedBuiltInURL = harness.store.renderedURL(
            for: source,
            display: builtIn,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )
        let expectedExternalURL = harness.store.renderedURL(
            for: source,
            display: external,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )

        XCTAssertEqual(harness.renderer.renderCalls.count, 2)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertEqual(harness.applier.applyCalls[0].force, false)
        XCTAssertEqual(
            harness.applier.applyCalls[0].assignments,
            [
                builtIn.uuid: expectedBuiltInURL,
                external.uuid: expectedExternalURL,
            ]
        )
        XCTAssertEqual(harness.coordinator.displayStates[builtIn.uuid], .applied(wasUpscaled: false))
        XCTAssertEqual(harness.coordinator.displayStates[external.uuid], .applied(wasUpscaled: true))
        XCTAssertFalse(harness.coordinator.isSyncing)
        XCTAssertFalse(harness.coordinator.isFallbackMode)
        XCTAssertNil(harness.coordinator.statusMessage)
        XCTAssertTrue(harness.coordinator.hasBackup)

        await TestHelpers.assertEventually("Stale hash render should be pruned") {
            !FileManager.default.fileExists(atPath: staleOldHashURL.path)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: disconnectedDisplayURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedBuiltInURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedExternalURL.path))
    }

    @MainActor
    func testClamshellDisconnectAndReconnectPreservesCachedRenderAndUpscaledFlag() async throws {
        let builtIn = TestHelpers.makeDisplay(
            id: 1,
            uuid: "DISP-BUILTIN",
            name: "Built-in Retina",
            width: 3456,
            height: 2234,
            scale: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )
        let external = TestHelpers.makeDisplay(
            id: 2,
            uuid: "DISP-EXTERNAL",
            name: "Studio Display",
            width: 5120,
            height: 2880,
            scale: 2.0,
            menuBarHeightPx: 50,
            isBuiltIn: false
        )

        let harness = try makeHarness(displays: [builtIn, external])
        defer { harness.cleanup() }

        harness.renderer.configure(upscaledByUUID: [
            builtIn.uuid: true,
            external.uuid: false,
        ])
        let source = try await seedStoredSource(in: harness)

        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.renderer.renderCalls.count, 2)

        let builtInURL = harness.store.renderedURL(
            for: source,
            display: builtIn,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )
        let externalURL = harness.store.renderedURL(
            for: source,
            display: external,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )

        // Enter clamshell mode (built-in display disappears) and trigger a reconcile that prunes.
        harness.inspector.displays = [external]
        await harness.coordinator.reconcile(force: true)
        XCTAssertEqual(harness.renderer.renderCalls.count, 3)

        // Yield briefly to allow background pruning task to complete.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(FileManager.default.fileExists(atPath: builtInURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalURL.path))

        // Re-open lid: built-in display reconnects with a cache hit and keeps its upscaled flag.
        harness.inspector.displays = [builtIn, external]
        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.renderer.renderCalls.count, 3)
        XCTAssertEqual(harness.coordinator.displayStates[builtIn.uuid], .applied(wasUpscaled: true))
        XCTAssertEqual(harness.coordinator.displayStates[external.uuid], .applied(wasUpscaled: false))
    }

    @MainActor
    func testReconcileDeduplicatesRenderForDualIdenticalMonitors() async throws {
        let left = TestHelpers.makeDisplay(
            id: 10,
            uuid: "MON-LEFT",
            name: "Studio Display 1",
            width: 5120,
            height: 2880,
            scale: 2.0,
            menuBarHeightPx: 50
        )
        let right = TestHelpers.makeDisplay(
            id: 11,
            uuid: "MON-RIGHT",
            name: "Studio Display 2",
            width: 5120,
            height: 2880,
            scale: 2.0,
            menuBarHeightPx: 50
        )

        let harness = try makeHarness(displays: [left, right])
        defer { harness.cleanup() }

        harness.renderer.configure(defaultWasUpscaled: true)
        let source = try await seedStoredSource(in: harness)

        await harness.coordinator.reconcile(force: false)

        let expectedURL = harness.store.renderedURL(
            for: source,
            display: left,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )
        XCTAssertEqual(
            expectedURL,
            harness.store.renderedURL(
                for: source,
                display: right,
                cornerRadiusPoints: harness.renderer.cornerRadiusPoints
            )
        )
        XCTAssertEqual(harness.renderer.renderCalls.count, 1)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertEqual(
            harness.applier.applyCalls[0].assignments,
            [
                left.uuid: expectedURL,
                right.uuid: expectedURL,
            ]
        )
        XCTAssertEqual(harness.coordinator.displayStates[left.uuid], .applied(wasUpscaled: true))
        XCTAssertEqual(harness.coordinator.displayStates[right.uuid], .applied(wasUpscaled: true))
        XCTAssertFalse(harness.coordinator.isSyncing)
    }

    @MainActor
    func testReconcileCacheHitSkipsRenderingAndPreservesUpscaledFlagAcrossFreshCoordinator() async throws {
        let primary = TestHelpers.makeDisplay(id: 1, uuid: "DISP-A", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)
        let secondary = TestHelpers.makeDisplay(id: 2, uuid: "DISP-B", width: 2560, height: 1440, scale: 2.0, menuBarHeightPx: 48)

        let harness = try makeHarness(displays: [primary, secondary])
        defer { harness.cleanup() }

        harness.renderer.configure(upscaledByUUID: [
            primary.uuid: true,
            secondary.uuid: false,
        ])
        _ = try await seedStoredSource(in: harness)

        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.renderer.renderCalls.count, 2)
        XCTAssertEqual(harness.coordinator.displayStates[primary.uuid], .applied(wasUpscaled: true))
        XCTAssertEqual(harness.coordinator.displayStates[secondary.uuid], .applied(wasUpscaled: false))

        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.renderer.renderCalls.count, 2)
        XCTAssertEqual(harness.coordinator.displayStates[primary.uuid], .applied(wasUpscaled: true))
        XCTAssertEqual(harness.coordinator.displayStates[secondary.uuid], .applied(wasUpscaled: false))

        let freshRenderer = MockWallpaperRenderer()
        let freshApplier = MockWallpaperApplier()
        let freshCoordinator = WallpaperCoordinator(
            sourceStore: harness.store,
            renderer: freshRenderer,
            applier: freshApplier,
            displayInspector: harness.inspector,
            loginItemManager: harness.loginItemManager,
            userDefaults: harness.userDefaults
        )
        defer { freshCoordinator.stop() }

        await loadSavedSourceWithoutRunningInitialReconcile(into: freshCoordinator)
        await freshCoordinator.reconcile(force: false)

        XCTAssertEqual(freshRenderer.renderCalls.count, 0)
        XCTAssertEqual(freshApplier.applyCalls.count, 1)
        XCTAssertEqual(freshCoordinator.displayStates[primary.uuid], .applied(wasUpscaled: true))
        XCTAssertEqual(freshCoordinator.displayStates[secondary.uuid], .applied(wasUpscaled: false))
    }

    @MainActor
    func testReconcilePartialRenderFailureAppliesSucceededDisplayAndMarksFailedDisplay() async throws {
        let goodDisplay = TestHelpers.makeDisplay(id: 1, uuid: "DISP-OK", width: 3456, height: 2234, scale: 2.0, menuBarHeightPx: 74)
        let badDisplay = TestHelpers.makeDisplay(id: 2, uuid: "DISP-BAD", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)

        let harness = try makeHarness(displays: [goodDisplay, badDisplay])
        defer { harness.cleanup() }

        harness.renderer.configure(errorsByUUID: [
            badDisplay.uuid: MockTestError("Failed to decode image"),
        ])
        let source = try await seedStoredSource(in: harness)

        await harness.coordinator.reconcile(force: false)

        let expectedGoodURL = harness.store.renderedURL(
            for: source,
            display: goodDisplay,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertEqual(harness.applier.applyCalls[0].assignments, [goodDisplay.uuid: expectedGoodURL])
        XCTAssertEqual(harness.coordinator.displayStates[goodDisplay.uuid], .applied(wasUpscaled: false))
        XCTAssertEqual(harness.coordinator.displayStates[badDisplay.uuid], .failed("Failed to decode image"))
        XCTAssertEqual(harness.coordinator.statusMessage, "Failed to decode image")
        XCTAssertFalse(harness.coordinator.isFallbackMode)
        XCTAssertFalse(harness.coordinator.isSyncing)
    }

    @MainActor
    func testReconcileAllRendersFailingResetsFallbackMode() async throws {
        let primary = TestHelpers.makeDisplay(id: 1, uuid: "DISP-A", width: 3456, height: 2234, scale: 2.0, menuBarHeightPx: 74)
        let secondary = TestHelpers.makeDisplay(id: 2, uuid: "DISP-B", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)

        let harness = try makeHarness(displays: [primary, secondary])
        defer { harness.cleanup() }

        harness.applier.configure(
            nextApplyMode: .workspaceFallback(reason: "Index.plist locked", failedDisplayUUIDs: [])
        )
        _ = try await seedStoredSource(in: harness)

        await harness.coordinator.reconcile(force: false)
        XCTAssertTrue(harness.coordinator.isFallbackMode)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)

        harness.renderer.configure(errorsByUUID: [
            primary.uuid: MockTestError("Primary render failed"),
            secondary.uuid: MockTestError("Secondary render failed"),
        ])

        await harness.coordinator.reconcile(force: true)

        XCTAssertFalse(harness.coordinator.isFallbackMode)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertEqual(harness.coordinator.displayStates[primary.uuid], .failed("Primary render failed"))
        XCTAssertEqual(harness.coordinator.displayStates[secondary.uuid], .failed("Secondary render failed"))
        XCTAssertNotNil(harness.coordinator.statusMessage)
    }

    @MainActor
    func testReconcileWorkspaceFallbackMarksFailedDisplaysAndPreservesRenderErrors() async throws {
        let appliedDisplay = TestHelpers.makeDisplay(id: 1, uuid: "DISP-APPLIED", width: 3456, height: 2234, scale: 2.0, menuBarHeightPx: 74)
        let fallbackFailedDisplay = TestHelpers.makeDisplay(id: 2, uuid: "DISP-FALLBACK-FAIL", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)
        let renderFailedDisplay = TestHelpers.makeDisplay(id: 3, uuid: "DISP-RENDER-FAIL", width: 2560, height: 1440, scale: 2.0, menuBarHeightPx: 48)

        let harness = try makeHarness(displays: [appliedDisplay, fallbackFailedDisplay, renderFailedDisplay])
        defer { harness.cleanup() }

        harness.renderer.configure(errorsByUUID: [
            renderFailedDisplay.uuid: MockTestError("Render failed"),
        ])
        harness.applier.configure(
            nextApplyMode: .workspaceFallback(
                reason: "Index.plist permission denied",
                failedDisplayUUIDs: [fallbackFailedDisplay.uuid]
            )
        )
        _ = try await seedStoredSource(in: harness)

        await harness.coordinator.reconcile(force: false)

        XCTAssertTrue(harness.coordinator.isFallbackMode)
        XCTAssertEqual(harness.coordinator.displayStates[appliedDisplay.uuid], .applied(wasUpscaled: false))
        XCTAssertEqual(
            harness.coordinator.displayStates[fallbackFailedDisplay.uuid],
            .failed("Index.plist permission denied")
        )
        XCTAssertEqual(
            harness.coordinator.displayStates[renderFailedDisplay.uuid],
            .failed("Render failed")
        )
        XCTAssertEqual(
            harness.coordinator.statusMessage,
            "Render failed (Active Space fallback: Index.plist permission denied)"
        )

        harness.renderer.configure(errorsByUUID: [:])
        harness.applier.configure(
            nextApplyMode: .workspaceFallback(
                reason: "WallpaperAgent unavailable",
                failedDisplayUUIDs: [fallbackFailedDisplay.uuid]
            )
        )

        await harness.coordinator.reconcile(force: false)

        XCTAssertTrue(harness.coordinator.isFallbackMode)
        XCTAssertEqual(harness.coordinator.displayStates[appliedDisplay.uuid], .applied(wasUpscaled: false))
        XCTAssertEqual(harness.coordinator.displayStates[renderFailedDisplay.uuid], .applied(wasUpscaled: false))
        XCTAssertEqual(
            harness.coordinator.displayStates[fallbackFailedDisplay.uuid],
            .failed("WallpaperAgent unavailable")
        )
        XCTAssertEqual(
            harness.coordinator.statusMessage,
            "Active Space fallback: WallpaperAgent unavailable"
        )
    }

    @MainActor
    func testReconcileApplyFailureMarksAllDisplaysFailedAndDoesNotEnterFallbackMode() async throws {
        let primary = TestHelpers.makeDisplay(id: 1, uuid: "DISP-A", width: 3456, height: 2234, scale: 2.0, menuBarHeightPx: 74)
        let secondary = TestHelpers.makeDisplay(id: 2, uuid: "DISP-B", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)

        let harness = try makeHarness(displays: [primary, secondary])
        defer { harness.cleanup() }

        let reason = "Failed to create wallpaper store backup at /tmp/Index.plist.bak: Permission denied"
        harness.applier.configure(
            hasBackup: false,
            nextApplyMode: .failed(reason: reason)
        )
        _ = try await seedStoredSource(in: harness)

        await harness.coordinator.reconcile(force: false)

        XCTAssertFalse(harness.coordinator.isFallbackMode)
        XCTAssertFalse(harness.coordinator.hasBackup)
        XCTAssertEqual(harness.coordinator.displayStates[primary.uuid], .failed(reason))
        XCTAssertEqual(harness.coordinator.displayStates[secondary.uuid], .failed(reason))
        XCTAssertEqual(harness.coordinator.statusMessage, reason)
    }

    @MainActor
    func testFullScreenZeroMenuBarProtectionPreservesCachedHeightAndHonorsAutoHide() async throws {
        let desktopDisplay = TestHelpers.makeDisplay(
            id: 1,
            uuid: "DISP-EXT",
            width: 5120,
            height: 2880,
            scale: 2.0,
            menuBarHeightPx: 50
        )

        let harness = try makeHarness(displays: [desktopDisplay], isMenuBarAutoHiddenOnDesktop: false)
        defer { harness.cleanup() }

        _ = try await seedStoredSource(in: harness)

        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.renderer.renderCalls.count, 1)
        XCTAssertEqual(harness.renderer.renderCalls[0].display.menuBarHeightPx, 50)
        let firstAssignedURL = try XCTUnwrap(harness.applier.applyCalls.last?.assignments[desktopDisplay.uuid])
        XCTAssertTrue(firstAssignedURL.lastPathComponent.contains("_b50_"))

        // Transient 0 px report preserves cached 50 px bar, and unseen 0 px displays are skipped.
        let fullScreenReport = desktopDisplay.withMenuBarHeightPx(0)
        let unseenFullScreen = TestHelpers.makeDisplay(
            id: 2,
            uuid: "DISP-UNSEEN",
            width: 2560,
            height: 1440,
            scale: 2.0,
            menuBarHeightPx: 0
        )
        harness.inspector.displays = [fullScreenReport, unseenFullScreen]

        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.coordinator.displays.first?.menuBarHeightPx, 50)
        XCTAssertEqual(harness.renderer.renderCalls.count, 1)
        let protectedAssignedURL = try XCTUnwrap(harness.applier.applyCalls.last?.assignments[desktopDisplay.uuid])
        XCTAssertEqual(protectedAssignedURL, firstAssignedURL)
        XCTAssertFalse(protectedAssignedURL.lastPathComponent.contains("_b0_"))
        XCTAssertNil(harness.applier.applyCalls.last?.assignments[unseenFullScreen.uuid])
        XCTAssertEqual(harness.coordinator.displayStates[unseenFullScreen.uuid], .idle)

        // When menu bar auto-hide is enabled on desktop, 0 px is honored normally.
        harness.inspector.isMenuBarAutoHiddenOnDesktop = true
        harness.inspector.displays = [fullScreenReport]

        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.coordinator.displays.first?.menuBarHeightPx, 0)
        XCTAssertEqual(harness.renderer.renderCalls.count, 2)
        XCTAssertEqual(harness.renderer.renderCalls[1].display.menuBarHeightPx, 0)
        let autoHiddenAssignedURL = try XCTUnwrap(harness.applier.applyCalls.last?.assignments[desktopDisplay.uuid])
        XCTAssertTrue(autoHiddenAssignedURL.lastPathComponent.contains("_b0_"))
        XCTAssertEqual(harness.coordinator.displayStates[desktopDisplay.uuid], .applied(wasUpscaled: false))
    }

    @MainActor
    func testSyncEngineCatchUpActiveSpaceReturnsNeedsReconcileWhenRenderedCacheMissing() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-MAIN", menuBarHeightPx: 74)
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        let imgURL = harness.tempDir.appendingPathComponent("catchup.png")
        try TestHelpers.writePNG(to: imgURL)
        let saved = try harness.store.saveSource(from: imgURL)
        let library = harness.store.loadLibrary()

        let engine = WallpaperSyncEngine(
            sourceStore: harness.store,
            renderer: harness.renderer,
            applier: harness.applier,
            userDefaults: harness.userDefaults
        )
        defer { engine.stop() }

        // Missing rendered cache file requests a reconcile.
        let missingResult = await engine.catchUpActiveSpace(
            library: library,
            reconcilableDisplays: [display],
            isFallbackMode: false
        )
        XCTAssertEqual(missingResult, .needsReconcile)
        XCTAssertTrue(harness.applier.catchUpCalls.isEmpty)

        // Once the rendered cache file exists, catchUpActiveSpace applies it and reports up-to-date.
        let renderedURL = harness.store.renderedURL(
            for: saved,
            display: display,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )
        try FileManager.default.createDirectory(
            at: renderedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("cached".utf8).write(to: renderedURL)

        let presentResult = await engine.catchUpActiveSpace(
            library: library,
            reconcilableDisplays: [display],
            isFallbackMode: false
        )
        XCTAssertEqual(presentResult, .upToDate)
        XCTAssertEqual(harness.applier.catchUpCalls.count, 1)
        XCTAssertEqual(harness.applier.catchUpCalls[0].assignments, [display.uuid: renderedURL])
    }

    @MainActor
    func testActiveSpaceChangeTriggersReconcileWhenRenderedCacheMissingAfterExitingFullScreen() async throws {
        try XCTSkipIf(
            DisplayMonitor.isCurrentSessionScreenLocked(),
            "Requires unlocked session for DisplayMonitor notification delivery"
        )

        let desktopDisplay = TestHelpers.makeDisplay(id: 1, uuid: "DISP-FS", menuBarHeightPx: 74)
        let fullScreenDisplay = desktopDisplay.withMenuBarHeightPx(0)
        let harness = try makeHarness(displays: [fullScreenDisplay], isMenuBarAutoHiddenOnDesktop: false)
        defer { harness.cleanup() }

        let imgURL = harness.tempDir.appendingPathComponent("fs-exit.png")
        try TestHelpers.writePNG(to: imgURL)
        let source = try harness.store.saveSource(from: imgURL)

        harness.coordinator.start()
        await TestHelpers.assertEventually("Initial reconcile should skip unseen full-screen display") {
            harness.coordinator.displayStates[desktopDisplay.uuid] == .idle
                && !harness.coordinator.isSyncing
        }
        XCTAssertTrue(harness.renderer.renderCalls.isEmpty)
        XCTAssertTrue(harness.applier.applyCalls.isEmpty)

        // Exit full-screen without a screen-parameter change; active space switch should trigger reconcile.
        harness.inspector.displays = [desktopDisplay]
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )

        let expectedURL = harness.store.renderedURL(
            for: source,
            display: desktopDisplay,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )
        await TestHelpers.assertEventually(
            "Exiting full-screen active space change should render and apply missing cache file",
            timeout: .seconds(3)
        ) {
            harness.applier.applyCalls.count == 1
                && harness.coordinator.displayStates[desktopDisplay.uuid] == .applied(wasUpscaled: false)
        }
        XCTAssertEqual(harness.renderer.renderCalls.count, 1)
        XCTAssertEqual(harness.renderer.renderCalls[0].display.menuBarHeightPx, 74)
        XCTAssertEqual(harness.applier.applyCalls[0].assignments, [desktopDisplay.uuid: expectedURL])
    }

    @MainActor
    func testSelectSourceValidImageSavesAndReconcilesAndInvalidImagePreservesPreviousSource() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-MAIN")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        let validURL = harness.tempDir.appendingPathComponent("valid.png")
        try TestHelpers.writePNG(to: validURL)

        let corruptURL = harness.tempDir.appendingPathComponent("corrupt.png")
        try Data("not-a-valid-png-image".utf8).write(to: corruptURL)

        harness.coordinator.selectSource(url: validURL)

        await TestHelpers.assertEventually("Valid source should save and reconcile") {
            harness.coordinator.sourceWallpaper?.originalFileName == "valid.png"
                && !harness.coordinator.isSyncing
                && harness.coordinator.displayStates[display.uuid] == .applied(wasUpscaled: false)
        }
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertNil(harness.coordinator.statusMessage)

        let previousSource = try XCTUnwrap(harness.coordinator.sourceWallpaper)

        harness.coordinator.selectSource(url: corruptURL)

        await TestHelpers.assertEventually("Corrupt image should surface an error") {
            !harness.coordinator.isSyncing && harness.coordinator.statusMessage != nil
        }
        XCTAssertFalse(harness.coordinator.isSyncing)
        XCTAssertEqual(harness.coordinator.sourceWallpaper, previousSource)
        XCTAssertEqual(harness.store.loadCurrentSource(), previousSource)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertTrue(harness.coordinator.statusMessage?.hasPrefix("Could not load image:") == true)
    }

    @MainActor
    func testImportWallpapersAppendFlowAndPartialSkipBanner() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-MAIN")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        let img1 = harness.tempDir.appendingPathComponent("first.png")
        let img2 = harness.tempDir.appendingPathComponent("second.png")
        let img3 = harness.tempDir.appendingPathComponent("third.png")
        let bad1 = harness.tempDir.appendingPathComponent("corrupt1.png")
        let bad2 = harness.tempDir.appendingPathComponent("corrupt2.png")
        try TestHelpers.writePNG(to: img1, r: 0.1, g: 0.2, b: 0.9)
        try TestHelpers.writePNG(to: img2, r: 0.9, g: 0.2, b: 0.1)
        try TestHelpers.writePNG(to: img3, r: 0.1, g: 0.8, b: 0.2)
        try Data("invalid-image-1".utf8).write(to: bad1)
        try Data("invalid-image-2".utf8).write(to: bad2)

        harness.coordinator.importWallpapers(from: [img1], append: false, for: .allDisplays)
        await TestHelpers.assertEventually("Initial import should complete") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 1
        }
        XCTAssertEqual(harness.coordinator.library.defaultPlaylist.assetIDs.count, 1)
        XCTAssertNil(harness.coordinator.statusMessage)
        let firstAssetID = try XCTUnwrap(harness.coordinator.library.defaultPlaylist.assetIDs.first)

        harness.coordinator.importWallpapers(
            from: [img2, bad1, img3, bad2],
            append: true,
            for: .allDisplays
        )
        await TestHelpers.assertEventually("Append import with partial skips should complete") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 2
        }

        XCTAssertEqual(harness.coordinator.library.defaultPlaylist.assetIDs.count, 3)
        XCTAssertEqual(harness.coordinator.library.defaultPlaylist.assetIDs.first, firstAssetID)
        XCTAssertTrue(harness.coordinator.statusMessage?.hasPrefix("Skipped 2 item(s): ") == true)
        guard case let .shuffle(urls, _) = harness.applier.applyCalls[1].displayAssignments[display.uuid] else {
            XCTFail("Expected appended playlist to apply as shuffle assignment")
            return
        }
        XCTAssertEqual(urls.count, 3)

        // Appending an already-present image deduplicates and clears the prior skip warning.
        harness.coordinator.importWallpapers(from: [img1], append: true, for: .allDisplays)
        await TestHelpers.assertEventually("Duplicate append import should complete") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 3
        }
        XCTAssertEqual(harness.coordinator.library.defaultPlaylist.assetIDs.count, 3)
        XCTAssertNil(harness.coordinator.statusMessage)
    }

    @MainActor
    func testRestoreOriginalWallpapersAndClearWallpaperResetState() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-MAIN")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        harness.renderer.configure(defaultWasUpscaled: true)
        harness.applier.configure(setsBackupOnApply: true)

        let source = try await seedStoredSource(in: harness)
        await harness.coordinator.reconcile(force: false)
        XCTAssertTrue(harness.coordinator.hasBackup)
        XCTAssertTrue(harness.coordinator.canReset)
        XCTAssertEqual(harness.coordinator.sourceWallpaper, source)
        XCTAssertNotNil(harness.userDefaults.object(forKey: WallpaperCoordinator.upscaledFlagsKey))

        await harness.coordinator.restoreOriginalWallpapers()

        XCTAssertEqual(harness.applier.restoreCalls, 1)
        XCTAssertNil(harness.store.loadCurrentSource())
        XCTAssertNil(harness.coordinator.sourceWallpaper)
        XCTAssertNil(harness.coordinator.previewImage)
        XCTAssertEqual(harness.coordinator.displayStates[display.uuid], .idle)
        XCTAssertFalse(harness.coordinator.hasBackup)
        XCTAssertFalse(harness.coordinator.canReset)
        XCTAssertFalse(harness.coordinator.isFallbackMode)
        XCTAssertFalse(harness.coordinator.isSyncing)
        XCTAssertNil(harness.coordinator.statusMessage)
        XCTAssertNil(harness.userDefaults.object(forKey: WallpaperCoordinator.upscaledFlagsKey))

        // Re-apply and verify clearWallpaper resets state without calling restoreBackup.
        harness.applier.configure(
            hasBackup: true,
            nextApplyMode: .workspaceFallback(reason: "Temporary fallback", failedDisplayUUIDs: [])
        )
        _ = try await seedStoredSource(in: harness, fileName: "second.png")
        await harness.coordinator.reconcile(force: false)
        XCTAssertTrue(harness.coordinator.isFallbackMode)
        XCTAssertTrue(harness.coordinator.canReset)

        harness.coordinator.clearWallpaper()

        XCTAssertEqual(harness.applier.restoreCalls, 1)
        XCTAssertNil(harness.store.loadCurrentSource())
        XCTAssertNil(harness.coordinator.sourceWallpaper)
        XCTAssertNil(harness.coordinator.previewImage)
        XCTAssertEqual(harness.coordinator.displayStates[display.uuid], .idle)
        XCTAssertFalse(harness.coordinator.isFallbackMode)
        XCTAssertFalse(harness.coordinator.isSyncing)
        XCTAssertNil(harness.coordinator.statusMessage)
        XCTAssertNil(harness.userDefaults.object(forKey: WallpaperCoordinator.upscaledFlagsKey))
        // Backup still exists on disk, so Reset stays available to restore original wallpapers.
        XCTAssertTrue(harness.coordinator.canReset)

        // Restore failure surfaces status message while keeping backup and canReset available.
        harness.applier.configure(hasBackup: true, restoreError: .some(MockTestError("Backup corrupted")))
        await harness.coordinator.restoreOriginalWallpapers()
        XCTAssertEqual(harness.applier.restoreCalls, 2)
        XCTAssertFalse(harness.coordinator.isSyncing)
        XCTAssertTrue(harness.coordinator.hasBackup)
        XCTAssertTrue(harness.coordinator.canReset)
        XCTAssertEqual(
            harness.coordinator.statusMessage,
            "Could not restore original wallpapers: Backup corrupted"
        )
    }

    @MainActor
    func testRestoreOriginalWallpapersFinishesClearSourceWhenDisplayChangeArrivesMidRestore() async throws {
        let displayA = TestHelpers.makeDisplay(id: 1, uuid: "DISP-A")
        let displayB = TestHelpers.makeDisplay(id: 2, uuid: "DISP-B", width: 5120, height: 2880, menuBarHeightPx: 50)
        let harness = try makeHarness(displays: [displayA])
        defer { harness.cleanup() }

        harness.applier.configure(setsBackupOnApply: true)
        let source = try await seedStoredSource(in: harness)
        await harness.coordinator.reconcile(force: false)

        let renderedURL = harness.store.renderedURL(
            for: source,
            display: displayA,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: renderedURL.path))
        XCTAssertNotNil(harness.store.loadCurrentSource())

        let restoreStarted = AsyncGate()
        let allowRestoreFinish = AsyncGate()
        defer { allowRestoreFinish.open() }

        harness.applier.configure(onRestore: .some {
            restoreStarted.open()
            await allowRestoreFinish.wait()
        })

        let coordinator = harness.coordinator
        let restoreTask = Task { @MainActor in
            await coordinator.restoreOriginalWallpapers()
        }

        await restoreStarted.wait()

        // Simulate display topology change and reconcile triggers arriving mid-restore.
        harness.inspector.displays = [displayA, displayB]
        await coordinator.reconcile(force: false)
        coordinator.refreshNow()

        XCTAssertTrue(coordinator.isSyncing)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)

        allowRestoreFinish.open()
        await restoreTask.value

        XCTAssertEqual(harness.applier.restoreCalls, 1)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertFalse(coordinator.isSyncing)
        XCTAssertFalse(coordinator.hasBackup)
        XCTAssertNil(coordinator.statusMessage)
        XCTAssertNil(harness.store.loadCurrentSource())
        XCTAssertTrue(harness.store.loadLibrary().isEmpty)

        let remainingSource = (try? FileManager.default.contentsOfDirectory(
            at: harness.store.sourceDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        let remainingRendered = (try? FileManager.default.contentsOfDirectory(
            at: harness.store.renderedDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        XCTAssertTrue(remainingSource.isEmpty)
        XCTAssertTrue(remainingRendered.isEmpty)
    }

    @MainActor
    func testResetWallpapersRestoresAndUpdatesCanReset() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-MAIN")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        XCTAssertFalse(harness.coordinator.canReset)

        harness.applier.configure(setsBackupOnApply: true)
        _ = try await seedStoredSource(in: harness)
        await harness.coordinator.reconcile(force: false)
        XCTAssertTrue(harness.coordinator.canReset)

        harness.coordinator.resetWallpapers()
        harness.coordinator.resetWallpapers()

        await TestHelpers.assertEventually("Reset should restore once and clear canReset") {
            !harness.coordinator.isSyncing
                && !harness.coordinator.canReset
                && harness.applier.restoreCalls == 1
        }
        XCTAssertNil(harness.coordinator.sourceWallpaper)
        XCTAssertFalse(harness.coordinator.hasBackup)
        XCTAssertEqual(harness.coordinator.displayStates[display.uuid], .idle)
        XCTAssertNil(harness.coordinator.statusMessage)
    }

    @MainActor
    func testSetLaunchAtLoginHandlesSuccessApprovalAndErrors() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }

        harness.loginItemManager.resultStatusOnEnable = .enabled
        harness.coordinator.setLaunchAtLogin(true)
        XCTAssertTrue(harness.coordinator.launchAtLogin)
        XCTAssertFalse(harness.coordinator.requiresLoginItemApproval)
        XCTAssertNil(harness.coordinator.statusMessage)

        harness.loginItemManager.resultStatusOnEnable = .requiresApproval
        harness.coordinator.setLaunchAtLogin(true)
        XCTAssertFalse(harness.coordinator.launchAtLogin)
        XCTAssertTrue(harness.coordinator.requiresLoginItemApproval)
        XCTAssertTrue(harness.coordinator.statusMessage?.contains("Login Items") == true)

        harness.loginItemManager.resultStatusOnEnable = .enabled
        harness.coordinator.setLaunchAtLogin(true)
        XCTAssertTrue(harness.coordinator.launchAtLogin)
        XCTAssertFalse(harness.coordinator.requiresLoginItemApproval)
        XCTAssertNil(harness.coordinator.statusMessage)

        harness.coordinator.setLaunchAtLogin(false)
        XCTAssertFalse(harness.coordinator.launchAtLogin)
        XCTAssertFalse(harness.coordinator.requiresLoginItemApproval)

        harness.loginItemManager.errorToThrow = LoginItemError.appNotInApplications
        harness.coordinator.setLaunchAtLogin(true)
        XCTAssertFalse(harness.coordinator.launchAtLogin)
        XCTAssertTrue(harness.coordinator.statusMessage?.hasPrefix("Launch at Login failed:") == true)
        XCTAssertTrue(harness.coordinator.statusMessage?.contains("Applications") == true)

        harness.coordinator.openLoginItemsSettings()
        XCTAssertEqual(harness.loginItemManager.openSettingsCalls, 1)
    }

    @MainActor
    func testReconcileCancellationRestoresStateAndClearsSyncing() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-CANCEL")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        _ = try await seedStoredSource(in: harness)

        let renderStarted = OSAllocatedUnfairLock(initialState: false)
        let releaseRender = DispatchSemaphore(value: 0)
        var didSignalRelease = false
        defer {
            if !didSignalRelease {
                releaseRender.signal()
            }
        }
        harness.renderer.configure(onRender: .some { _, _ in
            renderStarted.withLock { $0 = true }
            _ = releaseRender.wait(timeout: .now() + .seconds(5))
        })

        let coordinator = harness.coordinator
        let syncTask = Task { @MainActor in
            await coordinator.reconcile(force: false)
        }

        await TestHelpers.assertEventually("Reconcile should enter rendering state") {
            renderStarted.withLock { $0 }
                && coordinator.isSyncing
                && coordinator.displayStates[display.uuid] == .rendering
        }

        syncTask.cancel()
        didSignalRelease = true
        releaseRender.signal()
        await syncTask.value

        XCTAssertFalse(harness.coordinator.isSyncing)
        XCTAssertEqual(harness.coordinator.displayStates[display.uuid], .idle)
        XCTAssertTrue(harness.applier.applyCalls.isEmpty)

        // A follow-up reconcile succeeds cleanly after cancellation.
        harness.renderer.configure(onRender: .some(nil))
        await harness.coordinator.reconcile(force: true)
        XCTAssertFalse(harness.coordinator.isSyncing)
        XCTAssertEqual(harness.coordinator.displayStates[display.uuid], .applied(wasUpscaled: false))
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
    }

    @MainActor
    func testPreemptedReconcileDoesNotLeaveDisplaysStuckInRendering() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-PREEMPT", width: 3456, height: 2234, menuBarHeightPx: 74)
        let unseenFullScreenGeometry = TestHelpers.makeDisplay(
            id: 1,
            uuid: "DISP-PREEMPT",
            width: 2560,
            height: 1440,
            menuBarHeightPx: 0
        )

        let harness = try makeHarness(displays: [display], isMenuBarAutoHiddenOnDesktop: false)
        defer { harness.cleanup() }

        _ = try await seedStoredSource(in: harness)

        let renderStarted = OSAllocatedUnfairLock(initialState: false)
        let releaseRender = DispatchSemaphore(value: 0)
        var didSignalRelease = false
        defer {
            if !didSignalRelease {
                releaseRender.signal()
            }
        }
        harness.renderer.configure(onRender: .some { _, _ in
            renderStarted.withLock { $0 = true }
            _ = releaseRender.wait(timeout: .now() + .seconds(5))
        })

        let coordinator = harness.coordinator
        let firstReconcile = Task { @MainActor in
            await coordinator.reconcile(force: false)
        }

        await TestHelpers.assertEventually("First reconcile should enter rendering state") {
            renderStarted.withLock { $0 }
                && coordinator.displayStates[display.uuid] == .rendering
        }

        // Preempt while rendering with a full-screen unseen geometry so no displays are reconcilable.
        harness.inspector.displays = [unseenFullScreenGeometry]
        await coordinator.reconcile(force: false)

        didSignalRelease = true
        releaseRender.signal()
        await firstReconcile.value

        XCTAssertFalse(coordinator.isSyncing)
        XCTAssertEqual(coordinator.displayStates[display.uuid], .idle)

        // Subsequent reconcile with valid geometry applies normally.
        harness.renderer.configure(onRender: .some(nil))
        harness.inspector.displays = [display]
        await coordinator.reconcile(force: true)
        XCTAssertEqual(coordinator.displayStates[display.uuid], .applied(wasUpscaled: false))
    }

    @MainActor
    func testStartAvoidsDuplicateDisplayInspectionAndDefersPreviewUntilPopoverRefresh() async throws {
        let display = TestHelpers.makeDisplay(uuid: "UUID-START")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        let imageURL = harness.tempDir.appendingPathComponent("start.png")
        try TestHelpers.writePNG(to: imageURL)
        _ = try harness.store.saveSource(from: imageURL)

        let statusReadsBeforeStart = harness.loginItemManager.statusReadCount
        harness.coordinator.start()

        await TestHelpers.assertEventually("Initial start reconcile should apply") {
            harness.coordinator.displayStates["UUID-START"] == .applied(wasUpscaled: false)
        }
        XCTAssertEqual(harness.inspector.connectedDisplaysCallCount, 1)
        XCTAssertEqual(harness.loginItemManager.statusReadCount - statusReadsBeforeStart, 1)
        XCTAssertNil(harness.coordinator.previewImage)

        let statusReadsBeforeRefresh = harness.loginItemManager.statusReadCount
        harness.coordinator.refreshPopoverState()
        XCTAssertEqual(harness.loginItemManager.statusReadCount - statusReadsBeforeRefresh, 1)

        await TestHelpers.assertEventually("Preview image should load on popover refresh") {
            harness.coordinator.previewImage != nil
        }
    }

    // MARK: - Per-Display Overrides & Multi-Wallpaper Shuffle Flows

    @MainActor
    func testPerDisplayOverridesAndShufflePlaylistsRenderDeduplicatedAndPersistAcrossReconnect() async throws {
        let builtIn = TestHelpers.makeDisplay(
            id: 1,
            uuid: "DISP-BUILTIN",
            name: "Built-in Retina",
            width: 3456,
            height: 2234,
            scale: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )
        let external = TestHelpers.makeDisplay(
            id: 2,
            uuid: "DISP-EXTERNAL",
            name: "Studio Display",
            width: 5120,
            height: 2880,
            scale: 2.0,
            menuBarHeightPx: 50,
            isBuiltIn: false
        )

        let harness = try makeHarness(displays: [builtIn, external])
        defer { harness.cleanup() }

        let defaultImgURL = harness.tempDir.appendingPathComponent("default.png")
        let extImg1URL = harness.tempDir.appendingPathComponent("ext1.png")
        let extImg2URL = harness.tempDir.appendingPathComponent("ext2.png")
        try TestHelpers.writePNG(to: defaultImgURL, r: 0.1, g: 0.2, b: 0.9)
        try TestHelpers.writePNG(to: extImg1URL, r: 0.9, g: 0.2, b: 0.1)
        try TestHelpers.writePNG(to: extImg2URL, r: 0.1, g: 0.8, b: 0.2)

        // Set shared default to defaultImgURL.
        harness.coordinator.importWallpapers(from: [defaultImgURL], append: false, for: .allDisplays)
        await TestHelpers.assertEventually("Default import should apply") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 1
        }

        // Customize external display with a 2-image shuffle playlist.
        harness.coordinator.selectScope(.display(uuid: external.uuid))
        harness.coordinator.importWallpapers(from: [extImg1URL, extImg2URL], append: false, for: .display(uuid: external.uuid))
        await TestHelpers.assertEventually("External override import should apply") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 2
        }
        XCTAssertTrue(harness.coordinator.hasOverride(for: external.uuid))
        XCTAssertFalse(harness.coordinator.hasOverride(for: builtIn.uuid))
        XCTAssertEqual(harness.coordinator.effectiveAssetCount(for: builtIn.uuid), 1)
        XCTAssertEqual(harness.coordinator.effectiveAssetCount(for: external.uuid), 2)

        let secondCall = try XCTUnwrap(harness.applier.applyCalls.last)
        guard case .single = secondCall.displayAssignments[builtIn.uuid] else {
            XCTFail("Expected built-in display to receive a single wallpaper")
            return
        }
        guard case let .shuffle(extURLs, extSettings) = secondCall.displayAssignments[external.uuid] else {
            XCTFail("Expected external display to receive a shuffle assignment")
            return
        }
        XCTAssertEqual(extURLs.count, 2)
        XCTAssertEqual(extSettings, ShuffleSettings(interval: .every30Minutes, order: .random))

        // Update shuffle interval and order for external display.
        harness.coordinator.updateShuffleInterval(.everyHour, for: .display(uuid: external.uuid))
        await TestHelpers.assertEventually("Interval update should apply") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 3
        }
        if case let .shuffle(_, updatedSettings) = harness.applier.applyCalls.last?.displayAssignments[external.uuid] {
            XCTAssertEqual(updatedSettings.interval, .everyHour)
        } else {
            XCTFail("Expected shuffle assignment after interval update")
        }

        // Disconnect external display: selectedScope falls back to .allDisplays, override stays persisted.
        harness.inspector.displays = [builtIn]
        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.coordinator.selectedScope, .allDisplays)
        XCTAssertTrue(harness.coordinator.hasOverride(for: external.uuid))

        // Reconnect external display: override is restored cleanly from cache with zero new renders.
        let renderCountBeforeReconnect = harness.renderer.renderCalls.count
        harness.inspector.displays = [builtIn, external]
        await harness.coordinator.reconcile(force: false)
        XCTAssertEqual(harness.renderer.renderCalls.count, renderCountBeforeReconnect)
        if case let .shuffle(reconnectedURLs, _) = harness.applier.applyCalls.last?.displayAssignments[external.uuid] {
            XCTAssertEqual(reconnectedURLs, extURLs)
        } else {
            XCTFail("Expected external display override to be re-applied on reconnect")
        }

        // Removing the override reverts external display to shared default.
        let applyCountBeforeRevert = harness.applier.applyCalls.count
        harness.coordinator.useDefaultForDisplay(external.uuid)
        await TestHelpers.assertEventually("Reverting override should re-apply default") {
            !harness.coordinator.isSyncing
                && !harness.coordinator.hasOverride(for: external.uuid)
                && harness.applier.applyCalls.count == applyCountBeforeRevert + 1
        }
        guard case .single = harness.applier.applyCalls.last?.displayAssignments[external.uuid] else {
            XCTFail("Expected external display to revert to single default wallpaper")
            return
        }
    }

    @MainActor
    func testUpdateShuffleOrderRandomPassesForceTrueToApplier() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-SHUFFLE")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        let img1 = harness.tempDir.appendingPathComponent("shuffle1.png")
        let img2 = harness.tempDir.appendingPathComponent("shuffle2.png")
        try TestHelpers.writePNG(to: img1, r: 0.2, g: 0.7, b: 0.3)
        try TestHelpers.writePNG(to: img2, r: 0.7, g: 0.2, b: 0.6)

        harness.coordinator.importWallpapers(from: [img1, img2], append: false, for: .allDisplays)
        await TestHelpers.assertEventually("Initial shuffle import should apply") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 1
        }
        XCTAssertEqual(harness.applier.applyCalls[0].force, false)

        harness.coordinator.updateShuffleOrder(.sequential, for: .allDisplays)
        await TestHelpers.assertEventually("Sequential order update should apply") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 2
        }
        XCTAssertEqual(harness.applier.applyCalls[1].force, false)
        if case let .shuffle(_, sequentialSettings) = harness.applier.applyCalls[1].displayAssignments[display.uuid] {
            XCTAssertEqual(sequentialSettings.order, .sequential)
        } else {
            XCTFail("Expected shuffle assignment after sequential order update")
        }

        harness.coordinator.updateShuffleOrder(.random, for: .allDisplays)
        await TestHelpers.assertEventually("Random order update should apply with force: true") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 3
        }
        XCTAssertEqual(harness.applier.applyCalls[2].force, true)
        if case let .shuffle(_, randomSettings) = harness.applier.applyCalls[2].displayAssignments[display.uuid] {
            XCTAssertEqual(randomSettings.order, .random)
        } else {
            XCTFail("Expected shuffle assignment after random order update")
        }
    }

    @MainActor
    func testRemovingLastAssetFromOverrideRevertsDisplayToDefault() async throws {
        let builtIn = TestHelpers.makeDisplay(id: 1, uuid: "DISP-A", name: "Built-in", isBuiltIn: true)
        let external = TestHelpers.makeDisplay(id: 2, uuid: "DISP-B", name: "External", isBuiltIn: false)

        let harness = try makeHarness(displays: [builtIn, external])
        defer { harness.cleanup() }

        let imgA = harness.tempDir.appendingPathComponent("a.png")
        let imgB = harness.tempDir.appendingPathComponent("b.png")
        try TestHelpers.writePNG(to: imgA, r: 0.2, g: 0.3, b: 0.4)
        try TestHelpers.writePNG(to: imgB, r: 0.8, g: 0.7, b: 0.1)

        harness.coordinator.importWallpapers(from: [imgA], append: false, for: .allDisplays)
        await TestHelpers.assertEventually("Default import should complete") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 1
        }

        harness.coordinator.importWallpapers(from: [imgB], append: false, for: .display(uuid: external.uuid))
        await TestHelpers.assertEventually("Override import should complete") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 2
        }
        XCTAssertTrue(harness.coordinator.hasOverride(for: external.uuid))

        let overrideAssetID = try XCTUnwrap(harness.coordinator.library.displayOverrides[external.uuid]?.assetIDs.first)
        harness.coordinator.removeAsset(overrideAssetID, from: .display(uuid: external.uuid))

        await TestHelpers.assertEventually("Removing last override asset should revert to default") {
            !harness.coordinator.isSyncing
                && !harness.coordinator.hasOverride(for: external.uuid)
                && harness.applier.applyCalls.count == 3
        }
        XCTAssertEqual(harness.coordinator.effectiveAssetCount(for: external.uuid), 1)
    }

    @MainActor
    func testRemoveLastAssetClearsFallbackModeStatusMessageAndPrunesRenderedCache() async throws {
        let display = TestHelpers.makeDisplay(id: 1, uuid: "DISP-MAIN")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        harness.renderer.configure(defaultWasUpscaled: true)
        harness.applier.configure(
            nextApplyMode: .workspaceFallback(reason: "Index.plist unavailable", failedDisplayUUIDs: [])
        )

        let imgURL = harness.tempDir.appendingPathComponent("only.png")
        try TestHelpers.writePNG(to: imgURL)

        harness.coordinator.importWallpapers(from: [imgURL], append: false, for: .allDisplays)
        await TestHelpers.assertEventually("Import in fallback mode should apply") {
            !harness.coordinator.isSyncing
                && harness.applier.applyCalls.count == 1
                && harness.coordinator.isFallbackMode
        }

        XCTAssertNotNil(harness.coordinator.statusMessage)
        let source = try XCTUnwrap(harness.coordinator.sourceWallpaper)
        let renderedURL = harness.store.renderedURL(
            for: source,
            display: display,
            cornerRadiusPoints: harness.renderer.cornerRadiusPoints
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: renderedURL.path))
        XCTAssertNotNil(harness.userDefaults.object(forKey: WallpaperCoordinator.upscaledFlagsKey))

        harness.coordinator.removeAsset(source.sha256Prefix, from: .allDisplays)

        await TestHelpers.assertEventually("Removing last asset should clear library and sync state") {
            !harness.coordinator.isSyncing && harness.coordinator.library.isEmpty
        }

        XCTAssertFalse(harness.coordinator.isFallbackMode)
        XCTAssertNil(harness.coordinator.statusMessage)
        XCTAssertEqual(harness.coordinator.displayStates[display.uuid], .idle)
        XCTAssertNil(harness.userDefaults.object(forKey: WallpaperCoordinator.upscaledFlagsKey))

        await TestHelpers.assertEventually("Rendered cache should be pruned when last asset is removed") {
            let items = (try? FileManager.default.contentsOfDirectory(
                at: harness.store.renderedDirectory,
                includingPropertiesForKeys: nil
            )) ?? []
            return items.isEmpty
        }
    }

    @MainActor
    func testStartAndDisplayChangePreferSmoothApplyWhileImportAndRefreshUseFullApply() async throws {
        let displayA = TestHelpers.makeDisplay(id: 1, uuid: "DISP-A", name: "Built-in", isBuiltIn: true, isPrimary: true)
        let displayB = TestHelpers.makeDisplay(id: 2, uuid: "DISP-B", name: "External")

        let harness = try makeHarness(displays: [displayA])
        defer { harness.cleanup() }

        let imgURL = harness.tempDir.appendingPathComponent("smooth.png")
        try TestHelpers.writePNG(to: imgURL)

        // Explicit import must use full apply (preferSmoothApply == false).
        harness.coordinator.importWallpapers(from: [imgURL], append: false, for: .allDisplays)
        await TestHelpers.assertEventually("Import should apply") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 1
        }
        XCTAssertEqual(harness.applier.applyCalls[0].preferSmoothApply, false)

        // Explicit refresh must use full forced apply (preferSmoothApply == false, force == true).
        harness.coordinator.refreshNow()
        await TestHelpers.assertEventually("Refresh should apply") {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 2
        }
        XCTAssertEqual(harness.applier.applyCalls[1].force, true)
        XCTAssertEqual(harness.applier.applyCalls[1].preferSmoothApply, false)

        // Startup reconcile must prefer smooth apply (preferSmoothApply == true).
        let freshApplier = MockWallpaperApplier()
        let freshCoordinator = WallpaperCoordinator(
            sourceStore: harness.store,
            renderer: harness.renderer,
            applier: freshApplier,
            displayInspector: harness.inspector,
            loginItemManager: harness.loginItemManager,
            userDefaults: harness.userDefaults
        )
        defer { freshCoordinator.stop() }

        freshCoordinator.start()
        await TestHelpers.assertEventually("Startup reconcile should apply") {
            freshApplier.applyCalls.count == 1
        }
        XCTAssertEqual(freshApplier.applyCalls[0].force, false)
        XCTAssertEqual(freshApplier.applyCalls[0].preferSmoothApply, true)

        // Display connect notification must also prefer smooth apply (preferSmoothApply == true).
        harness.inspector.displays = [displayA, displayB]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await TestHelpers.assertEventually("Display connect reconcile should apply", timeout: .seconds(3)) {
            freshApplier.applyCalls.count == 2
        }
        XCTAssertEqual(freshApplier.applyCalls[1].force, false)
        XCTAssertEqual(freshApplier.applyCalls[1].preferSmoothApply, true)
    }
}
