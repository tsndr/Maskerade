import AppKit
import CoreGraphics
import Foundation
import ImageIO
import os
import ServiceManagement
import UniformTypeIdentifiers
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
    var connectedDisplaysCallCount: Int = 0

    init(
        displays: [DisplayProfile] = [],
        isMenuBarAutoHiddenOnDesktop: Bool = false
    ) {
        self.displays = displays
        self.isMenuBarAutoHiddenOnDesktop = isMenuBarAutoHiddenOnDesktop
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

        var assignments: [String: URL] {
            displayAssignments.compactMapValues(\.primaryURL)
        }
    }

    private struct State: Sendable {
        var hasBackup: Bool = false
        var setsBackupOnApply: Bool = false
        var nextApplyMode: WallpaperApplyMode = .indexPlistUpdated
        var restoreError: MockTestError?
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
        restoreError: MockTestError?? = nil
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
        }
    }

    func applyAllSpaces(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool
    ) async -> WallpaperApplyMode {
        state.withLock { state in
            state.applyCalls.append(ApplyCall(displayAssignments: assignments, force: force))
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
        }
        return []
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
        let error: MockTestError? = state.withLock { state in
            state.restoreCalls += 1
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

    var isEnabled: Bool {
        status == .enabled
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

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

@MainActor
private final class MonitorTestState {
    var locked: Bool
    var remainingLockedChecks: Int = 0
    var lockCheckCount: Int = 0
    var displayChangesCount: Int = 0
    var spaceChangesCount: Int = 0

    init(locked: Bool = false) {
        self.locked = locked
    }

    func checkIsLocked() -> Bool {
        lockCheckCount += 1
        if remainingLockedChecks > 0 {
            remainingLockedChecks -= 1
            return true
        }
        return locked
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

    private func makeDisplay(
        id: CGDirectDisplayID = 1,
        uuid: String,
        name: String = "Display",
        width: Int = 3456,
        height: Int = 2234,
        scale: CGFloat = 2.0,
        menuBarHeightPx: Int = 74,
        isBuiltIn: Bool = false
    ) -> DisplayProfile {
        DisplayProfile(
            displayID: id,
            uuid: uuid,
            localizedName: name,
            pixelWidth: width,
            pixelHeight: height,
            backingScaleFactor: scale,
            menuBarHeightPx: menuBarHeightPx,
            isBuiltIn: isBuiltIn
        )
    }

    private func writeTinyPNG(to url: URL, width: Int = 16, height: Int = 16) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    @MainActor
    private func seedStoredSource(
        in harness: CoordinatorHarness,
        fileName: String = "wallpaper.png"
    ) async throws -> SourceWallpaper {
        let imageURL = harness.tempDir.appendingPathComponent(fileName)
        try writeTinyPNG(to: imageURL)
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

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(10),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now >= deadline {
                return false
            }
            try? await Task.sleep(for: pollInterval)
        }
        return true
    }

    // MARK: - Preferences & Simple Actions

    @MainActor
    func testHideMenuBarIconDefaultsToFalsePersistsAndTurnsBackOffAfterReopen() throws {
        let suiteName = "dev.tsndr.maskerade.tests.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            userDefaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = SourceStore(baseDirectory: tempDir)
        let coordinator = WallpaperCoordinator(sourceStore: store, userDefaults: userDefaults)
        XCTAssertFalse(coordinator.hideMenuBarIcon)
        XCTAssertTrue(coordinator.isMenuBarIconVisible)

        coordinator.hideMenuBarIcon = true
        XCTAssertTrue(coordinator.hideMenuBarIcon)
        XCTAssertFalse(coordinator.isMenuBarIconVisible)
        XCTAssertEqual(userDefaults.object(forKey: WallpaperCoordinator.hideMenuBarIconKey) as? Bool, true)

        let reloaded = WallpaperCoordinator(sourceStore: store, userDefaults: userDefaults)
        XCTAssertTrue(reloaded.hideMenuBarIcon)
        XCTAssertFalse(reloaded.isMenuBarIconVisible)

        reloaded.handleAppReopen()
        XCTAssertFalse(reloaded.hideMenuBarIcon)
        XCTAssertTrue(reloaded.isMenuBarIconVisible)
        XCTAssertEqual(userDefaults.object(forKey: WallpaperCoordinator.hideMenuBarIconKey) as? Bool, false)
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

    // MARK: - Reconciliation & Rendering Flows

    @MainActor
    func testReconcileFirstRenderAcrossMultipleDisplaysAppliesAndPrunesStaleFiles() async throws {
        let builtIn = makeDisplay(
            id: 1,
            uuid: "DISP-BUILTIN",
            name: "Built-in Retina",
            width: 3456,
            height: 2234,
            scale: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )
        let external = makeDisplay(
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

        let didPrune = await waitUntil {
            !FileManager.default.fileExists(atPath: staleOldHashURL.path)
        }
        XCTAssertTrue(didPrune)
        XCTAssertTrue(FileManager.default.fileExists(atPath: disconnectedDisplayURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedBuiltInURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedExternalURL.path))
    }

    @MainActor
    func testClamshellDisconnectAndReconnectPreservesCachedRenderAndUpscaledFlag() async throws {
        let builtIn = makeDisplay(
            id: 1,
            uuid: "DISP-BUILTIN",
            name: "Built-in Retina",
            width: 3456,
            height: 2234,
            scale: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )
        let external = makeDisplay(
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
        let left = makeDisplay(
            id: 10,
            uuid: "MON-LEFT",
            name: "Studio Display 1",
            width: 5120,
            height: 2880,
            scale: 2.0,
            menuBarHeightPx: 50
        )
        let right = makeDisplay(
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
        let primary = makeDisplay(id: 1, uuid: "DISP-A", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)
        let secondary = makeDisplay(id: 2, uuid: "DISP-B", width: 2560, height: 1440, scale: 2.0, menuBarHeightPx: 48)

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
        let goodDisplay = makeDisplay(id: 1, uuid: "DISP-OK", width: 3456, height: 2234, scale: 2.0, menuBarHeightPx: 74)
        let badDisplay = makeDisplay(id: 2, uuid: "DISP-BAD", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)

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
    func testReconcileWorkspaceFallbackMarksFailedDisplaysAndPreservesRenderErrors() async throws {
        let appliedDisplay = makeDisplay(id: 1, uuid: "DISP-APPLIED", width: 3456, height: 2234, scale: 2.0, menuBarHeightPx: 74)
        let fallbackFailedDisplay = makeDisplay(id: 2, uuid: "DISP-FALLBACK-FAIL", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)
        let renderFailedDisplay = makeDisplay(id: 3, uuid: "DISP-RENDER-FAIL", width: 2560, height: 1440, scale: 2.0, menuBarHeightPx: 48)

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
        let primary = makeDisplay(id: 1, uuid: "DISP-A", width: 3456, height: 2234, scale: 2.0, menuBarHeightPx: 74)
        let secondary = makeDisplay(id: 2, uuid: "DISP-B", width: 5120, height: 2880, scale: 2.0, menuBarHeightPx: 50)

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
        let desktopDisplay = makeDisplay(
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
        let unseenFullScreen = makeDisplay(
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
    func testSelectSourceValidImageSavesAndReconcilesAndInvalidImagePreservesPreviousSource() async throws {
        let display = makeDisplay(id: 1, uuid: "DISP-MAIN")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        let validURL = harness.tempDir.appendingPathComponent("valid.png")
        try writeTinyPNG(to: validURL)

        let corruptURL = harness.tempDir.appendingPathComponent("corrupt.png")
        try Data("not-a-valid-png-image".utf8).write(to: corruptURL)

        harness.coordinator.selectSource(url: validURL)

        let didApplyValid = await waitUntil {
            harness.coordinator.sourceWallpaper?.originalFileName == "valid.png"
                && !harness.coordinator.isSyncing
                && harness.coordinator.displayStates[display.uuid] == .applied(wasUpscaled: false)
        }
        XCTAssertTrue(didApplyValid)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertNil(harness.coordinator.statusMessage)

        let previousSource = try XCTUnwrap(harness.coordinator.sourceWallpaper)

        harness.coordinator.selectSource(url: corruptURL)

        let didFailCorrupt = await waitUntil {
            !harness.coordinator.isSyncing && harness.coordinator.statusMessage != nil
        }
        XCTAssertTrue(didFailCorrupt)
        XCTAssertFalse(harness.coordinator.isSyncing)
        XCTAssertEqual(harness.coordinator.sourceWallpaper, previousSource)
        XCTAssertEqual(harness.store.loadCurrentSource(), previousSource)
        XCTAssertEqual(harness.applier.applyCalls.count, 1)
        XCTAssertTrue(harness.coordinator.statusMessage?.hasPrefix("Could not load image:") == true)
    }

    @MainActor
    func testRestoreOriginalWallpapersAndClearWallpaperResetState() async throws {
        let display = makeDisplay(id: 1, uuid: "DISP-MAIN")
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
    func testResetWallpapersRestoresAndUpdatesCanReset() async throws {
        let display = makeDisplay(id: 1, uuid: "DISP-MAIN")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        XCTAssertFalse(harness.coordinator.canReset)

        harness.applier.configure(setsBackupOnApply: true)
        _ = try await seedStoredSource(in: harness)
        await harness.coordinator.reconcile(force: false)
        XCTAssertTrue(harness.coordinator.canReset)

        harness.coordinator.resetWallpapers()
        harness.coordinator.resetWallpapers()

        let didReset = await waitUntil {
            !harness.coordinator.isSyncing
                && !harness.coordinator.canReset
                && harness.applier.restoreCalls == 1
        }
        XCTAssertTrue(didReset)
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
    func testLoginItemManagerRejectsDiskImageAndTranslocatedBundles() {
        let dmgManager = LoginItemManager(bundleURL: URL(fileURLWithPath: "/Volumes/Maskerade/Maskerade.app"))
        XCTAssertThrowsError(try dmgManager.setEnabled(true)) { error in
            XCTAssertEqual(
                error.localizedDescription,
                LoginItemError.appNotInApplications.errorDescription
            )
        }

        let translocatedManager = LoginItemManager(
            bundleURL: URL(fileURLWithPath: "/private/var/folders/ab/cd/AppTranslocation/1234/d/Maskerade.app")
        )
        XCTAssertThrowsError(try translocatedManager.setEnabled(true)) { error in
            XCTAssertEqual(
                error.localizedDescription,
                LoginItemError.appNotInApplications.errorDescription
            )
        }
    }

    @MainActor
    func testReconcileCancellationRestoresStateAndClearsSyncing() async throws {
        let display = makeDisplay(id: 1, uuid: "DISP-CANCEL")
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

        let didEnterRendering = await waitUntil {
            renderStarted.withLock { $0 }
                && coordinator.isSyncing
                && coordinator.displayStates[display.uuid] == .rendering
        }
        XCTAssertTrue(didEnterRendering)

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

    // MARK: - DisplayMonitor Flows

    @MainActor
    func testDisplayMonitorDefersWakeReconcileWhileScreenIsLockedUntilUnlocked() async throws {
        let defaultCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let state = MonitorTestState(locked: true)

        let monitor = DisplayMonitor(
            displayDebounce: .milliseconds(20),
            spaceDebounce: .milliseconds(20),
            defaultCenter: defaultCenter,
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            isScreenLocked: { state.checkIsLocked() },
            onDisplaysChanged: { state.displayChangesCount += 1 },
            onActiveSpaceChanged: { state.spaceChangesCount += 1 }
        )
        monitor.start()
        defer { monitor.stop() }

        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.displayChangesCount, 0)
        XCTAssertEqual(state.spaceChangesCount, 0)

        state.locked = false
        distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)

        let didFireAfterUnlock = await waitUntil { state.displayChangesCount == 1 }
        XCTAssertTrue(didFireAfterUnlock)
        XCTAssertEqual(state.spaceChangesCount, 0)

        distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.displayChangesCount, 1)
    }

    @MainActor
    func testDisplayMonitorCoalescesRapidScreenParameterChangesWhenUnlocked() async throws {
        let defaultCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let state = MonitorTestState(locked: false)

        let monitor = DisplayMonitor(
            displayDebounce: .milliseconds(60),
            spaceDebounce: .milliseconds(20),
            defaultCenter: defaultCenter,
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            isScreenLocked: { state.checkIsLocked() },
            onDisplaysChanged: { state.displayChangesCount += 1 },
            onActiveSpaceChanged: { state.spaceChangesCount += 1 }
        )
        monitor.start()
        defer { monitor.stop() }

        for _ in 0..<5 {
            defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            try await Task.sleep(for: .milliseconds(5))
        }

        let didFire = await waitUntil { state.displayChangesCount == 1 }
        XCTAssertTrue(didFire)

        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(state.displayChangesCount, 1)
        XCTAssertEqual(state.spaceChangesCount, 0)
    }

    @MainActor
    func testDisplayMonitorActiveSpaceChangedFiresWhenUnlockedAndDefersWhenLocked() async throws {
        let defaultCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let state = MonitorTestState(locked: false)

        let monitor = DisplayMonitor(
            displayDebounce: .milliseconds(20),
            spaceDebounce: .milliseconds(20),
            defaultCenter: defaultCenter,
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            isScreenLocked: { state.checkIsLocked() },
            onDisplaysChanged: { state.displayChangesCount += 1 },
            onActiveSpaceChanged: { state.spaceChangesCount += 1 }
        )
        monitor.start()
        defer { monitor.stop() }

        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        let didFireUnlocked = await waitUntil { state.spaceChangesCount == 1 }
        XCTAssertTrue(didFireUnlocked)
        XCTAssertEqual(state.displayChangesCount, 0)

        state.locked = true
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.spaceChangesCount, 1)

        state.locked = false
        distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        let didFireAfterUnlock = await waitUntil { state.spaceChangesCount == 2 }
        XCTAssertTrue(didFireAfterUnlock)
        XCTAssertEqual(state.displayChangesCount, 0)
    }

    @MainActor
    func testDisplayMonitorUnlockTimingRaceDeliversDeferredReconcileAfterGraceRetry() async throws {
        let defaultCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let state = MonitorTestState(locked: true)

        let monitor = DisplayMonitor(
            displayDebounce: .milliseconds(20),
            spaceDebounce: .milliseconds(20),
            defaultCenter: defaultCenter,
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            isScreenLocked: { state.checkIsLocked() },
            onDisplaysChanged: { state.displayChangesCount += 1 },
            onActiveSpaceChanged: { state.spaceChangesCount += 1 }
        )
        monitor.start()
        defer { monitor.stop() }

        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        let didRecordLockedWake = await waitUntil { state.lockCheckCount >= 1 }
        XCTAssertTrue(didRecordLockedWake)

        // Simulate CGSession still reporting locked on the first check after screenIsUnlockedNotification.
        state.locked = false
        state.remainingLockedChecks = 1
        distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)

        let didRecoverAfterGraceRetry = await waitUntil(timeout: .seconds(2)) {
            state.displayChangesCount == 1
        }
        XCTAssertTrue(didRecoverAfterGraceRetry)
        XCTAssertGreaterThanOrEqual(state.lockCheckCount, 3)
        XCTAssertEqual(state.spaceChangesCount, 0)
    }

    @MainActor
    func testDisplayMonitorSessionDidBecomeActiveTriggersDisplayReconcile() async throws {
        let defaultCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let state = MonitorTestState(locked: false)

        let monitor = DisplayMonitor(
            displayDebounce: .milliseconds(20),
            spaceDebounce: .milliseconds(20),
            defaultCenter: defaultCenter,
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            isScreenLocked: { state.checkIsLocked() },
            onDisplaysChanged: { state.displayChangesCount += 1 },
            onActiveSpaceChanged: { state.spaceChangesCount += 1 }
        )
        monitor.start()
        defer { monitor.stop() }

        workspaceCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        let didFire = await waitUntil { state.displayChangesCount == 1 }
        XCTAssertTrue(didFire)
        XCTAssertEqual(state.spaceChangesCount, 0)
    }

    @MainActor
    func testDisplayMonitorStopCancelsPendingTasksAndRemovesObservers() async throws {
        let defaultCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let state = MonitorTestState(locked: false)

        let monitor = DisplayMonitor(
            displayDebounce: .milliseconds(80),
            spaceDebounce: .milliseconds(80),
            defaultCenter: defaultCenter,
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            isScreenLocked: { state.checkIsLocked() },
            onDisplaysChanged: { state.displayChangesCount += 1 },
            onActiveSpaceChanged: { state.spaceChangesCount += 1 }
        )
        monitor.start()

        defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(20))

        monitor.stop()

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(state.displayChangesCount, 0)
        XCTAssertEqual(state.spaceChangesCount, 0)

        defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(state.displayChangesCount, 0)
        XCTAssertEqual(state.spaceChangesCount, 0)
    }

    @MainActor
    func testStartAvoidsDuplicateDisplayInspectionAndDefersPreviewUntilPopoverRefresh() async throws {
        let display = makeDisplay(uuid: "UUID-START")
        let harness = try makeHarness(displays: [display])
        defer { harness.cleanup() }

        let imageURL = harness.tempDir.appendingPathComponent("start.png")
        try writeTinyPNG(to: imageURL)
        _ = try harness.store.saveSource(from: imageURL)

        let statusReadsBeforeStart = harness.loginItemManager.statusReadCount
        harness.coordinator.start()

        let didApply = await waitUntil {
            harness.coordinator.displayStates["UUID-START"] == .applied(wasUpscaled: false)
        }
        XCTAssertTrue(didApply)
        XCTAssertEqual(harness.inspector.connectedDisplaysCallCount, 1)
        XCTAssertEqual(harness.loginItemManager.statusReadCount - statusReadsBeforeStart, 1)
        XCTAssertNil(harness.coordinator.previewImage)

        let statusReadsBeforeRefresh = harness.loginItemManager.statusReadCount
        harness.coordinator.refreshPopoverState()
        XCTAssertEqual(harness.loginItemManager.statusReadCount - statusReadsBeforeRefresh, 1)

        let didLoadPreview = await waitUntil { harness.coordinator.previewImage != nil }
        XCTAssertTrue(didLoadPreview)
    }

    // MARK: - Per-Display Overrides & Multi-Wallpaper Shuffle Flows

    @MainActor
    func testPerDisplayOverridesAndShufflePlaylistsRenderDeduplicatedAndPersistAcrossReconnect() async throws {
        let builtIn = makeDisplay(
            id: 1,
            uuid: "DISP-BUILTIN",
            name: "Built-in Retina",
            width: 3456,
            height: 2234,
            scale: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )
        let external = makeDisplay(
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
        try writeColoredPNG(to: defaultImgURL, r: 0.1, g: 0.2, b: 0.9)
        try writeColoredPNG(to: extImg1URL, r: 0.9, g: 0.2, b: 0.1)
        try writeColoredPNG(to: extImg2URL, r: 0.1, g: 0.8, b: 0.2)

        // Set shared default to defaultImgURL.
        harness.coordinator.importWallpapers(from: [defaultImgURL], append: false, for: .allDisplays)
        let didApplyDefault = await waitUntil {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 1
        }
        XCTAssertTrue(didApplyDefault)

        // Customize external display with a 2-image shuffle playlist.
        harness.coordinator.selectScope(.display(uuid: external.uuid))
        harness.coordinator.importWallpapers(from: [extImg1URL, extImg2URL], append: false, for: .display(uuid: external.uuid))
        let didApplyOverride = await waitUntil {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 2
        }
        XCTAssertTrue(didApplyOverride)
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
        let didUpdateInterval = await waitUntil {
            !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 3
        }
        XCTAssertTrue(didUpdateInterval)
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
        let didRevert = await waitUntil {
            !harness.coordinator.isSyncing
                && !harness.coordinator.hasOverride(for: external.uuid)
                && harness.applier.applyCalls.count == applyCountBeforeRevert + 1
        }
        XCTAssertTrue(didRevert)
        guard case .single = harness.applier.applyCalls.last?.displayAssignments[external.uuid] else {
            XCTFail("Expected external display to revert to single default wallpaper")
            return
        }
    }

    @MainActor
    func testRemovingLastAssetFromOverrideRevertsDisplayToDefault() async throws {
        let builtIn = makeDisplay(id: 1, uuid: "DISP-A", name: "Built-in", isBuiltIn: true)
        let external = makeDisplay(id: 2, uuid: "DISP-B", name: "External", isBuiltIn: false)

        let harness = try makeHarness(displays: [builtIn, external])
        defer { harness.cleanup() }

        let imgA = harness.tempDir.appendingPathComponent("a.png")
        let imgB = harness.tempDir.appendingPathComponent("b.png")
        try writeColoredPNG(to: imgA, r: 0.2, g: 0.3, b: 0.4)
        try writeColoredPNG(to: imgB, r: 0.8, g: 0.7, b: 0.1)

        harness.coordinator.importWallpapers(from: [imgA], append: false, for: .allDisplays)
        _ = await waitUntil { !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 1 }

        harness.coordinator.importWallpapers(from: [imgB], append: false, for: .display(uuid: external.uuid))
        _ = await waitUntil { !harness.coordinator.isSyncing && harness.applier.applyCalls.count == 2 }
        XCTAssertTrue(harness.coordinator.hasOverride(for: external.uuid))

        let overrideAssetID = try XCTUnwrap(harness.coordinator.library.displayOverrides[external.uuid]?.assetIDs.first)
        harness.coordinator.removeAsset(overrideAssetID, from: .display(uuid: external.uuid))

        let didRevert = await waitUntil {
            !harness.coordinator.isSyncing
                && !harness.coordinator.hasOverride(for: external.uuid)
                && harness.applier.applyCalls.count == 3
        }
        XCTAssertTrue(didRevert)
        XCTAssertEqual(harness.coordinator.effectiveAssetCount(for: external.uuid), 1)
    }

    private func writeColoredPNG(to url: URL, r: CGFloat, g: CGFloat, b: CGFloat) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: 16,
                height: 16,
                bitsPerComponent: 8,
                bytesPerRow: 64,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let image = try XCTUnwrap(ctx.makeImage())
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
