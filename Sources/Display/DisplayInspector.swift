import AppKit
import CoreGraphics

@MainActor
protocol DisplayInspecting: Sendable {
    func connectedDisplays() -> [DisplayProfile]
    func screen(for uuid: String) -> NSScreen?
    func screens(for uuids: Set<String>) -> [String: NSScreen]
    var isMenuBarAutoHiddenOnDesktop: Bool { get }
}

extension DisplayInspecting {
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
    var isMenuBarAutoHiddenOnDesktop: Bool {
        CFPreferencesCopyAppValue("_HIHideMenuBar" as CFString, kCFPreferencesAnyApplication) as? Bool ?? false
    }

    func connectedDisplays() -> [DisplayProfile] {
        let screens = NSScreen.screens
        guard let mainScreen = screens.first else {
            return []
        }

        let mainHeight = mainScreen.frame.size.height
        let menuBarBounds = Self.onScreenMenuBarWindowBounds()
        var seenUUIDs = Set<String>()

        return screens.compactMap { screen in
            guard let displayID = Self.displayID(for: screen),
                  let uuid = Self.displayUUID(for: displayID),
                  seenUUIDs.insert(uuid).inserted
            else {
                return nil
            }

            let frame = screen.frame
            let scale = screen.backingScaleFactor
            let pixelWidth = Int((frame.size.width * scale).rounded())
            let pixelHeight = Int((frame.size.height * scale).rounded())
            let menuBarHeightPx = DisplayProfile.computeMenuBarHeightPx(
                frame: frame,
                visibleFrame: screen.visibleFrame,
                safeAreaTop: screen.safeAreaInsets.top,
                backingScaleFactor: scale,
                mainScreenHeight: mainHeight,
                menuBarWindowBounds: menuBarBounds
            )

            return DisplayProfile(
                displayID: displayID,
                uuid: uuid,
                localizedName: screen.localizedName,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                backingScaleFactor: scale,
                menuBarHeightPx: menuBarHeightPx,
                isBuiltIn: CGDisplayIsBuiltin(displayID) != 0
            )
        }
    }

    func screen(for uuid: String) -> NSScreen? {
        for screen in NSScreen.screens {
            guard let displayID = Self.displayID(for: screen),
                  let screenUUID = Self.displayUUID(for: displayID)
            else {
                continue
            }
            if screenUUID == uuid {
                return screen
            }
        }
        return nil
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

            let ownerName = info[kCGWindowOwnerName as String] as? String
            guard ownerName == nil || ownerName == "Window Server" || ownerName == "WindowServer" else {
                continue
            }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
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
