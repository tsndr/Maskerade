#!/usr/bin/env bash
set -euo pipefail

CALLER_PWD="$(pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROJECT_YML="${REPO_ROOT}/project.yml"

VERSION=""
BUILD_NUMBER=""
OUTPUT_DIR="${REPO_ROOT}/build/release"
ALLOW_ADHOC=0
SKIP_NOTARIZE=0
SKIP_TESTS=0
VERIFY_PROJECT_VERSION=0

usage() {
  cat <<'EOF'
Usage: release.sh [options]

Options:
  --version <X.Y.Z>         Release version (strips optional leading v; defaults to MARKETING_VERSION in project.yml)
  --build-number <int>      Positive integer build number (defaults to CURRENT_PROJECT_VERSION in project.yml)
  --output-dir <path>       Output directory (defaults to <repo_root>/build/release)
  --allow-adhoc             Allow ad-hoc signing when DEVELOPER_ID_APPLICATION is unset
  --skip-notarize           Skip Apple notarization and stapling
  --skip-tests              Skip running unit tests
  --verify-project-version  Fail if --version does not match MARKETING_VERSION in project.yml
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
    --verify-project-version)
      VERIFY_PROJECT_VERSION=1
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

PROJECT_VERSION="$(read_project_setting MARKETING_VERSION)"
PROJECT_BUILD_NUMBER="$(read_project_setting CURRENT_PROJECT_VERSION)"

if [[ -z "$VERSION" ]]; then
  VERSION="$PROJECT_VERSION"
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

if [[ "$VERIFY_PROJECT_VERSION" -eq 1 && "$VERSION" != "$PROJECT_VERSION" ]]; then
  die "version '$VERSION' does not match MARKETING_VERSION '$PROJECT_VERSION' in project.yml"
fi

OUTPUT_DIR="$(resolve_path "$OUTPUT_DIR")"

SIGNING_MODE="adhoc"
if [[ -n "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  SIGNING_MODE="developer-id"
elif [[ "$ALLOW_ADHOC" -ne 1 ]]; then
  die "DEVELOPER_ID_APPLICATION is not set (pass --allow-adhoc to permit ad-hoc signing)"
fi

NOTARY_AUTH_MODE=""
API_KEY_PATH=""
if [[ "$SIGNING_MODE" == "developer-id" && "$SKIP_NOTARIZE" -ne 1 ]]; then
  if [[ -n "${APP_STORE_CONNECT_API_KEY_PATH:-}" && -n "${APP_STORE_CONNECT_API_KEY_ID:-}" && -n "${APP_STORE_CONNECT_API_ISSUER_ID:-}" ]]; then
    API_KEY_PATH="$(resolve_path "$APP_STORE_CONNECT_API_KEY_PATH")"
    [[ -f "$API_KEY_PATH" && -r "$API_KEY_PATH" ]] || die "APP_STORE_CONNECT_API_KEY_PATH is not a readable file: $API_KEY_PATH"
    NOTARY_AUTH_MODE="api-key"
  elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" && -n "${APPLE_TEAM_ID:-}" ]]; then
    NOTARY_AUTH_MODE="apple-id"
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
require_cmd shasum
[[ -x /usr/libexec/PlistBuddy ]] || die "/usr/libexec/PlistBuddy not found"

if [[ "$SIGNING_MODE" == "developer-id" && "$SKIP_NOTARIZE" -ne 1 ]]; then
  require_cmd xcrun
  require_cmd spctl
  require_cmd ruby
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maskerade-release.XXXXXX")"
DERIVED_DATA="${WORK_DIR}/DerivedData"
STAGING_DIR="${WORK_DIR}/dmg-staging"

cleanup() {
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
  BUILD_ARGS+=(
    "CODE_SIGN_IDENTITY=${DEVELOPER_ID_APPLICATION}"
    "ENABLE_HARDENED_RUNTIME=YES"
    "OTHER_CODE_SIGN_FLAGS=--timestamp --options=runtime"
  )
  if [[ -n "${APPLE_TEAM_ID:-}" ]]; then
    BUILD_ARGS+=("DEVELOPMENT_TEAM=${APPLE_TEAM_ID}")
  fi
else
  BUILD_ARGS+=(
    "CODE_SIGN_IDENTITY=-"
    "ENABLE_HARDENED_RUNTIME=NO"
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

[[ "$ACTUAL_VERSION" == "$VERSION" ]] || die "CFBundleShortVersionString mismatch: expected '${VERSION}', got '${ACTUAL_VERSION}'"
[[ "$ACTUAL_BUILD" == "$BUILD_NUMBER" ]] || die "CFBundleVersion mismatch: expected '${BUILD_NUMBER}', got '${ACTUAL_BUILD}'"

codesign --verify --deep --strict --verbose=2 "$APP_PATH"

APP_ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null || true)"
if printf '%s' "$APP_ENTITLEMENTS" | grep -Fq "com.apple.security.get-task-allow"; then
  die "release app contains disallowed entitlement com.apple.security.get-task-allow"
fi

echo "==> Creating DMG"
mkdir -p "$STAGING_DIR" "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

ditto "$APP_PATH" "${STAGING_DIR}/Maskerade.app"
ln -s /Applications "${STAGING_DIR}/Applications"

DMG_NAME="Maskerade-${VERSION}.dmg"
DMG_PATH="${OUTPUT_DIR}/${DMG_NAME}"

hdiutil create \
  -volname "Maskerade" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

if [[ "$SIGNING_MODE" == "developer-id" ]]; then
  echo "==> Signing DMG"
  codesign --force --sign "$DEVELOPER_ID_APPLICATION" --timestamp "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"

  if [[ "$SKIP_NOTARIZE" -ne 1 ]]; then
    echo "==> Submitting DMG for notarization (${NOTARY_AUTH_MODE})"
    NOTARY_ARGS=(submit "$DMG_PATH" --wait --output-format json)
    NOTARY_AUTH_ARGS=()
    if [[ "$NOTARY_AUTH_MODE" == "api-key" ]]; then
      NOTARY_AUTH_ARGS=(
        --key "$API_KEY_PATH"
        --key-id "$APP_STORE_CONNECT_API_KEY_ID"
        --issuer "$APP_STORE_CONNECT_API_ISSUER_ID"
      )
    else
      NOTARY_AUTH_ARGS=(
        --apple-id "$APPLE_ID"
        --password "$APPLE_APP_PASSWORD"
        --team-id "$APPLE_TEAM_ID"
      )
    fi

    NOTARY_RESULT_JSON="${WORK_DIR}/notary-result.json"
    xcrun notarytool "${NOTARY_ARGS[@]}" "${NOTARY_AUTH_ARGS[@]}" > "$NOTARY_RESULT_JSON"
    cat "$NOTARY_RESULT_JSON"

    NOTARY_STATUS="$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["status"].to_s' "$NOTARY_RESULT_JSON")"
    NOTARY_ID="$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["id"].to_s' "$NOTARY_RESULT_JSON")"

    if [[ "$NOTARY_STATUS" != "Accepted" ]]; then
      if [[ -n "$NOTARY_ID" ]]; then
        echo "==> Fetching notarization log for submission ${NOTARY_ID}" >&2
        xcrun notarytool log "$NOTARY_ID" "${NOTARY_AUTH_ARGS[@]}" >&2 || true
      fi
      die "notarization failed with status '${NOTARY_STATUS}' (submission id: ${NOTARY_ID:-unknown})"
    fi

    echo "==> Stapling and assessing DMG"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG_PATH"
  fi
fi

echo "==> Writing checksum and release metadata"
SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
SHA256_FILE="${DMG_PATH}.sha256"
RELEASE_ENV="${OUTPUT_DIR}/release.env"

printf '%s  %s\n' "$SHA256" "$DMG_NAME" > "$SHA256_FILE"

cat > "$RELEASE_ENV" <<EOF
VERSION=${VERSION}
BUILD_NUMBER=${BUILD_NUMBER}
DMG_NAME=${DMG_NAME}
DMG_PATH=${DMG_PATH}
SHA256=${SHA256}
EOF

echo "==> Release complete: ${DMG_PATH} (sha256: ${SHA256})"
