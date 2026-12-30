import AppKit
import CoreGraphics

@MainActor
protocol DisplayInspecting: Sendable {
    func connectedDisplays() -> [DisplayProfile]
    func screen(for uuid: String) -> NSScreen?
    func screens(for uuids: Set<String>) -> [String: NSScreen]
    func activeSpaces(for displays: [DisplayProfile]) -> ActiveSpaceSnapshot?
    var isMenuBarAutoHiddenOnDesktop: Bool { get }
    var screensHaveSeparateSpaces: Bool { get }
}

extension DisplayInspecting {
    var screensHaveSeparateSpaces: Bool { true }

    func activeSpaces(for displays: [DisplayProfile]) -> ActiveSpaceSnapshot? {
        nil
    }

    func screens(for uuids: Set<String>) -> [String: NSScreen] {
        var matched: [String: NSScreen] = [:]
        matched.reserveCapacity(uuids.count)
        for uuid in uuids {
            if let screen = screen(for: uuid) {
                matched[uuid] = screen
            }
        }
        return matched
    }
}

@MainActor
struct DisplayInspector: DisplayInspecting {
    private struct ValidScreenEntry {
        let index: Int
        let screen: NSScreen
        let displayID: CGDirectDisplayID
        let uuid: String
        let pixelWidth: Int
        let pixelHeight: Int
        let scale: CGFloat
    }

    var isMenuBarAutoHiddenOnDesktop: Bool {
        CFPreferencesCopyAppValue("_HIHideMenuBar" as CFString, kCFPreferencesAnyApplication) as? Bool ?? false
    }

    var screensHaveSeparateSpaces: Bool {
        NSScreen.screensHaveSeparateSpaces
    }

    func activeSpaces(for displays: [DisplayProfile]) -> ActiveSpaceSnapshot? {
        let primaryUUID = displays.first(where: \.isPrimary)?.uuid ?? displays.first?.uuid
        return ActiveSpaceSnapshot.current(
            primaryDisplayUUID: primaryUUID,
            screensHaveSeparateSpaces: screensHaveSeparateSpaces
        )
    }

    func connectedDisplays() -> [DisplayProfile] {
        let screens = NSScreen.screens
        guard let mainScreen = screens.first else {
            return []
        }

        let mainHeight = mainScreen.frame.size.height
        var seenUUIDs = Set<String>()
        var validEntries: [ValidScreenEntry] = []
        validEntries.reserveCapacity(screens.count)

        for (index, screen) in screens.enumerated() {
            guard let displayID = Self.displayID(for: screen) else {
                Log.display.warning("Skipping screen at index \(index, privacy: .public): missing CGDirectDisplayID")
                continue
            }
            guard let uuid = Self.displayUUID(for: displayID) else {
                Log.display.warning("Skipping display \(displayID, privacy: .public): missing UUID")
                continue
            }
            guard seenUUIDs.insert(uuid).inserted else {
                Log.display.warning("Skipping duplicate display UUID \(uuid, privacy: .public)")
                continue
            }
            guard CGDisplayIsActive(displayID) != 0, CGDisplayIsAsleep(displayID) == 0 else {
                Log.display.debug("Skipping inactive or asleep display \(uuid, privacy: .public)")
                continue
            }

            let frame = screen.frame
            let scale = screen.backingScaleFactor
            guard frame.size.width.isFinite,
                  frame.size.height.isFinite,
                  frame.size.width > 0,
                  frame.size.height > 0,
                  scale.isFinite,
                  scale > 0
            else {
                Log.display.debug("Skipping display \(uuid, privacy: .public) with invalid geometry or scale")
                continue
            }

            let pixelWidth = Int((frame.size.width * scale).rounded())
            let pixelHeight = Int((frame.size.height * scale).rounded())
            guard pixelWidth > 0, pixelHeight > 0 else {
                Log.display.debug("Skipping display \(uuid, privacy: .public) with non-positive pixel size")
                continue
            }

            validEntries.append(
                ValidScreenEntry(
                    index: index,
                    screen: screen,
                    displayID: displayID,
                    uuid: uuid,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight,
                    scale: scale
                )
            )
        }

        let needsMenuBarWindowBounds = validEntries.contains { entry in
            let frame = entry.screen.frame
            let visibleTopInset = max(0, frame.maxY - entry.screen.visibleFrame.maxY)
            return entry.screen.safeAreaInsets.top <= 0 && visibleTopInset <= 0
        }
        let menuBarBounds = needsMenuBarWindowBounds ? Self.onScreenMenuBarWindowBounds() : []

        return validEntries.map { entry in
            let menuBarHeightPx = DisplayProfile.computeMenuBarHeightPx(
                frame: entry.screen.frame,
                visibleFrame: entry.screen.visibleFrame,
                safeAreaTop: entry.screen.safeAreaInsets.top,
                backingScaleFactor: entry.scale,
                mainScreenHeight: mainHeight,
                menuBarWindowBounds: menuBarBounds
            )

            return DisplayProfile(
                displayID: entry.displayID,
                uuid: entry.uuid,
                localizedName: entry.screen.localizedName,
                pixelWidth: entry.pixelWidth,
                pixelHeight: entry.pixelHeight,
                backingScaleFactor: entry.scale,
                menuBarHeightPx: menuBarHeightPx,
                isBuiltIn: CGDisplayIsBuiltin(entry.displayID) != 0,
                isPrimary: entry.index == 0
            )
        }
    }

    func screen(for uuid: String) -> NSScreen? {
        screens(for: [uuid])[uuid]
    }

    func screens(for uuids: Set<String>) -> [String: NSScreen] {
        guard !uuids.isEmpty else { return [:] }
        var matched: [String: NSScreen] = [:]
        matched.reserveCapacity(uuids.count)
        for screen in NSScreen.screens {
            guard let displayID = Self.displayID(for: screen),
                  let screenUUID = Self.displayUUID(for: displayID),
                  uuids.contains(screenUUID),
                  matched[screenUUID] == nil
            else {
                continue
            }
            matched[screenUUID] = screen
            if matched.count == uuids.count {
                break
            }
        }
        return matched
    }

    static func filterMenuBarWindowBounds(
        from windowInfoList: [[String: Any]],
        menuLevel: Int = Int(CGWindowLevelForKey(.mainMenuWindow))
    ) -> [CGRect] {
        var boundsList: [CGRect] = []
        for info in windowInfoList {
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  layer == menuLevel
            else {
                continue
            }

            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha.isFinite, alpha > 0 else {
                continue
            }

            guard let ownerName = info[kCGWindowOwnerName as String] as? String,
                  ownerName == "Window Server" || ownerName == "WindowServer"
            else {
                continue
            }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.origin.x.isFinite,
                  rect.origin.y.isFinite,
                  rect.size.width.isFinite,
                  rect.size.height.isFinite,
                  rect.size.height > 0,
                  rect.size.height <= DisplayProfile.maxMenuBarHeightPoints
            else {
                continue
            }

            boundsList.append(rect)
        }
        return boundsList
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }

    private static func displayUUID(for displayID: CGDirectDisplayID) -> String? {
        guard let unmanagedUUID = CGDisplayCreateUUIDFromDisplayID(displayID) else {
            return nil
        }
        let cfUUID = unmanagedUUID.takeRetainedValue()
        return CFUUIDCreateString(nil, cfUUID) as String?
    }

    private static func onScreenMenuBarWindowBounds() -> [CGRect] {
        guard let windowInfoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        return filterMenuBarWindowBounds(from: windowInfoList)
    }
}
