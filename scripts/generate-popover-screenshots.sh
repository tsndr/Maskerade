#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if ! command -v cwebp >/dev/null 2>&1; then
  echo "Error: cwebp not found; install it with 'brew install webp' to regenerate site/assets/popover-*.webp" >&2
  exit 1
fi

make Maskerade.xcodeproj/project.pbxproj

TEST_RUNNER_MASKERADE_GENERATE_SCREENSHOTS=1 xcodebuild test \
  -project Maskerade.xcodeproj \
  -scheme Maskerade \
  -destination platform=macOS \
  -derivedDataPath build/DerivedData \
  -only-testing:MaskeradeTests/PopoverScreenshotGeneratorTests

cwebp -q 90 docs/assets/popover-dark.png -o site/assets/popover-dark.webp
cwebp -q 90 docs/assets/popover-light.png -o site/assets/popover-light.webp
