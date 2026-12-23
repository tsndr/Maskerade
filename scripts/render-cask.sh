#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $(basename "$0") <version> <sha256>" >&2
}

if [[ $# -ne 2 ]]; then
  usage
  exit 1
fi

VERSION="${1#v}"
SHA256="$2"

if ! (LC_ALL=C; [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]); then
  echo "Error: invalid version '$1' (expected X.Y.Z, optional leading v)" >&2
  exit 1
fi

if ! (LC_ALL=C; [[ "$SHA256" =~ ^[0-9a-f]{64}$ ]]); then
  echo "Error: invalid sha256 '$2' (expected 64 lowercase hex characters)" >&2
  exit 1
fi

cat <<EOF
cask "maskerade" do
  version "${VERSION}"
  sha256 "${SHA256}"

  url "https://github.com/tsndr/Maskerade/releases/download/v#{version}/Maskerade-#{version}.dmg"
  name "Maskerade"
  desc "Blacked-out menu bars and rounded wallpaper corners across displays"
  homepage "https://github.com/tsndr/Maskerade"

  auto_updates true
  depends_on macos: :tahoe

  app "Maskerade.app"

  uninstall quit: "dev.tsndr.maskerade"

  zap trash: [
    "~/Library/Application Support/Maskerade",
    "~/Library/Caches/dev.tsndr.maskerade",
    "~/Library/Preferences/dev.tsndr.maskerade.plist",
  ]
end
EOF
