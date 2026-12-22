<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/icon-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/icon-light.png">
    <img src="docs/assets/icon-light.png" width="128" height="128" alt="Maskerade app icon">
  </picture>
</p>

<h1 align="center">Maskerade</h1>

<p align="center">
  <strong>Blacked-out menu bars and continuous rounded wallpaper corners, automatically fitted to every connected display and virtual desktop on macOS.</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26.0%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 26.0+">
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0">
  <img src="https://img.shields.io/badge/UI-SwiftUI-0A84FF?style=flat-square&logo=swift&logoColor=white" alt="SwiftUI">
  <img src="https://img.shields.io/badge/License-MIT-22C55E?style=flat-square" alt="MIT License">
</p>

<br>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/popover-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/popover-light.png">
    <img src="docs/assets/popover-dark.png" width="560" alt="Maskerade menu bar popover">
  </picture>
</p>

---

## Why Maskerade?

If you like masking your macOS wallpapers with a pure-black menu bar strip and rounded corners that match macOS window curvature, static scripts break down as soon as you plug in an external display: the built-in display's notch height, resolution, and aspect ratio don't match an external monitor, leaving misaligned black bars across screens and Spaces.

**Maskerade** solves this automatically from the menu bar. Pick a single source image (or drop it onto the popover), and Maskerade measures each connected screen's exact pixel geometry and menu bar height, renders per-display masked wallpapers, and keeps every connected display and virtual desktop (Space) in sync.

<p align="center">
  <img src="docs/assets/multi-display-showcase.png" width="820" alt="Per-display wallpaper masking on Built-in Retina Display and Studio Display">
</p>

---

## Features

- **Per-display geometry & menu bar detection:** Measures each screen's exact pixel dimensions, backing scale factor, notch safe area (`safeAreaInsets.top`), `visibleFrame`, and on-screen menu bar windows (`kCGMainMenuWindowLevelKey`).
- **Apple continuous rounded corners:** Renders a pure-black menu bar strip and masks all four wallpaper corners using Apple's continuous corner Bezier curve (`16.3 pt`, scaled per display) while preserving RGB color spaces and EXIF orientation.
- **Every virtual desktop (Space) in sync:** Updates all connected displays across every Space in a single batched pass, and watches Space switches to catch newly created Spaces automatically.
- **Hot-plug, wake & lock aware:** Debounces display connect/disconnect, scaling, arrangement, and wake events so Thunderbolt docks and clamshell transitions settle cleanly with zero thrashing. Events triggered while the screen is locked are deferred until unlock (`com.apple.screenIsUnlocked`).
- **Fast cache & zero unnecessary flashes:** Rendered wallpapers are cached by source SHA-256 and display geometry for instant monitor reconnection. Cache hits skip re-rendering and UI state flashes, and if `Index.plist` is already in sync on launch or wake, Maskerade skips restarting `WallpaperAgent` completely.
- **Stay out of your way:** Supports **Launch at Login** (`SMAppService`) and **Hide menubar icon** (keeps running silently in the background; open Maskerade again from Spotlight or Finder to bring the icon back).

---

## Requirements

- **macOS 26.0+**
- **Xcode 26.0+**
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (`brew install xcodegen`)

---

## Install

### Homebrew

Once published to `homebrew/cask`:

```sh
brew install --cask maskerade
```

### Direct Download

Download `Maskerade-<version>.dmg` from [GitHub Releases](https://github.com/tsndr/Maskerade/releases), open the disk image, and drag **Maskerade.app** into `/Applications`.

Maintainers cutting signed and notarized releases should see [docs/RELEASING.md](docs/RELEASING.md).

---

## Build & Install

```sh
# Build Release and install to /Applications/Maskerade.app
make install
```

Run `make` with no arguments to see all available commands:

```text
Available commands:
  help           List available commands
  project        Generate Maskerade.xcodeproj with XcodeGen
  build          Build Debug configuration
  release        Build Release configuration
  package        Build local ad-hoc universal DMG
  test           Run unit tests
  test-release   Run release pipeline tests
  run            Build Debug and launch Maskerade.app
  install        Build Release and install to /Applications
  uninstall      Remove Maskerade.app from /Applications
  clean          Remove build artifacts and generated Xcode project
```

To open in Xcode directly:

```sh
make project
open Maskerade.xcodeproj
```

---

## How It Works

1. **Display inspection** (`DisplayInspector`) queries `NSScreen.screens` alongside Quartz `CGWindowListCopyWindowInfo` menu bar bounds and `CGDisplayCreateUUIDFromDisplayID` so even inactive external monitors report accurate menu bar heights.
2. **Rendering** (`WallpaperRenderer`) decodes the source image via `ImageIO` with EXIF transforms, aspect-fills it below the menu bar strip into a `CoreGraphics` bitmap context, and fills all four corners with Apple's continuous corner curves at `0.95` quality.
3. **Caching** (`SourceStore`) copies the selected source wallpaper and stores rendered outputs under `~/Library/Application Support/Maskerade/Rendered/` keyed by `<sha256>_<w>x<h>_s<scale>_b<bar>_r16.3.<ext>`, busting macOS's wallpaper URL cache automatically whenever anything changes.
4. **Hybrid multi-Space application** (`IndexPlistStore` + `WallpaperApplier`) backs up `~/Library/Application Support/com.apple.wallpaper/Store/Index.plist` once (`Index.plist.maskerade.bak`), atomically updates `Displays[uuid]` and every `Spaces[*].Displays[uuid]` for all connected displays (converting `"linked"` entries to `"individual"` while preserving `"Idle"` lock-screen settings and resolving symlinks when verifying sync state), clears the `WallpaperAgent` cache, and restarts `WallpaperAgent` once per batch. On Space switches, or if a future macOS update changes the plist schema, it automatically catches up or falls back via `NSWorkspace.setDesktopImageURL`.

> [!NOTE]
> Maskerade runs non-sandboxed so it can update macOS's multi-Space wallpaper store (`Index.plist`). Clearing `WallpaperAgent`'s cache may trigger a one-time macOS permission prompt; even if declined, unique cache-busted filenames keep updates working cleanly.

---

## Project Structure

```text
.
├── Makefile
├── project.yml
├── Resources/
│   ├── AppIcon.icon/             # Layered macOS 26+ Liquid Glass icon bundle
│   ├── Assets.xcassets/
│   ├── Info.plist
│   └── Maskerade.entitlements
├── Sources/
│   ├── App/                      # MaskeradeApp, WallpaperCoordinator
│   ├── Display/                  # DisplayProfile, DisplayInspector, DisplayMonitor
│   ├── Rendering/                # WallpaperRenderer (CoreGraphics / ImageIO)
│   ├── System/                   # LoginItemManager (SMAppService)
│   ├── UI/                       # MenuBarView
│   └── Wallpaper/                # SourceStore, IndexPlistStore, WallpaperApplier
└── Tests/                        # Unit tests for rendering, geometry, plist & store
```
