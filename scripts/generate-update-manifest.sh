#!/usr/bin/env bash
set -euo pipefail

VERSION=""
BUILD_NUMBER=""
SHA256=""
MIN_OS="26.0"
PUBLISHED_AT=""
OUTPUT_PATH=""
TMP_FILE=""

trap 'rm -f "${TMP_FILE:-}"' EXIT

usage() {
  cat <<'EOF'
Usage: generate-update-manifest.sh --version <X.Y.Z> --build-number <int> --sha256 <hex> [options]

Options:
  --version <X.Y.Z>        Release version (strips optional leading v)
  --build-number <int>     Positive integer build number
  --sha256 <hex>           64 lowercase hex characters SHA-256 of the DMG
  --min-os <X.Y[.Z]>       Minimum macOS version (default: 26.0)
  --published-at <iso8601> UTC ISO-8601 timestamp (default: current UTC time)
  --output <path>          Write manifest to path (default: stdout)
  -h, --help               Show this help message
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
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
    --sha256)
      [[ $# -ge 2 ]] || die "--sha256 requires a value"
      SHA256="$2"
      shift 2
      ;;
    --sha256=*)
      SHA256="${1#*=}"
      shift
      ;;
    --min-os)
      [[ $# -ge 2 ]] || die "--min-os requires a value"
      MIN_OS="$2"
      shift 2
      ;;
    --min-os=*)
      MIN_OS="${1#*=}"
      shift
      ;;
    --published-at)
      [[ $# -ge 2 ]] || die "--published-at requires a value"
      PUBLISHED_AT="$2"
      shift 2
      ;;
    --published-at=*)
      PUBLISHED_AT="${1#*=}"
      shift
      ;;
    --output)
      [[ $# -ge 2 ]] || die "--output requires a value"
      OUTPUT_PATH="$2"
      shift 2
      ;;
    --output=*)
      OUTPUT_PATH="${1#*=}"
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

VERSION="${VERSION#v}"

if ! (LC_ALL=C; [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]); then
  die "invalid version '${VERSION}' (expected X.Y.Z)"
fi

if ! (LC_ALL=C; [[ "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]); then
  die "invalid build number '${BUILD_NUMBER}' (expected positive integer)"
fi

if ! (LC_ALL=C; [[ "$SHA256" =~ ^[0-9a-f]{64}$ ]]); then
  die "invalid sha256 '${SHA256}' (expected 64 lowercase hex characters)"
fi

if ! (LC_ALL=C; [[ "$MIN_OS" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]); then
  die "invalid min-os '${MIN_OS}' (expected X.Y or X.Y.Z)"
fi

if [[ -z "$PUBLISHED_AT" ]]; then
  PUBLISHED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
fi

if ! (LC_ALL=C; [[ "$PUBLISHED_AT" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]); then
  die "invalid published-at '${PUBLISHED_AT}' (expected YYYY-MM-DDTHH:MM:SSZ)"
fi

if command -v ruby >/dev/null 2>&1; then
  if ! ruby -rtime -e '
    ts = ARGV[0]
    t = Time.iso8601(ts)
    exit(t.utc.strftime("%Y-%m-%dT%H:%M:%SZ") == ts ? 0 : 1)
  ' "$PUBLISHED_AT" 2>/dev/null; then
    die "invalid published-at calendar timestamp '${PUBLISHED_AT}'"
  fi
else
  ROUNDTRIP="$(date -ju -f "%Y-%m-%dT%H:%M:%SZ" "$PUBLISHED_AT" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || true)"
  if [[ "$ROUNDTRIP" != "$PUBLISHED_AT" ]]; then
    die "invalid published-at calendar timestamp '${PUBLISHED_AT}'"
  fi
fi

DMG_URL="https://github.com/tsndr/Maskerade/releases/download/v${VERSION}/Maskerade-${VERSION}.dmg"
NOTES_URL="https://github.com/tsndr/Maskerade/releases/tag/v${VERSION}"

MANIFEST_JSON="$(cat <<EOF
{
  "version": "${VERSION}",
  "build": ${BUILD_NUMBER},
  "minimumSystemVersion": "${MIN_OS}",
  "dmgURL": "${DMG_URL}",
  "sha256": "${SHA256}",
  "releaseNotesURL": "${NOTES_URL}",
  "publishedAt": "${PUBLISHED_AT}"
}
EOF
)"

if command -v ruby >/dev/null 2>&1; then
  printf '%s\n' "$MANIFEST_JSON" | ruby -rjson -e 'JSON.parse(STDIN.read)'
fi

if [[ -n "$OUTPUT_PATH" ]]; then
  OUT_DIR="$(dirname "$OUTPUT_PATH")"
  mkdir -p "$OUT_DIR"
  TMP_FILE="$(mktemp "${OUT_DIR}/.update-manifest.XXXXXX")"
  printf '%s\n' "$MANIFEST_JSON" > "$TMP_FILE"
  mv -f "$TMP_FILE" "$OUTPUT_PATH"
  TMP_FILE=""
else
  printf '%s\n' "$MANIFEST_JSON"
fi
