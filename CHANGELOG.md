# Changelog

All notable changes to Maskerade are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0]

### Added

- **Per-display menu bar and corner masking:** Automatically measures each connected display's pixel dimensions, backing scale factor, notch safe area, and menu bar height to render a pure-black menu bar strip with Apple 16.3 pt continuous rounded corners.
- **All-Spaces sync with automatic backup:** Updates all connected displays across every virtual desktop (Space) in a single batched pass and saves a one-time backup of the original macOS wallpaper store (`Index.plist.bak`).
- **Full-screen safety:** Avoids disruptive wallpaper updates while full-screen apps or spaces are active and defers display or wake events until unlocked.
- **Wide-gamut rendering and geometry caching:** Preserves wide-gamut RGB color spaces (such as Display P3) and EXIF orientation via CoreGraphics and ImageIO while safely mapping extended-range / HDR inputs to 8-bit Display P3, with SHA-256 geometry caching, render deduplication across identical displays, and low-resolution upscale warnings.
- **Menu bar integration:** Opens centered under the menu bar icon when space allows (clamping cleanly at screen edges), and supports Launch at Login (`SMAppService`) and Hide menubar icon mode (reopen Maskerade from Spotlight or Finder to show the icon again).
- **Signed and notarized distribution:** Universal (`arm64` + `x86_64`) DMG for macOS 26.0+ with SHA-256 checksums and Homebrew Cask packaging.
