import AppKit
import Observation
import SwiftUI

@MainActor
final class MenuBarPanelController: NSObject {
    private enum TaskKey {
        static let resize = "resize"
        static let releaseWatcher = "releaseWatcher"
        static let buttonHighlight = "buttonHighlight"
    }

    static let panelCornerRadius: CGFloat = 16
    private static let minimumPanelWidth: CGFloat = 304

    private let coordinator: WallpaperCoordinator
    private let updateManager: UpdateManager
    private let statusItem: NSStatusItem
    private let panel: MenuBarPanel
    private let hostingView: SizingHostingView<MenuBarView>
    private let cleanup = CleanupBag()

    private var policy = MenuBarDismissPolicy()
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?
    private var isStopped = false

    var isPanelOpen: Bool {
        panel.isVisible
    }

    var panelWindow: NSPanel {
        panel
    }

    init(coordinator: WallpaperCoordinator, updateManager: UpdateManager) {
        self.coordinator = coordinator
        self.updateManager = updateManager
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.panel = MenuBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.minimumPanelWidth, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        let hostingView = SizingHostingView(
            rootView: MenuBarView(
                coordinator: coordinator,
                updateManager: updateManager
            )
        )
        hostingView.sizingOptions = [.intrinsicContentSize]
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        self.hostingView = hostingView

        super.init()

        hostingView.rootView = MenuBarView(
            coordinator: coordinator,
            updateManager: updateManager,
            dismissAction: { [weak self] in
                self?.closePanel()
            }
        )

        configureStatusItem()
        configurePanel()
        observeMenuBarIconVisibility()
    }

    deinit {
        cleanup.cancelAndRemoveAll()
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        closePanel()
        cleanup.cancelAndRemoveAll()
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    func openPanel() {
        guard !isStopped else { return }
        if !statusItem.isVisible {
            statusItem.isVisible = true
        }

        coordinator.refreshPopoverState()
        updateManager.checkIfInvokedIntervalElapsed()

        updatePanelFrame()
        policy.panelDidOpen()
        installOpenStateObserversAndMonitors()

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        setStatusButtonHighlighted(true)

        let highlightTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, self.isPanelOpen else { return }
            self.setStatusButtonHighlighted(true)
            self.updatePanelFrame()
        }
        cleanup.setTask(highlightTask, forKey: TaskKey.buttonHighlight)
    }

    func closePanel() {
        removeOpenStateObserversAndMonitors()
        policy.panelDidClose()
        setStatusButtonHighlighted(false)
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    func togglePanel() {
        if isPanelOpen {
            closePanel()
        } else {
            openPanel()
        }
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        let image = NSImage(
            systemSymbolName: "rectangle.topthird.inset.filled",
            accessibilityDescription: "Maskerade"
        )
        image?.isTemplate = true
        button.image = image
        button.target = self
        button.action = #selector(handleStatusItemButtonClick(_:))
        button.sendAction(on: [.leftMouseDown])
    }

    private func configurePanel() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.onEscape = { [weak self] in
            self?.handleEscapeKey()
        }

        // Clip the borderless panel's content layer to the glass radius so NSGlassEffectView's
        // rectangular backdrop does not draw a square shadow rim when the panel is key.
        let containerView = RoundedPanelContainerView(
            frame: panel.contentRect(forFrameRect: panel.frame),
            cornerRadius: Self.panelCornerRadius
        )
        containerView.autoresizingMask = [.width, .height]

        let glassView = NSGlassEffectView(frame: containerView.bounds)
        glassView.style = .regular
        glassView.cornerRadius = Self.panelCornerRadius
        glassView.autoresizingMask = [.width, .height]
        glassView.contentView = hostingView
        containerView.addSubview(glassView)
        panel.contentView = containerView

        hostingView.onIntrinsicContentSizeInvalidated = { [weak self] in
            self?.schedulePanelResize()
        }
    }

    private func observeMenuBarIconVisibility() {
        guard !isStopped else { return }
        let isVisible = withObservationTracking {
            coordinator.isMenuBarIconVisible
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeMenuBarIconVisibility()
            }
        }

        statusItem.isVisible = isVisible
        if !isVisible, isPanelOpen {
            closePanel()
        }
    }

    @objc
    private func handleStatusItemButtonClick(_ sender: Any?) {
        togglePanel()
    }

    private func setStatusButtonHighlighted(_ highlighted: Bool) {
        statusItem.button?.highlight(highlighted)
    }

    private func schedulePanelResize() {
        guard isPanelOpen else { return }
        let task = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, self.isPanelOpen else { return }
            self.updatePanelFrame()
        }
        cleanup.setTask(task, forKey: TaskKey.resize)
    }

    private func updatePanelFrame() {
        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        let contentSize = CGSize(
            width: max(fittingSize.width, Self.minimumPanelWidth),
            height: max(fittingSize.height, 1)
        )

        let statusWindow = statusItem.button?.window
        let rawIconFrame = statusWindow?.frame
        let validIconFrame = rawIconFrame.flatMap { frame in
            frame.width > 0 && frame.height > 0 ? frame : nil
        }

        guard let targetScreen = statusWindow?.screen
            ?? validIconFrame.flatMap({ frame in
                NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
            })
            ?? panel.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        else {
            return
        }

        let targetFrame: CGRect
        if let validIconFrame {
            targetFrame = MenuBarWindowPositioner.anchoredFrame(
                iconFrame: validIconFrame,
                windowSize: contentSize,
                visibleFrame: targetScreen.visibleFrame
            )
        } else {
            targetFrame = MenuBarWindowPositioner.fallbackFrame(
                windowSize: contentSize,
                visibleFrame: targetScreen.visibleFrame
            )
        }

        let currentFrame = panel.frame
        if abs(currentFrame.origin.x - targetFrame.origin.x) >= 0.5
            || abs(currentFrame.origin.y - targetFrame.origin.y) >= 0.5
            || abs(currentFrame.size.width - targetFrame.size.width) >= 0.5
            || abs(currentFrame.size.height - targetFrame.size.height) >= 0.5
        {
            panel.setFrame(targetFrame, display: true)
            panel.invalidateShadow()
        }
    }

    private var currentStatusItemFrame: CGRect? {
        guard let frame = statusItem.button?.window?.frame,
              frame.width > 0,
              frame.height > 0
        else {
            return nil
        }
        return frame
    }

    private func installOpenStateObserversAndMonitors() {
        removeOpenStateObserversAndMonitors()

        let defaultCenter = NotificationCenter.default

        let resignKeyToken = defaultCenter.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleFocusLost()
            }
        }
        cleanup.addObserver(center: defaultCenter, token: resignKeyToken)

        let resignActiveToken = defaultCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleFocusLost()
            }
        }
        cleanup.addObserver(center: defaultCenter, token: resignActiveToken)

        let menuBeginToken = defaultCenter.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMenuDidBeginTracking()
            }
        }
        cleanup.addObserver(center: defaultCenter, token: menuBeginToken)

        let menuEndToken = defaultCenter.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMenuDidEndTracking()
            }
        }
        cleanup.addObserver(center: defaultCenter, token: menuEndToken)

        let screenParamsToken = defaultCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.schedulePanelResize()
            }
        }
        cleanup.addObserver(center: defaultCenter, token: screenParamsToken)

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let appActivateToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .processIdentifier
            MainActor.assumeIsolated {
                guard activatedPID != ProcessInfo.processInfo.processIdentifier else { return }
                self?.handleFocusLost()
            }
        }
        cleanup.addObserver(center: workspaceCenter, token: appActivateToken)

        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown]
        ) { [weak self] event in
            let type = event.type
            MainActor.assumeIsolated {
                self?.handleGlobalMouseEvent(type: type)
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalEvent(event)
        }
    }

    private func removeOpenStateObserversAndMonitors() {
        cleanup.cancelAndRemoveAll()
        if let globalEventMonitor {
            NSEvent.removeMonitor(globalEventMonitor)
            self.globalEventMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
    }

    private func handleGlobalMouseEvent(type: NSEvent.EventType) {
        guard isPanelOpen else { return }
        let mouseLocation = NSEvent.mouseLocation

        switch type {
        case .leftMouseDown:
            let action = policy.handleLeftMouseDown(
                at: mouseLocation,
                panelFrame: panel.frame,
                statusItemFrame: currentStatusItemFrame
            )
            if action == .dismiss {
                closePanel()
            } else if policy.hasPendingOutsidePress {
                startReleaseWatcher()
            }
        case .leftMouseUp:
            handleLeftMouseReleased(at: mouseLocation)
        case .rightMouseDown:
            if policy.handleRightMouseDown(
                at: mouseLocation,
                panelFrame: panel.frame,
                statusItemFrame: currentStatusItemFrame
            ) == .dismiss {
                closePanel()
            }
        default:
            break
        }
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        guard isPanelOpen else { return event }

        switch event.type {
        case .keyDown:
            let relevantModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 53, relevantModifiers.isEmpty, panel.isKeyWindow {
                if policy.handleEscapeKey() == .dismiss {
                    closePanel()
                    return nil
                }
            }
            return event
        case .leftMouseDown:
            let mouseLocation = NSEvent.mouseLocation
            if panel.frame.contains(mouseLocation), !panel.isKeyWindow {
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
            }
            return event
        case .rightMouseDown:
            let mouseLocation = NSEvent.mouseLocation
            if policy.handleRightMouseDown(
                at: mouseLocation,
                panelFrame: panel.frame,
                statusItemFrame: currentStatusItemFrame
            ) == .dismiss {
                closePanel()
            }
            return event
        default:
            return event
        }
    }

    private func handleFocusLost() {
        guard isPanelOpen else { return }
        let isLeftButtonDown = (NSEvent.pressedMouseButtons & 1) != 0
        if policy.handleFocusLost(isLeftMouseButtonDown: isLeftButtonDown) == .dismiss {
            closePanel()
        } else if policy.hasPendingOutsidePress {
            startReleaseWatcher()
        }
    }

    private func handleLeftMouseReleased(at point: CGPoint) {
        cleanup.clearTask(forKey: TaskKey.releaseWatcher)
        if policy.handleLeftMouseReleased(at: point, panelFrame: panel.frame) == .dismiss {
            closePanel()
        }
    }

    private func handleEscapeKey() {
        if policy.handleEscapeKey() == .dismiss {
            closePanel()
        }
    }

    private func handleMenuDidBeginTracking() {
        cleanup.clearTask(forKey: TaskKey.releaseWatcher)
        policy.menuDidBeginTracking()
    }

    private func handleMenuDidEndTracking() {
        policy.menuDidEndTracking()
    }

    private func startReleaseWatcher() {
        // CoreDrag can swallow global leftMouseUp events during Finder drags, so also
        // watch NSEvent.pressedMouseButtons while an outside press is active.
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, self.isPanelOpen else { return }
                guard self.policy.hasPendingOutsidePress else { return }
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.handleLeftMouseReleased(at: NSEvent.mouseLocation)
                    return
                }
            }
        }
        cleanup.setTask(task, forKey: TaskKey.releaseWatcher)
    }
}

@MainActor
private final class MenuBarPanel: NSPanel {
    var onEscape: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
private final class RoundedPanelContainerView: NSView {
    private let cornerRadius: CGFloat

    init(frame: NSRect, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
        wantsLayer = true
        applyCornerMask()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        applyCornerMask()
    }

    private func applyCornerMask() {
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }
}

@MainActor
private final class SizingHostingView<Content: View>: NSHostingView<Content> {
    var onIntrinsicContentSizeInvalidated: (@MainActor () -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onIntrinsicContentSizeInvalidated?()
    }
}
