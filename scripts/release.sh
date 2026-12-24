#!/usr/bin/env bash
set -euo pipefail

CALLER_PWD="$(pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROJECT_YML="${REPO_ROOT}/project.yml"

VERSION=""
BUILD_NUMBER=""
OUTPUT_DIR="${REPO_ROOT}/build/release"
KEYCHAIN_PATH=""
ALLOW_ADHOC=0
SKIP_NOTARIZE=0
SKIP_TESTS=0

DMG_WINDOW_BOUNDS="200,300,600,428"
DMG_ICON_SIZE="112"
DMG_TEXT_SIZE="13"
DMG_LEFT_ICON_X="165"
DMG_RIGHT_ICON_X="435"
DMG_ICON_Y="228"

usage() {
  cat <<'EOF'
Usage: release.sh [options]

Options:
  --version <X.Y.Z>         Release version (strips optional leading v; defaults to 0.0.0)
  --build-number <int>      Positive integer build number (defaults to CURRENT_PROJECT_VERSION in project.yml)
  --output-dir <path>       Output directory (defaults to <repo_root>/build/release)
  --keychain <path>         Keychain path passed to codesign invocations
  --allow-adhoc             Allow ad-hoc signing when DEVELOPER_ID_APPLICATION is unset
  --skip-notarize           Skip Apple notarization and stapling
  --skip-tests              Skip running unit tests
  -h, --help                Show this help message

Environment variables:
  DEVELOPER_ID_APPLICATION          Developer ID Application signing identity
  APPLE_TEAM_ID                     Apple Developer Team ID (optional for signing, required for Apple ID notarization)
  APP_STORE_CONNECT_API_KEY_PATH    Path to App Store Connect API .p8 key
  APP_STORE_CONNECT_API_KEY_ID      App Store Connect API Key ID
  APP_STORE_CONNECT_API_ISSUER_ID   App Store Connect API Issuer ID
  APPLE_ID                          Apple ID email (alternative to API key notarization)
  APPLE_APP_PASSWORD                App-specific password (alternative to API key notarization)
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

read_project_setting() {
  local key="$1"
  awk -v key="$key" '
    $1 == key ":" {
      val = $2
      gsub(/^["'\'']|["'\'']$/, "", val)
      print val
      exit
    }
  ' "$PROJECT_YML"
}

resolve_path() {
  local path="$1"
  if [[ "$path" == /* ]]; then
    printf '%s\n' "$path"
  else
    printf '%s/%s\n' "$CALLER_PWD" "$path"
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

notarize_artifact() {
  local artifact_path="$1"
  local label="$2"
  local result_json="${WORK_DIR}/notary-${label}.json"
  local err_log="${WORK_DIR}/notary-${label}.err"
  local rc=0

  echo "==> Submitting ${label} for notarization (${NOTARY_AUTH_MODE})"
  xcrun notarytool submit "$artifact_path" \
    --wait \
    --timeout 30m \
    --output-format json \
    "${NOTARY_AUTH_ARGS[@]}" \
    >"$result_json" 2>"$err_log" || rc=$?

  if [[ -s "$result_json" ]]; then
    cat "$result_json"
  fi
  if [[ -s "$err_log" ]]; then
    cat "$err_log" >&2
  fi

  local notary_status=""
  local notary_id=""
  if [[ -s "$result_json" ]]; then
    notary_status="$(ruby -rjson -e 'begin; puts JSON.parse(File.read(ARGV[0]))["status"].to_s; rescue; end' "$result_json")"
    notary_id="$(ruby -rjson -e 'begin; puts JSON.parse(File.read(ARGV[0]))["id"].to_s; rescue; end' "$result_json")"
  fi

  if [[ "$rc" -ne 0 || "$notary_status" != "Accepted" ]]; then
    if [[ -n "$notary_id" ]]; then
      echo "==> Fetching notarization log for submission ${notary_id}" >&2
      xcrun notarytool log "$notary_id" "${NOTARY_AUTH_ARGS[@]}" >&2 || true
    fi
    die "${label} notarization failed (exit: ${rc}, status: '${notary_status:-unknown}', submission id: ${notary_id:-unknown})"
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#*=}"
      shift
      ;;
    --build-number)
      [[ $# -ge 2 ]] || die "--build-number requires a value"
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --build-number=*)
      BUILD_NUMBER="${1#*=}"
      shift
      ;;
    --output-dir)
      [[ $# -ge 2 ]] || die "--output-dir requires a value"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --output-dir=*)
      OUTPUT_DIR="${1#*=}"
      shift
      ;;
    --keychain)
      [[ $# -ge 2 ]] || die "--keychain requires a value"
      KEYCHAIN_PATH="$2"
      shift 2
      ;;
    --keychain=*)
      KEYCHAIN_PATH="${1#*=}"
      shift
      ;;
    --allow-adhoc)
      ALLOW_ADHOC=1
      shift
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=1
      shift
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "unknown option: $1"
      ;;
  esac
done

[[ -f "$PROJECT_YML" ]] || die "project.yml not found at $PROJECT_YML"

PROJECT_BUILD_NUMBER="$(read_project_setting CURRENT_PROJECT_VERSION)"

if [[ -z "$VERSION" ]]; then
  VERSION="0.0.0"
fi
VERSION="${VERSION#v}"

if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$PROJECT_BUILD_NUMBER"
fi

if ! (LC_ALL=C; [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]); then
  die "invalid version '$VERSION' (expected X.Y.Z)"
fi

if ! (LC_ALL=C; [[ "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]); then
  die "invalid build number '$BUILD_NUMBER' (expected positive integer)"
fi

OUTPUT_DIR="$(resolve_path "$OUTPUT_DIR")"
if [[ "$OUTPUT_DIR" == *$'\n'* || "$OUTPUT_DIR" == *$'\r'* ]]; then
  die "invalid --output-dir (must not contain newlines)"
fi

if [[ -n "$KEYCHAIN_PATH" ]]; then
  KEYCHAIN_PATH="$(resolve_path "$KEYCHAIN_PATH")"
  if [[ "$KEYCHAIN_PATH" == *$'"'* || "$KEYCHAIN_PATH" == *'$'* || "$KEYCHAIN_PATH" == *'`'* || "$KEYCHAIN_PATH" == *'\'* || "$KEYCHAIN_PATH" == *$'\n'* || "$KEYCHAIN_PATH" == *$'\r'* ]]; then
    die "invalid --keychain path (must not contain quotes, dollar signs, backticks, backslashes, or newlines)"
  fi
  [[ -f "$KEYCHAIN_PATH" ]] || die "keychain not found: $KEYCHAIN_PATH"
fi

SIGNING_MODE="adhoc"
if [[ -n "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  SIGNING_MODE="developer-id"
elif [[ "$ALLOW_ADHOC" -ne 1 ]]; then
  die "DEVELOPER_ID_APPLICATION is not set (pass --allow-adhoc to permit ad-hoc signing)"
fi

NOTARY_AUTH_MODE=""
API_KEY_PATH=""
NOTARY_AUTH_ARGS=()
if [[ "$SIGNING_MODE" == "developer-id" && "$SKIP_NOTARIZE" -ne 1 ]]; then
  if [[ -n "${APP_STORE_CONNECT_API_KEY_PATH:-}" && -n "${APP_STORE_CONNECT_API_KEY_ID:-}" && -n "${APP_STORE_CONNECT_API_ISSUER_ID:-}" ]]; then
    API_KEY_PATH="$(resolve_path "$APP_STORE_CONNECT_API_KEY_PATH")"
    [[ -f "$API_KEY_PATH" && -r "$API_KEY_PATH" ]] || die "APP_STORE_CONNECT_API_KEY_PATH is not a readable file: $API_KEY_PATH"
    NOTARY_AUTH_MODE="api-key"
    NOTARY_AUTH_ARGS=(
      --key "$API_KEY_PATH"
      --key-id "$APP_STORE_CONNECT_API_KEY_ID"
      --issuer "$APP_STORE_CONNECT_API_ISSUER_ID"
    )
  elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" && -n "${APPLE_TEAM_ID:-}" ]]; then
    NOTARY_AUTH_MODE="apple-id"
    NOTARY_AUTH_ARGS=(
      --apple-id "$APPLE_ID"
      --password "$APPLE_APP_PASSWORD"
      --team-id "$APPLE_TEAM_ID"
    )
  else
    die "notarization credentials missing: set APP_STORE_CONNECT_API_KEY_PATH/APP_STORE_CONNECT_API_KEY_ID/APP_STORE_CONNECT_API_ISSUER_ID or APPLE_ID/APPLE_APP_PASSWORD/APPLE_TEAM_ID (or pass --skip-notarize)"
  fi
fi

require_cmd xcodegen
require_cmd xcodebuild
require_cmd lipo
require_cmd codesign
require_cmd ditto
require_cmd hdiutil
require_cmd plutil
require_cmd ruby
require_cmd shasum
require_cmd swift
require_cmd tiffutil
require_cmd chflags
[[ -x /usr/libexec/PlistBuddy ]] || die "/usr/libexec/PlistBuddy not found"

DMG_BG_GENERATOR="${SCRIPT_DIR}/generate-dmg-background.swift"
[[ -f "$DMG_BG_GENERATOR" ]] || die "DMG background generator not found at $DMG_BG_GENERATOR"
DMG_DSSTORE_GENERATOR="${SCRIPT_DIR}/generate-dmg-dsstore.swift"
[[ -f "$DMG_DSSTORE_GENERATOR" ]] || die "DMG .DS_Store generator not found at $DMG_DSSTORE_GENERATOR"
UPDATE_MANIFEST_GENERATOR="${SCRIPT_DIR}/generate-update-manifest.sh"
[[ -x "$UPDATE_MANIFEST_GENERATOR" ]] || die "Update manifest generator not found or not executable at $UPDATE_MANIFEST_GENERATOR"

if [[ "$SIGNING_MODE" == "developer-id" && "$SKIP_NOTARIZE" -ne 1 ]]; then
  require_cmd xcrun
  require_cmd spctl
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maskerade-release.XXXXXX")"
MOUNT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/maskerade-dmg-mount.XXXXXX")"
DERIVED_DATA="${WORK_DIR}/DerivedData"
STAGING_DIR="${WORK_DIR}/dmg-staging"
MOUNT_DEVICE=""
MOUNT_POINT=""

detach_dmg() {
  local target="$1"
  [[ -n "$target" ]] || return 0
  local attempt
  for attempt in 1 2 3 4 5; do
    if hdiutil detach "$target" -quiet 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  hdiutil detach -force "$target" -quiet 2>/dev/null
}

cleanup() {
  local detached=1
  if [[ -n "${MOUNT_DEVICE:-}" ]]; then
    if ! detach_dmg "$MOUNT_DEVICE"; then
      if [[ -n "${MOUNT_POINT:-}" ]] && detach_dmg "$MOUNT_POINT"; then
        detached=1
      else
        detached=0
      fi
    fi
    MOUNT_DEVICE=""
    MOUNT_POINT=""
  elif [[ -n "${MOUNT_POINT:-}" ]]; then
    if ! detach_dmg "$MOUNT_POINT"; then
      detached=0
    fi
    MOUNT_POINT=""
  fi
  if [[ "$detached" -eq 1 && -n "${MOUNT_ROOT:-}" && -d "$MOUNT_ROOT" ]]; then
    rmdir "$MOUNT_ROOT" 2>/dev/null || true
  fi
  if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cd "$REPO_ROOT"

echo "==> Generating Maskerade.xcodeproj"
xcodegen generate

if [[ "$SKIP_TESTS" -ne 1 ]]; then
  echo "==> Running unit tests"
  xcodebuild test \
    -project Maskerade.xcodeproj \
    -scheme Maskerade \
    -destination "platform=macOS" \
    -derivedDataPath "$DERIVED_DATA"
fi

echo "==> Building universal Release binary (v${VERSION}, build ${BUILD_NUMBER}, signing: ${SIGNING_MODE})"
BUILD_ARGS=(
  -project Maskerade.xcodeproj
  -scheme Maskerade
  -configuration Release
  -destination "generic/platform=macOS"
  -derivedDataPath "$DERIVED_DATA"
  "ARCHS=arm64 x86_64"
  "ONLY_ACTIVE_ARCH=NO"
  "MARKETING_VERSION=${VERSION}"
  "CURRENT_PROJECT_VERSION=${BUILD_NUMBER}"
  "CODE_SIGN_STYLE=Manual"
  "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO"
)

if [[ "$SIGNING_MODE" == "developer-id" ]]; then
  EXPECTED_AUTO_UPDATE="YES"
  CODE_SIGN_FLAGS="--timestamp --options=runtime"
  if [[ -n "$KEYCHAIN_PATH" ]]; then
    CODE_SIGN_FLAGS="${CODE_SIGN_FLAGS} --keychain \"${KEYCHAIN_PATH}\""
  fi
  BUILD_ARGS+=(
    "CODE_SIGN_IDENTITY=${DEVELOPER_ID_APPLICATION}"
    "ENABLE_HARDENED_RUNTIME=YES"
    "OTHER_CODE_SIGN_FLAGS=${CODE_SIGN_FLAGS}"
    "MASKERADE_AUTO_UPDATE_ENABLED=YES"
  )
  if [[ -n "${APPLE_TEAM_ID:-}" ]]; then
    BUILD_ARGS+=("DEVELOPMENT_TEAM=${APPLE_TEAM_ID}")
  fi
else
  EXPECTED_AUTO_UPDATE="NO"
  BUILD_ARGS+=(
    "CODE_SIGN_IDENTITY=-"
    "ENABLE_HARDENED_RUNTIME=NO"
    "MASKERADE_AUTO_UPDATE_ENABLED=NO"
  )
fi

xcodebuild build "${BUILD_ARGS[@]}"

APP_PATH="${DERIVED_DATA}/Build/Products/Release/Maskerade.app"
APP_BINARY="${APP_PATH}/Contents/MacOS/Maskerade"
APP_PLIST="${APP_PATH}/Contents/Info.plist"

[[ -d "$APP_PATH" ]] || die "built app not found at $APP_PATH"
[[ -f "$APP_BINARY" ]] || die "app binary not found at $APP_BINARY"
[[ -f "$APP_PLIST" ]] || die "Info.plist not found at $APP_PLIST"

echo "==> Verifying universal architectures, Info.plist, and code signature"
ARCH_LIST="$(lipo -archs "$APP_BINARY")"
if [[ " ${ARCH_LIST} " != *" arm64 "* || " ${ARCH_LIST} " != *" x86_64 "* ]]; then
  die "expected universal binary with arm64 and x86_64, found: ${ARCH_LIST}"
fi

ACTUAL_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PLIST")"
ACTUAL_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PLIST")"
ACTUAL_AUTO_UPDATE="$(/usr/libexec/PlistBuddy -c "Print :MaskeradeAutoUpdateEnabled" "$APP_PLIST")"
MIN_OS="$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$APP_PLIST")"

[[ "$ACTUAL_VERSION" == "$VERSION" ]] || die "CFBundleShortVersionString mismatch: expected '${VERSION}', got '${ACTUAL_VERSION}'"
[[ "$ACTUAL_BUILD" == "$BUILD_NUMBER" ]] || die "CFBundleVersion mismatch: expected '${BUILD_NUMBER}', got '${ACTUAL_BUILD}'"
[[ "$ACTUAL_AUTO_UPDATE" == "$EXPECTED_AUTO_UPDATE" ]] || die "MaskeradeAutoUpdateEnabled mismatch: expected '${EXPECTED_AUTO_UPDATE}', got '${ACTUAL_AUTO_UPDATE}'"
[[ -n "$MIN_OS" ]] || die "LSMinimumSystemVersion missing from built Info.plist"

codesign --verify --deep --strict --verbose=2 "$APP_PATH"

APP_ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null)"
if printf '%s' "$APP_ENTITLEMENTS" | grep -Fq "com.apple.security.get-task-allow"; then
  die "release app contains disallowed entitlement com.apple.security.get-task-allow"
fi

if [[ "$SIGNING_MODE" == "developer-id" ]]; then
  echo "==> Verifying Developer ID signature metadata on Maskerade.app"
  CODESIGN_INFO="$(codesign -dvv "$APP_PATH" 2>&1)"
  if ! printf '%s\n' "$CODESIGN_INFO" | grep -Eq 'flags=.*runtime'; then
    die "Maskerade.app is missing Hardened Runtime flag"
  fi
  if ! printf '%s\n' "$CODESIGN_INFO" | grep -Eq '^Timestamp='; then
    die "Maskerade.app is missing secure timestamp"
  fi
  if ! printf '%s\n' "$CODESIGN_INFO" | grep -Eq '^Authority=Developer ID Application:'; then
    die "Maskerade.app is not signed with a Developer ID Application certificate"
  fi

  if [[ "$SKIP_NOTARIZE" -ne 1 ]]; then
    APP_ZIP="${WORK_DIR}/Maskerade-${VERSION}.zip"
    echo "==> Archiving Maskerade.app for notarization"
    ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"

    notarize_artifact "$APP_ZIP" "app"
    rm -f "$APP_ZIP"

    echo "==> Stapling and assessing Maskerade.app"
    xcrun stapler staple "$APP_PATH"
    xcrun stapler validate "$APP_PATH"
    spctl --assess --type exec -vv "$APP_PATH"
  fi
fi

echo "==> Creating styled DMG"
mkdir -p "${STAGING_DIR}/.background" "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

ditto "$APP_PATH" "${STAGING_DIR}/Maskerade.app"
ln -s /Applications "${STAGING_DIR}/Applications"

echo "==> Generating DMG background"
swift -module-cache-path "${WORK_DIR}/swift-module-cache" \
  "$DMG_BG_GENERATOR" \
  --output "${STAGING_DIR}/.background/background.tiff" \
  --left-icon-x "$DMG_LEFT_ICON_X" \
  --right-icon-x "$DMG_RIGHT_ICON_X" \
  --icon-y "$DMG_ICON_Y"

DMG_NAME="Maskerade-${VERSION}.dmg"
DMG_PATH="${OUTPUT_DIR}/${DMG_NAME}"
RW_DMG_PATH="${WORK_DIR}/Maskerade-${VERSION}-rw.dmg"

STAGING_KB="$(du -sk "$STAGING_DIR" | awk '{print $1}')"
RW_DMG_SIZE_KB=$(( STAGING_KB + 32768 ))

hdiutil create \
  -volname "Maskerade" \
  -srcfolder "$STAGING_DIR" \
  -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" \
  -size "${RW_DMG_SIZE_KB}k" \
  -ov \
  -format UDRW \
  "$RW_DMG_PATH"

ATTACH_PLIST="${WORK_DIR}/hdiutil-attach.plist"
hdiutil attach \
  -readwrite \
  -noverify \
  -noautoopen \
  -nobrowse \
  -plist \
  -mountroot "$MOUNT_ROOT" \
  "$RW_DMG_PATH" > "$ATTACH_PLIST"

ATTACH_JSON="$(plutil -convert json -o - "$ATTACH_PLIST")"
MOUNT_DEVICE="$(printf '%s' "$ATTACH_JSON" | ruby -rjson -e '
  doc = JSON.parse(STDIN.read)
  ent = (doc["system-entities"] || []).find { |e| e["mount-point"] && !e["mount-point"].empty? }
  puts ent["dev-entry"].to_s if ent
')"
MOUNT_POINT="$(printf '%s' "$ATTACH_JSON" | ruby -rjson -e '
  doc = JSON.parse(STDIN.read)
  ent = (doc["system-entities"] || []).find { |e| e["mount-point"] && !e["mount-point"].empty? }
  puts ent["mount-point"].to_s if ent
')"

[[ -n "$MOUNT_DEVICE" && -n "$MOUNT_POINT" && -d "$MOUNT_POINT" ]] \
  || die "failed to mount writable DMG (plist: $(cat "$ATTACH_PLIST"))"

chflags hidden "${MOUNT_POINT}/.background"

echo "==> Generating DMG Finder layout (.DS_Store)"
swift -module-cache-path "${WORK_DIR}/swift-module-cache" \
  "$DMG_DSSTORE_GENERATOR" \
  --mount-point "$MOUNT_POINT" \
  --volume-name "Maskerade" \
  --background ".background/background.tiff" \
  --window-bounds "$DMG_WINDOW_BOUNDS" \
  --icon-size "$DMG_ICON_SIZE" \
  --text-size "$DMG_TEXT_SIZE" \
  --icon "Maskerade.app:${DMG_LEFT_ICON_X},${DMG_ICON_Y}" \
  --icon "Applications:${DMG_RIGHT_ICON_X},${DMG_ICON_Y}"

[[ -f "${MOUNT_POINT}/.DS_Store" ]] || die "failed to write .DS_Store for DMG layout"

rm -rf "${MOUNT_POINT}/.fseventsd" 2>/dev/null || true
sync
if ! detach_dmg "$MOUNT_DEVICE"; then
  if [[ -n "$MOUNT_POINT" ]]; then
    detach_dmg "$MOUNT_POINT" || die "failed to detach writable DMG"
  else
    die "failed to detach writable DMG"
  fi
fi
MOUNT_DEVICE=""
MOUNT_POINT=""

hdiutil convert "$RW_DMG_PATH" \
  -format UDZO \
  -imagekey zlib-level=9 \
  -ov \
  -o "$DMG_PATH"

rm -f "$RW_DMG_PATH"

if [[ "$SIGNING_MODE" == "developer-id" ]]; then
  echo "==> Signing DMG"
  DMG_SIGN_ARGS=(--force --sign "$DEVELOPER_ID_APPLICATION" --timestamp)
  if [[ -n "$KEYCHAIN_PATH" ]]; then
    DMG_SIGN_ARGS+=(--keychain "$KEYCHAIN_PATH")
  fi
  codesign "${DMG_SIGN_ARGS[@]}" "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"

  if [[ "$SKIP_NOTARIZE" -ne 1 ]]; then
    notarize_artifact "$DMG_PATH" "dmg"

    echo "==> Stapling and assessing DMG"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
    spctl --assess --type open --context context:primary-signature -vv "$DMG_PATH"
  fi
fi

echo "==> Writing checksum, update manifest, and release metadata"
SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
SHA256_FILE="${DMG_PATH}.sha256"
MANIFEST_NAME="update.json"
MANIFEST_PATH="${OUTPUT_DIR}/${MANIFEST_NAME}"
RELEASE_ENV="${OUTPUT_DIR}/release.env"

printf '%s  %s\n' "$SHA256" "$DMG_NAME" > "$SHA256_FILE"

"$UPDATE_MANIFEST_GENERATOR" \
  --version "$VERSION" \
  --build-number "$BUILD_NUMBER" \
  --sha256 "$SHA256" \
  --min-os "$MIN_OS" \
  --output "$MANIFEST_PATH"

{
  printf 'VERSION=%s\n' "$VERSION"
  printf 'BUILD_NUMBER=%s\n' "$BUILD_NUMBER"
  printf 'DMG_NAME=%s\n' "$DMG_NAME"
  printf 'DMG_PATH=%s\n' "$DMG_PATH"
  printf 'SHA256=%s\n' "$SHA256"
  printf 'MANIFEST_NAME=%s\n' "$MANIFEST_NAME"
  printf 'MANIFEST_PATH=%s\n' "$MANIFEST_PATH"
} > "$RELEASE_ENV"

echo "==> Release complete: ${DMG_PATH} (sha256: ${SHA256})"
