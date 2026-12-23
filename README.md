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
  <a href="https://tsndr.github.io/Maskerade/">Website</a>
  ·
  <a href="https://github.com/tsndr/Maskerade/releases">Releases</a>
  ·
  <a href="CHANGELOG.md">Changelog</a>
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
    <img src="docs/assets/popover-dark.png" width="560" height="500" alt="Maskerade menu bar popover">
  </picture>
</p>

---

## Why Maskerade?

If you like masking your macOS wallpapers with a pure-black menu bar strip and rounded corners that match macOS window curvature, static scripts break down as soon as you plug in an external display: the built-in display's notch height, resolution, and aspect ratio don't match an external monitor, leaving misaligned black bars across screens and Spaces.

**Maskerade** solves this automatically from the menu bar. Pick or drop one or more wallpapers (or an entire folder) for all displays or customize individual monitors, and Maskerade measures each connected screen's exact pixel geometry and menu bar height, renders per-display masked wallpapers, and keeps every connected display and virtual desktop (Space) in sync, including native macOS shuffling.

Explore Maskerade on the [Maskerade website](https://tsndr.github.io/Maskerade/).

<p align="center">
  <img src="docs/assets/multi-display-showcase.png" width="820" height="363" alt="Per-display wallpaper masking on Built-in Retina Display and Studio Display">
</p>

---

## Features

- **Per-display wallpapers & overrides:** Share a default wallpaper or playlist across all screens, or click any connected display (or drop images directly onto it) to assign a custom wallpaper or shuffle playlist remembered by display UUID across disconnects.
- **Native macOS wallpaper shuffling:** Add multiple images or drop a folder to shuffle wallpapers per screen at configurable intervals (every 5 min, 15 min, 30 min, hour, day, on wake, or on login) in random or sequential order, written natively into macOS's `Index.plist` with an automatic app-managed fallback if `Index.plist` is unavailable.
- **Per-display geometry & menu bar detection:** Measures each screen's exact pixel dimensions, backing scale factor, notch safe area (`safeAreaInsets.top`), `visibleFrame`, and on-screen menu bar windows (`kCGMainMenuWindowLevelKey`).
- **Apple continuous rounded corners:** Renders a pure-black menu bar strip and masks all four wallpaper corners using Apple's continuous corner Bezier curve (`16.3 pt`, scaled per display), preserving wide-gamut RGB color spaces (like Display P3) and EXIF orientation while safely mapping extended-range / HDR inputs to 8-bit Display P3.
- **Every virtual desktop (Space) in sync:** Updates all connected displays across every Space in a single batched pass, and watches Space switches to catch newly created Spaces automatically.
- **Hot-plug, wake, full-screen & lock aware:** Debounces display connect/disconnect, scaling, arrangement, and wake events so Thunderbolt docks and clamshell transitions settle cleanly with zero thrashing. Events triggered while locked or in full-screen are handled safely without jarring transitions.
- **Fast cache & zero unnecessary flashes:** Rendered wallpapers are cached by source SHA-256 prefix and display geometry for instant monitor reconnection, and displays sharing identical geometry deduplicate to a single render. Cache hits skip re-rendering and UI state flashes, and if `Index.plist` is already in sync on launch or wake, Maskerade skips restarting `WallpaperAgent` completely.
- **Stays out of your way:** Opens centered beneath its menu bar icon when space allows (clamping cleanly at screen edges), and supports **Launch at Login** (`SMAppService`) and **Hide menubar icon** (keeps running silently in the background; open Maskerade again from Spotlight or Finder to bring the icon back).
- **Built-in verified updates:** Automatically checks GitHub Releases on startup, daily in the background, and up to once per hour when opened. Downloads are verified with SHA-256, Apple Developer ID Team ID pinning, and Gatekeeper notarization checks before prompting to install and restart. Disabled automatically for local dev builds and Homebrew Cask installations (which update via `brew upgrade`).

---

## Requirements

### Running Maskerade

- **macOS 26.0+** (universal binary for Apple Silicon and Intel)

### Building from source

- **Xcode 26.0+**
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (`brew install xcodegen`)

---

## Install

Download `Maskerade-<version>.dmg` from [GitHub Releases](https://github.com/tsndr/Maskerade/releases), open the disk image, and drag **Maskerade.app** into `/Applications`.

To verify the downloaded DMG against its published SHA-256 checksum, download the matching `.dmg.sha256` file into the same directory and run:

```sh
shasum -a 256 -c Maskerade-1.0.0.dmg.sha256
```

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
  release        Build universal Release configuration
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
2. **Rendering** (`WallpaperRenderer`) decodes each source image via `ImageIO` with EXIF transforms, aspect-fills it below the menu bar strip into a `CoreGraphics` bitmap context, and fills all four corners with Apple's continuous corner curves at `0.95` quality.
3. **Caching & library** (`SourceStore`, `WallpaperLibrary`) stores deduplicated source images, the shared default playlist, and per-display overrides under `~/Library/Application Support/Maskerade/`, and caches rendered outputs under `Rendered/` keyed by `<sha256>_<w>x<h>_s<scale>_b<bar>_r16.3.<ext>`. This busts macOS's wallpaper URL cache automatically whenever anything changes while keeping disconnected displays' overrides intact.
4. **Hybrid multi-Space & native shuffle application** (`IndexPlistStore`, `WallpaperApplier`, `FallbackShuffleScheduler`) backs up `~/Library/Application Support/com.apple.wallpaper/Store/Index.plist` once (`~/Library/Application Support/Maskerade/Backups/Index.plist.bak`, with compatibility for legacy `Index.plist.maskerade.bak`), atomically updates `Displays[uuid]` and every `Spaces[*].Displays[uuid]` with per-display single images or native `Content.Shuffle` playlists (converting `"linked"` entries to `"individual"` while preserving `"Idle"` lock-screen settings and resolving symlinks when verifying sync state), clears the `WallpaperAgent` cache, and restarts `WallpaperAgent` once per batch. On Space switches, or if a future macOS update changes the plist schema, it automatically catches up or falls back via `NSWorkspace.setDesktopImageURL` with an app-managed shuffle scheduler.

> [!NOTE]
> Maskerade runs non-sandboxed so it can update macOS's multi-Space wallpaper store (`Index.plist`). Clearing `WallpaperAgent`'s cache may trigger a one-time macOS permission prompt; even if declined, unique cache-busted filenames keep updates working cleanly.

---

## Uninstall & Restore Original Wallpapers

1. Disable **Launch at Login** in Maskerade and quit the app.
2. Remove `/Applications/Maskerade.app` (or run `make uninstall`).
3. To revert your displays and Spaces to your pre-Maskerade wallpaper store backup, copy the backup back into place and restart `WallpaperAgent`:

```sh
# Primary backup location (use the legacy path below if upgrading from an older local build)
cp "$HOME/Library/Application Support/Maskerade/Backups/Index.plist.bak" \
   "$HOME/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
# Legacy backup fallback:
# cp "$HOME/Library/Application Support/com.apple.wallpaper/Store/Index.plist.maskerade.bak" \
#    "$HOME/Library/Application Support/com.apple.wallpaper/Store/Index.plist"

killall WallpaperAgent
```

4. Remove Maskerade's support files and preferences:

```sh
rm -rf "$HOME/Library/Application Support/Maskerade"
rm -rf "$HOME/Library/Caches/dev.tsndr.maskerade"
rm -f "$HOME/Library/Preferences/dev.tsndr.maskerade.plist"
```

---

## Troubleshooting

- **One-time macOS permission prompt:** Clearing `WallpaperAgent`'s cache may prompt macOS for permission to access another app's container. You can allow it for faster cache cleanup, or decline it: unique cache-busted filenames keep wallpaper updates working either way.
- **Yellow upscale indicator:** A yellow warning triangle next to a display means the selected source image is smaller than that screen's native pixel resolution and had to be upscaled. Choose a higher-resolution source image for sharper output.
- **Orange "Active Space fallback" banner:** If macOS prevents direct updates to `Index.plist` or changes its schema, Maskerade falls back to `NSWorkspace.setDesktopImageURL` for the currently active Space and automatically catches up as you switch Spaces.
- **Launch at Login not activating:** Make sure Maskerade is installed in and launched from `/Applications/Maskerade.app` rather than a mounted DMG volume, then check **System Settings > General > Login Items & Extensions** to approve Maskerade if macOS requests confirmation.
- **Gatekeeper warning on local builds:** Official GitHub Release DMGs are Developer ID signed and notarized. Local `make install` or `make package` builds use ad-hoc signing (`-`), so macOS Gatekeeper may ask you to approve the app in **System Settings > Privacy & Security** (or clear quarantine attributes) on first launch.

---

## Project Structure

```text
.
├── CHANGELOG.md
├── LICENSE
├── Makefile
├── project.yml
├── docs/                         # Release documentation and README visual assets
├── Resources/
│   ├── AppIcon.icon/             # Layered macOS 26+ Liquid Glass icon bundle
│   ├── Assets.xcassets/
│   ├── Info.plist
│   └── Maskerade.entitlements
├── scripts/                      # Release build, notarization, cask rendering & contract tests
├── site/                         # Static marketing website and preview tests
├── Sources/
│   ├── App/                      # MaskeradeApp, WallpaperCoordinator
│   ├── Display/                  # DisplayProfile, DisplayInspector, DisplayMonitor
│   ├── Rendering/                # WallpaperRenderer (CoreGraphics / ImageIO)
│   ├── System/                   # LoginItemManager (SMAppService)
│   ├── UI/                       # MenuBarView, MenuBarWindowPositioner
│   ├── Updates/                  # UpdateManifest, UpdateFetcher, UpdateVerifier, UpdateInstaller, UpdateManager
│   └── Wallpaper/                # WallpaperLibrary, SourceStore, IndexPlistStore, WallpaperApplier, FallbackShuffleScheduler
└── Tests/                        # Unit tests for rendering, geometry, plist & store
```

---

## License

Maskerade is released under the [MIT License](LICENSE).
