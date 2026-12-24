# Releasing Maskerade

This guide covers runner prerequisites, configuring signing secrets, cutting releases, and maintaining the official Homebrew Cask.

## Prerequisites

- **Self-hosted runner:** `.github/workflows/release.yml` requires an online GitHub Actions runner with the labels `[self-hosted, macOS, ARM64]`, Xcode 26.0+, Homebrew, `xcodegen`, and `gh`.

## 1. One-Time GitHub Secrets Setup

Add the following repository secrets under **Settings > Secrets and variables > Actions** on GitHub (`tsndr/Maskerade`):

| Secret | Required | Description |
| --- | --- | --- |
| `APPLE_CERTIFICATE_BASE64` | Yes | Base64-encoded `.p12` export of your **Developer ID Application** certificate and private key |
| `APPLE_CERTIFICATE_PASSWORD` | Yes | Password used when exporting the `.p12` certificate |
| `DEVELOPER_ID_APPLICATION` | Yes | Exact signing identity string, e.g. `Developer ID Application: Your Name (TEAMID)` |
| `APPLE_TEAM_ID` | Recommended | 10-character Apple Developer Team ID |
| `APP_STORE_CONNECT_API_KEY_BASE64` | Yes | Base64-encoded `.p8` App Store Connect API private key (App Manager or Developer role) |
| `APP_STORE_CONNECT_API_KEY_ID` | Yes | 10-character Key ID from App Store Connect |
| `APP_STORE_CONNECT_API_ISSUER_ID` | Yes | Issuer UUID from App Store Connect |
| `HOMEBREW_GITHUB_API_TOKEN` | Optional | GitHub Personal Access Token (`public_repo` scope) used by `brew bump-cask-pr` (prefer a dedicated bot account rather than a personal account) |

### Exporting secrets on macOS

1. Open **Keychain Access**, select your **Developer ID Application** certificate (including its private key), and export it as `DeveloperIDApplication.p12`.
2. In App Store Connect (**Users and Access > Integrations > App Store Connect API**), create a key and download `AuthKey_<KEY_ID>.p8`.
3. Encode both files as single-line Base64 and check your signing identity string:

```sh
# Copy Base64-encoded .p12 certificate to clipboard (for APPLE_CERTIFICATE_BASE64)
base64 -i DeveloperIDApplication.p12 | tr -d '\n' | pbcopy

# Copy Base64-encoded .p8 API key to clipboard (for APP_STORE_CONNECT_API_KEY_BASE64)
base64 -i AuthKey_XXXXXXXXXX.p8 | tr -d '\n' | pbcopy

# Print the exact DEVELOPER_ID_APPLICATION identity string
security find-identity -v -p codesigning
```

Delete both the temporary `DeveloperIDApplication.p12` certificate export and the temporary `AuthKey_<KEY_ID>.p8` private key from disk once saved to GitHub Secrets.

## 2. Cutting a Release

### Before tagging

1. Update `CHANGELOG.md` and review release notes for the version being cut (for example, `v1.0.0`).
2. Commit those updates on `main` and confirm the `[self-hosted, macOS, ARM64]` runner is online.

### Standard tag release

Create and push an annotated `vX.Y.Z` tag to the `origin` remote (the tag is stamped into `Info.plist` at build time; `project.yml` keeps a static `0.0.0` placeholder for local dev builds):

```sh
git tag -a v1.0.0 -m "Release v1.0.0"
git push origin v1.0.0
```

The `Release` workflow (`.github/workflows/release.yml`) automatically:

- Runs unit tests (`make test`) and pipeline contract tests (`./scripts/test-release-pipeline.sh`).
- Builds a universal (`arm64` + `x86_64`) Release app with Hardened Runtime, signs, notarizes, staples, and verifies `Maskerade.app` (`spctl`), then packages `Maskerade-X.Y.Z.dmg`, signs and notarizes the DMG, staples its ticket, and verifies Gatekeeper assessment (`spctl`).
- Generates `update.json` (used by the built-in auto-updater via `releases/latest/download/update.json`) and renders/syntax-checks `maskerade.rb`.
- Uploads `Maskerade-X.Y.Z.dmg`, `Maskerade-X.Y.Z.dmg.sha256`, `update.json`, and `maskerade.rb` as workflow artifacts.
- Publishes the GitHub Release `vX.Y.Z` with generated release notes and attached DMG, SHA-256 checksum, and `update.json`.
- Runs `bump-homebrew-cask` if `HOMEBREW_GITHUB_API_TOKEN` is set and the cask already exists in `Homebrew/homebrew-cask`.

### Manual dry run (`workflow_dispatch`)

To test the build and packaging pipeline without publishing a GitHub Release or bumping Homebrew:

1. Open **Actions > Release > Run workflow** (or run `gh workflow run release.yml -f dry_run=true`).
2. Optionally enter a `version` (defaults to `0.0.0` for dry runs; required when `dry_run` is `false`).
3. Leave `dry_run` checked (`true`).

If signing secrets are configured, the dry run tests full Developer ID signing and notarization. If `APPLE_CERTIFICATE_BASE64` is not set yet, the dry run falls back to ad-hoc signing (`--allow-adhoc --skip-notarize`) so packaging and cask rendering can still be verified end-to-end.

## 3. Submitting the Initial Homebrew Cask

Until `maskerade` is accepted into `Homebrew/homebrew-cask`, the `bump-homebrew-cask` job exits cleanly with instructions and does not fail releases.

### Prerequisites

- **Notability thresholds**: Official `Homebrew/homebrew-cask` requires GitHub repositories to meet its [acceptable casks criteria](https://docs.brew.sh/Acceptable-Casks#finding-a-home-for-your-cask) (at least 75 stars, 30 forks, or 30 watchers for third-party submissions, or 225 stars, 90 forks, or 90 watchers for self-submissions).
- **Published signed release**: Cut at least one signed and notarized GitHub Release so the DMG download URL is live.

### Opening the initial PR

1. Download `maskerade.rb` from the `maskerade-X.Y.Z` workflow artifact (or generate it locally with `./scripts/render-cask.sh <version> <sha256>`).
2. Ensure you have a local `homebrew/cask` tap and copy `maskerade.rb` into place:

```sh
brew tap --force homebrew/cask
cp maskerade.rb "$(brew --repository homebrew/cask)/Casks/m/maskerade.rb"
```

3. Run strict Homebrew audit, style checks, and a local install test. On Homebrew 4+, set `HOMEBREW_NO_INSTALL_FROM_API=1` so Homebrew loads your local cask file instead of the JSON API:

```sh
HOMEBREW_NO_INSTALL_FROM_API=1 brew audit --cask --new --strict maskerade
HOMEBREW_NO_INSTALL_FROM_API=1 brew style --fix maskerade
HOMEBREW_NO_INSTALL_FROM_API=1 brew install --cask maskerade
```

4. Commit `Casks/m/maskerade.rb` on a branch in your fork of `Homebrew/homebrew-cask` and open a pull request.

### Automatic bumps on subsequent releases

Once the initial PR is merged into `Homebrew/homebrew-cask` and `HOMEBREW_GITHUB_API_TOKEN` is configured, every future published release detects `homebrew/cask/maskerade` and automatically runs:

```sh
brew bump-cask-pr --no-browse --version="$VERSION" --sha256="$SHA256" maskerade
```
