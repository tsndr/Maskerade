#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if [[ ! -d "Maskerade.xcodeproj" ]]; then
  make project
fi

TEST_RUNNER_MASKERADE_GENERATE_SCREENSHOTS=1 xcodebuild test \
  -project Maskerade.xcodeproj \
  -scheme Maskerade \
  -destination platform=macOS \
  -derivedDataPath build/DerivedData \
  -only-testing:MaskeradeTests/PopoverScreenshotGeneratorTests

if command -v cwebp >/dev/null 2>&1; then
  cwebp -q 90 docs/assets/popover-dark.png -o site/assets/popover-dark.webp
  cwebp -q 90 docs/assets/popover-light.png -o site/assets/popover-light.webp
else
  echo "Warning: cwebp not found; skipped regenerating site/assets/popover-*.webp (install with: brew install webp)" >&2
fi
