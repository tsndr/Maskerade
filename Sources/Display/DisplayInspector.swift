import AppKit
import ColorSync
import CoreGraphics

@MainActor
struct DisplayInspector {
    func connectedDisplays() -> [DisplayProfile] {
        let screens = NSScreen.screens
        guard let mainScreen = screens.first else {
            return []
        }

        let mainHeight = mainScreen.frame.size.height
        let menuBarBounds = Self.onScreenMenuBarWindowBounds()

        return screens.compactMap { screen in
            guard let displayID = Self.displayID(for: screen),
                  let uuid = Self.displayUUID(for: displayID)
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
                menuBarHeightPx: menuBarHeightPx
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
        let menuLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        guard let windowInfoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var boundsList: [CGRect] = []
        for info in windowInfoList {
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  layer == menuLevel,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict)
            else {
                continue
            }
            boundsList.append(rect)
        }
        return boundsList
    }
}
