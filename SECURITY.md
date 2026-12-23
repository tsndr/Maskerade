# Security Policy

## Supported Versions

Security fixes are provided for the latest release of Maskerade on macOS 26.0+.

| Version | Supported |
| --- | --- |
| Latest release | Yes |
| Older releases | No |

## Reporting a Vulnerability

Please do not open a public GitHub issue for suspected security vulnerabilities.

Instead, report vulnerabilities privately through [GitHub Security Advisories](https://github.com/tsndr/Maskerade/security/advisories/new).

Please include as much of the following as you can:

- A clear description of the vulnerability and its impact
- Steps to reproduce or a minimal proof of concept
- Affected Maskerade version and macOS version
- Any suggested fix or mitigation, if you have one

You can expect an initial acknowledgment within 7 days. Once confirmed, a fix will be prepared and released before public disclosure.

## Security Model & Transparency

Maskerade is designed to stay minimal, verifiable, and auditable:

- **Minimal, read-only network access:** Maskerade collects no analytics or telemetry. Its only network requests are automatic update checks against `github.com/tsndr/Maskerade` (`releases/latest/download/update.json` and signed release DMGs) on launch, once per day in the background, and at most once per hour when the popover is opened (disabled for local dev builds and Homebrew Cask installations).
- **Zero third-party dependencies:** The app is built entirely with native Apple frameworks in Swift 6 (`Foundation`, `CryptoKit`, `Security`, `AppKit`, `SwiftUI`, `CoreGraphics`, `ImageIO`, `ServiceManagement`).
- **Cryptographically verified updates:** Before installing an update, Maskerade validates the manifest URL against `github.com/tsndr/Maskerade`, verifies the DMG's SHA-256 digest with `CryptoKit`, checks the extracted app bundle's Developer ID code signature, Hardened Runtime, and matching Apple Developer Team ID via `Security.framework`, verifies Apple notarization via `spctl`, and blocks version downgrades.
- **Hardened, signed, and notarized releases:** Official GitHub Release DMGs are built with Hardened Runtime, signed with a Developer ID Application certificate, notarized by Apple, and published alongside `.dmg.sha256` checksum files and `update.json`.
- **Why Maskerade is non-sandboxed:** Updating wallpapers across all virtual desktops (Spaces) requires reading and atomically updating `~/Library/Application Support/com.apple.wallpaper/Store/Index.plist` (after saving a one-time backup to `~/Library/Application Support/Maskerade/Backups/Index.plist.bak`), clearing `WallpaperAgent`'s cache, and restarting the current user's `WallpaperAgent` process. Maskerade never requests root privileges and falls back to `NSWorkspace.setDesktopImageURL` if direct plist access is unavailable.

## Verifying Downloads

Every official release includes a matching `.dmg.sha256` file on [GitHub Releases](https://github.com/tsndr/Maskerade/releases). You can verify both the SHA-256 checksum and Apple's code signature before running the app:

```sh
shasum -a 256 -c Maskerade-<version>.dmg.sha256
spctl -a -vvv -t open --context context:primary-signature Maskerade-<version>.dmg
```
