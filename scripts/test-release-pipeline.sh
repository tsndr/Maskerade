#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RENDER_CASK="${ROOT_DIR}/scripts/render-cask.sh"
MANIFEST_GENERATOR="${ROOT_DIR}/scripts/generate-update-manifest.sh"
RELEASE_SCRIPT="${ROOT_DIR}/scripts/release.sh"
BG_GENERATOR="${ROOT_DIR}/scripts/generate-dmg-background.swift"
DSSTORE_GENERATOR="${ROOT_DIR}/scripts/generate-dmg-dsstore.swift"
SCREENSHOT_SCRIPT="${ROOT_DIR}/scripts/generate-popover-screenshots.sh"
PROJECT_YML="${ROOT_DIR}/project.yml"
MAKEFILE_PATH="${ROOT_DIR}/Makefile"

WITH_PACKAGING=0

usage() {
  cat <<'EOF'
Usage: scripts/test-release-pipeline.sh [--with-packaging]

Options:
  --with-packaging  Run end-to-end ad-hoc Universal build, DMG, and cask smoke test
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-packaging)
      WITH_PACKAGING=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maskerade-release-test.XXXXXX")"
MOUNT_DIR=""
DMG_MOUNTED=0

cleanup() {
  if [[ "$DMG_MOUNTED" -eq 1 && -n "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach -force "$MOUNT_DIR" -quiet 2>/dev/null || true
    DMG_MOUNTED=0
  fi
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}

trap 'exit 130' INT
trap 'exit 143' TERM
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'FAIL: %s\n' "$1" >&2
  if [[ $# -ge 2 && -n "$2" ]]; then
    printf '      %s\n' "$2" >&2
  fi
}

assert_succeeds() {
  local label="$1"
  shift
  local out=""
  local rc=0
  out="$("$@" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    pass "$label"
  else
    fail "$label" "expected exit 0, got ${rc}: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-240)"
  fi
}

assert_fails() {
  local label="$1"
  shift
  local out=""
  local rc=0
  out="$("$@" 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    pass "$label"
  else
    fail "$label" "expected non-zero exit, got 0: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-240)"
  fi
}

assert_eq() {
  local label="$1"
  local actual="$2"
  local expected="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$label"
  else
    fail "$label" "expected '${expected}', got '${actual}'"
  fi
}

assert_file_regex() {
  local label="$1"
  local file="$2"
  local pattern="$3"
  if grep -Eq -- "$pattern" "$file"; then
    pass "$label"
  else
    fail "$label" "pattern not found: ${pattern}"
  fi
}

assert_file_fixed() {
  local label="$1"
  local file="$2"
  local needle="$3"
  if grep -Fq -- "$needle" "$file"; then
    pass "$label"
  else
    fail "$label" "text not found: ${needle}"
  fi
}

read_env_value() {
  local file="$1"
  local key="$2"
  awk -F= -v key="$key" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

verify_ds_store_file() {
  local ds_store_path="$1"
  local expected_bg_path="${2:-}"
  local min_tree_height="${3:-0}"
  python3 - "$ds_store_path" "$expected_bg_path" "${TMP_DIR}/swift-module-cache" "$min_tree_height" <<'PY'
import base64
import os
import plistlib
import struct
import subprocess
import sys

ds_path = sys.argv[1]
expected_bg_path = sys.argv[2]
module_cache_path = sys.argv[3]
min_tree_height = int(sys.argv[4])

with open(ds_path, "rb") as f:
    data = f.read()

if len(data) < 36 or data[:4] != b"\x00\x00\x00\x01" or data[4:8] != b"Bud1":
    sys.exit("invalid Bud1 header")

root_offset, root_size, root_offset2 = struct.unpack(">III", data[8:20])
if root_offset != root_offset2 or root_size < 2048:
    sys.exit(f"invalid Bud1 root pointers: {root_offset}, {root_size}, {root_offset2}")

pos = 4 + root_offset
num_blocks, _ = struct.unpack(">II", data[pos:pos + 8])
pos += 8
offsets = []
for _ in range(num_blocks):
    val = struct.unpack(">I", data[pos:pos + 4])[0]
    pos += 4
    offsets.append((val & ~0x1F, 1 << (val & 0x1F)))

padded_blocks = ((num_blocks + 255) // 256) * 256
pos += (padded_blocks - num_blocks) * 4

toc_count = struct.unpack(">I", data[pos:pos + 4])[0]
pos += 4
toc = {}
for _ in range(toc_count):
    nlen = data[pos]
    pos += 1
    name = data[pos:pos + nlen].decode("ascii")
    pos += nlen
    blk_id = struct.unpack(">I", data[pos:pos + 4])[0]
    pos += 4
    toc[name] = blk_id

if "DSDB" not in toc:
    sys.exit("missing DSDB TOC entry")

def get_block(blk_id):
    addr, size = offsets[blk_id]
    return data[4 + addr : 4 + addr + size]

dsdb = get_block(toc["DSDB"])
root_node, tree_height, num_records, num_nodes, page_size = struct.unpack(">IIIII", dsdb[:20])
if page_size != 4096 or num_records < 6:
    sys.exit(f"unexpected DSDB header: records={num_records} page_size={page_size}")
if tree_height < min_tree_height:
    sys.exit(f"expected tree_height >= {min_tree_height}, got {tree_height}")

def read_record(buf, p):
    name_len = struct.unpack(">I", buf[p:p + 4])[0]
    p += 4
    name = buf[p:p + name_len * 2].decode("utf-16-be")
    p += name_len * 2
    rec_type = buf[p:p + 4].decode("latin1")
    data_type = buf[p + 4:p + 8].decode("latin1")
    p += 8
    if data_type in ("long", "shor"):
        val = struct.unpack(">I", buf[p:p + 4])[0]
        p += 4
    elif data_type == "bool":
        val = bool(buf[p])
        p += 1
    elif data_type == "blob":
        blen = struct.unpack(">I", buf[p:p + 4])[0]
        p += 4
        val = buf[p:p + blen]
        p += blen
    elif data_type == "type":
        val = buf[p:p + 4].decode("latin1")
        p += 4
    elif data_type == "ustr":
        ulen = struct.unpack(">I", buf[p:p + 4])[0]
        p += 4
        val = buf[p:p + ulen * 2].decode("utf-16-be")
        p += ulen * 2
    elif data_type in ("comp", "dutc"):
        val = struct.unpack(">Q", buf[p:p + 8])[0]
        p += 8
    else:
        sys.exit(f"unknown record data type: {data_type}")
    return name, rec_type, data_type, val, p

records = {}
order_keys = []

def walk(blk_id):
    buf = get_block(blk_id)
    next_id, count = struct.unpack(">II", buf[:8])
    p = 8
    if next_id == 0:
        if count == 0:
            sys.exit(f"empty leaf page in B-tree (block {blk_id})")
        for _ in range(count):
            name, rtype, dtype, val, p = read_record(buf, p)
            records[(name, rtype)] = (dtype, val)
            order_keys.append((name.lower().encode("utf-16-be"), rtype))
    else:
        if count == 0:
            sys.exit(f"empty internal page in B-tree (block {blk_id})")
        for _ in range(count):
            child_id = struct.unpack(">I", buf[p:p + 4])[0]
            p += 4
            walk(child_id)
            name, rtype, dtype, val, p = read_record(buf, p)
            records[(name, rtype)] = (dtype, val)
            order_keys.append((name.lower().encode("utf-16-be"), rtype))
        walk(next_id)

walk(root_node)

if len(records) != num_records:
    sys.exit(f"record count mismatch: DSDB={num_records}, parsed={len(records)}")
if order_keys != sorted(order_keys):
    sys.exit(f"B-tree keys not sorted: {order_keys}")

bwsp = plistlib.loads(records[(".", "bwsp")][1])
assert bwsp["ShowToolbar"] is False, bwsp
assert bwsp["ShowStatusBar"] is False, bwsp
assert bwsp["ShowSidebar"] is False, bwsp
assert bwsp["WindowBounds"] == "{{200, 300}, {600, 428}}", bwsp

icvp = plistlib.loads(records[(".", "icvp")][1])
assert icvp["backgroundType"] == 2, icvp
assert icvp["iconSize"] == 112.0, icvp
assert icvp["textSize"] == 13.0, icvp
assert icvp["arrangeBy"] == "none", icvp
alias = icvp["backgroundImageAlias"]
assert isinstance(alias, bytes) and len(alias) >= 150, "missing backgroundImageAlias"
alias_len, alias_ver = struct.unpack(">HH", alias[4:8])
assert alias_len == len(alias) and alias_ver == 2, f"invalid alias header: len={alias_len}/{len(alias)} ver={alias_ver}"

assert records[(".", "vstl")] == ("type", "icnv"), records.get((".", "vstl"))
assert records[(".", "vSrn")] == ("long", 1), records.get((".", "vSrn"))

assert (".", "pBBk") in records, "missing pBBk bookmark record"
bookmark = bytearray(records[(".", "pBBk")][1])
idx = 0
while (".", f"pBB{idx}") in records:
    bookmark.extend(records[(".", f"pBB{idx}")][1])
    idx += 1
assert bookmark[:4] == b"book", f"invalid bookmark magic: {bookmark[:4]!r}"

for item, expected_xy in (("Maskerade.app", (165, 228)), ("Applications", (435, 228))):
    dtype, blob = records[(item, "Iloc")]
    assert dtype == "blob" and len(blob) == 16
    x, y = struct.unpack(">II", blob[:8])
    assert (x, y) == expected_xy, f"{item} position {(x, y)} != {expected_xy}"

if expected_bg_path:
    # Verify macOS resolves the stored bookmark to the mounted DMG background file.
    resolver = """
import Foundation
let data = Data(base64Encoded: CommandLine.arguments[1])!
var isStale = false
let url = try URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &isStale)
print(url.standardizedFileURL.path)
"""
    b64 = base64.b64encode(bytes(bookmark)).decode("ascii")
    res = subprocess.run(
        ["swift", "-module-cache-path", module_cache_path, "-e", resolver, b64],
        capture_output=True,
        text=True,
        check=True,
    )
    resolved = os.path.realpath(res.stdout.strip())
    expected = os.path.realpath(expected_bg_path)
    assert resolved == expected, f"bookmark resolved to {resolved!r}, expected {expected!r}"
PY
}

read_project_version() {
  awk -F'"' '/^[[:space:]]*MARKETING_VERSION:/ { print $2; exit }' "$PROJECT_YML"
}

run_render_cask_tests() {
  printf '\n== render-cask.sh contract tests ==\n'

  if [[ ! -x "$RENDER_CASK" ]]; then
    fail "render-cask.sh exists and is executable" "missing or not executable: ${RENDER_CASK}"
    return
  fi
  pass "render-cask.sh exists and is executable"

  local valid_sha="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  local short_sha="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde"
  local long_sha="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0"
  local upper_sha="0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"
  local nonhex_sha="0123456789abcdeg0123456789abcdef0123456789abcdef0123456789abcdef"

  assert_fails "rejects missing arguments (0 args)" "$RENDER_CASK"
  assert_fails "rejects missing sha256 argument (1 arg)" "$RENDER_CASK" "1.2.3"

  assert_fails "rejects invalid semver '1.0'" "$RENDER_CASK" "1.0" "$valid_sha"
  assert_fails "rejects invalid semver 'v1.0.0-beta'" "$RENDER_CASK" "v1.0.0-beta" "$valid_sha"
  assert_fails "rejects invalid semver 'abc'" "$RENDER_CASK" "abc" "$valid_sha"
  assert_fails "rejects invalid semver '1.2.3.4'" "$RENDER_CASK" "1.2.3.4" "$valid_sha"
  assert_fails "rejects empty semver" "$RENDER_CASK" "" "$valid_sha"

  assert_fails "rejects sha256 with wrong length (63 chars)" "$RENDER_CASK" "1.2.3" "$short_sha"
  assert_fails "rejects sha256 with wrong length (65 chars)" "$RENDER_CASK" "1.2.3" "$long_sha"
  assert_fails "rejects uppercase sha256" "$RENDER_CASK" "1.2.3" "$upper_sha"
  assert_fails "rejects non-hex sha256" "$RENDER_CASK" "1.2.3" "$nonhex_sha"
  assert_fails "rejects empty sha256" "$RENDER_CASK" "1.2.3" ""

  local cask_plain="${TMP_DIR}/maskerade-plain.rb"
  local cask_prefixed="${TMP_DIR}/maskerade-v.rb"

  local rc=0
  "$RENDER_CASK" "1.2.3" "$valid_sha" >"$cask_plain" 2>"${TMP_DIR}/render-plain.err" || rc=$?
  if [[ "$rc" -eq 0 && -s "$cask_plain" ]]; then
    pass "accepts plain semver 1.2.3 with valid sha256"
  else
    fail "accepts plain semver 1.2.3 with valid sha256" "exit ${rc}: $(cat "${TMP_DIR}/render-plain.err")"
    return
  fi

  rc=0
  "$RENDER_CASK" "v1.2.3" "$valid_sha" >"$cask_prefixed" 2>"${TMP_DIR}/render-v.err" || rc=$?
  if [[ "$rc" -eq 0 && -s "$cask_prefixed" ]]; then
    pass "accepts v-prefixed semver v1.2.3 with valid sha256"
  else
    fail "accepts v-prefixed semver v1.2.3 with valid sha256" "exit ${rc}: $(cat "${TMP_DIR}/render-v.err")"
  fi

  if cmp -s "$cask_plain" "$cask_prefixed"; then
    pass "normalizes v1.2.3 and 1.2.3 to identical cask output"
  else
    fail "normalizes v1.2.3 and 1.2.3 to identical cask output" "rendered output differs between 1.2.3 and v1.2.3"
  fi

  assert_succeeds "rendered cask passes ruby -c syntax check" ruby -c "$cask_plain"

  assert_file_fixed "cask header stanza present" "$cask_plain" 'cask "maskerade" do'
  assert_file_fixed "version stanza matches 1.2.3" "$cask_plain" 'version "1.2.3"'
  assert_file_fixed "sha256 stanza matches input" "$cask_plain" "sha256 \"${valid_sha}\""
  assert_file_regex "GitHub release DMG URL stanza present" "$cask_plain" \
    '^[[:space:]]*url[[:space:]]+"https://github\.com/[^/]+/[Mm]askerade/releases/download/v(#\{version\}|1\.2\.3)/Maskerade-(#\{version\}|1\.2\.3)\.dmg"([[:space:]]*$|,)'
  if grep -Fq "auto_updates true" "$cask_plain"; then
    fail "cask omits auto_updates true so brew upgrade manages updates" "found auto_updates true"
  else
    pass "cask omits auto_updates true so brew upgrade manages updates"
  fi
  assert_file_regex "depends_on macos: :tahoe stanza present" "$cask_plain" \
    '^[[:space:]]*depends_on[[:space:]]+macos:[[:space:]]+(">= :tahoe"|:tahoe)[[:space:]]*$'
  assert_file_fixed 'app "Maskerade.app" stanza present' "$cask_plain" 'app "Maskerade.app"'
  assert_file_regex 'uninstall quit: "dev.tsndr.maskerade" stanza present' "$cask_plain" \
    '^[[:space:]]*uninstall[[:space:]]+quit:[[:space:]]*"dev\.tsndr\.maskerade"'

  assert_file_regex "zap trash: stanza present" "$cask_plain" '^[[:space:]]*zap[[:space:]]+trash:'
  local zap_block=""
  zap_block="$(awk '
    /^[[:space:]]*zap[[:space:]]+trash:/ { in_zap = 1 }
    in_zap { print }
    in_zap && (/\]/ || /^[[:space:]]*zap[[:space:]]+trash:[[:space:]]*"/) { in_zap = 0 }
  ' "$cask_plain")"
  if printf '%s\n' "$zap_block" | grep -Eq '"~/Library/[^"]+"'; then
    pass "zap trash: defines ~/Library paths"
  else
    fail "zap trash: defines ~/Library paths" "no ~/Library paths found in zap stanza"
  fi
  if printf '%s\n' "$zap_block" | grep -Fq '"~/Library/Caches/dev.tsndr.maskerade"'; then
    pass "zap trash: includes Caches path"
  else
    fail "zap trash: includes Caches path" "missing ~/Library/Caches/dev.tsndr.maskerade"
  fi

  local desc_line=""
  desc_line="$(grep -E '^[[:space:]]*desc[[:space:]]+"[^"]*"[[:space:]]*$' "$cask_plain" | head -n 1 || true)"
  if [[ -z "$desc_line" ]]; then
    fail "desc stanza present" "could not find desc \"...\" line"
    return
  fi
  local desc_value=""
  desc_value="$(printf '%s\n' "$desc_line" | sed -E 's/^[[:space:]]*desc[[:space:]]+"(.*)"[[:space:]]*$/\1/')"

  if [[ -n "$desc_value" && "${#desc_value}" -le 80 ]]; then
    pass "desc length is within 80 chars (${#desc_value})"
  else
    fail "desc length is within 80 chars" "length is ${#desc_value}: ${desc_value}"
  fi

  if [[ "$desc_value" != *. ]]; then
    pass "desc has no trailing period"
  else
    fail "desc has no trailing period" "desc: ${desc_value}"
  fi

  if ! printf '%s\n' "$desc_value" | grep -Eiq 'mac[[:space:]]*os'; then
    pass "desc does not mention macOS"
  else
    fail "desc does not mention macOS" "desc: ${desc_value}"
  fi

  if ! printf '%s\n' "$desc_value" | grep -Eiq 'maskerade'; then
    pass "desc does not mention Maskerade"
  else
    fail "desc does not mention Maskerade" "desc: ${desc_value}"
  fi

  if ! printf '%s\n' "$desc_value" | grep -Eiq '^(a|an|the)[[:space:]]+'; then
    pass "desc has no leading article"
  else
    fail "desc has no leading article" "desc: ${desc_value}"
  fi
}

run_release_guard_tests() {
  printf '\n== release.sh input and safety guard tests ==\n'

  if [[ ! -x "$RELEASE_SCRIPT" ]]; then
    fail "release.sh exists and is executable" "missing or not executable: ${RELEASE_SCRIPT}"
    return
  fi
  pass "release.sh exists and is executable"

  assert_succeeds "release.sh --help exits 0" "$RELEASE_SCRIPT" --help

  local guard_out="${TMP_DIR}/guard-out"

  assert_fails "rejects invalid --version 'not-a-version'" \
    "$RELEASE_SCRIPT" --version "not-a-version" --build-number 1 --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests
  assert_fails "rejects invalid --version '1.0'" \
    "$RELEASE_SCRIPT" --version "1.0" --build-number 1 --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests
  assert_fails "rejects invalid --version '1.2.3-beta'" \
    "$RELEASE_SCRIPT" --version "1.2.3-beta" --build-number 1 --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests

  assert_fails "rejects invalid --build-number '0'" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number "0" --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests
  assert_fails "rejects invalid --build-number '-1'" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number "-1" --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests
  assert_fails "rejects invalid --build-number 'abc'" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number "abc" --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests

  local project_version=""
  project_version="$(read_project_version)"
  assert_eq "project.yml uses static dev placeholder MARKETING_VERSION=0.0.0" "$project_version" "0.0.0"
  assert_file_fixed "project.yml disables auto-updates by default for local builds" "$PROJECT_YML" 'MASKERADE_AUTO_UPDATE_ENABLED: "NO"'
  assert_file_fixed "project.yml enables Hardened Runtime for Release" "$PROJECT_YML" 'ENABLE_HARDENED_RUNTIME: YES'
  assert_file_fixed "project.yml enables DEAD_CODE_STRIPPING for Release" "$PROJECT_YML" 'DEAD_CODE_STRIPPING: YES'
  assert_file_fixed "project.yml enables wholemodule compilation for Release" "$PROJECT_YML" 'SWIFT_COMPILATION_MODE: wholemodule'
  assert_file_fixed "project.yml emits dwarf-with-dsym for Release" "$PROJECT_YML" 'DEBUG_INFORMATION_FORMAT: dwarf-with-dsym'
  assert_file_fixed "project.yml enables ENABLE_STRICT_OBJC_MSGSEND for Release" "$PROJECT_YML" 'ENABLE_STRICT_OBJC_MSGSEND: YES'

  assert_file_fixed "Makefile disables auto-updates for make release / make install" "$MAKEFILE_PATH" 'MASKERADE_AUTO_UPDATE_ENABLED=NO'
  assert_file_fixed "Makefile aligns make release with ad-hoc ENABLE_HARDENED_RUNTIME=NO" "$MAKEFILE_PATH" 'ENABLE_HARDENED_RUNTIME=NO'
  assert_file_fixed "Makefile aligns make release with CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO" "$MAKEFILE_PATH" 'CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO'
  assert_file_fixed "Makefile targets project.pbxproj instead of xcodeproj dir" "$MAKEFILE_PATH" 'PROJECT_PBX   := $(PROJECT)/project.pbxproj'
  local verify_release_line=""
  local rm_installed_line=""
  verify_release_line="$(grep -n 'codesign --verify --deep --strict "$(RELEASE_APP)"' "$MAKEFILE_PATH" | head -n 1 | cut -d: -f1 || true)"
  rm_installed_line="$(grep -n 'rm -rf "$(INSTALLED_APP)"' "$MAKEFILE_PATH" | head -n 1 | cut -d: -f1 || true)"
  if [[ -n "$verify_release_line" && -n "$rm_installed_line" && "$verify_release_line" -lt "$rm_installed_line" ]]; then
    pass "Makefile verifies RELEASE_APP codesign before removing INSTALLED_APP"
  else
    fail "Makefile verifies RELEASE_APP codesign before removing INSTALLED_APP" \
      "verify line=${verify_release_line:-none}, rm line=${rm_installed_line:-none}"
  fi
  if grep -Eq '^package:[[:space:]]+\$\(PROJECT' "$MAKEFILE_PATH"; then
    fail "Makefile package target avoids redundant xcodegen" "package target still depends on PROJECT"
  else
    pass "Makefile package target avoids redundant xcodegen"
  fi

  assert_file_fixed "generate-popover-screenshots.sh keeps project.pbxproj fresh" "$SCREENSHOT_SCRIPT" 'make Maskerade.xcodeproj/project.pbxproj'
  assert_file_fixed "generate-popover-screenshots.sh fails clearly when cwebp is missing" "$SCREENSHOT_SCRIPT" 'Error: cwebp not found'

  assert_file_fixed "release.sh enables auto-updates for Developer ID releases" "$RELEASE_SCRIPT" 'MASKERADE_AUTO_UPDATE_ENABLED=YES'
  assert_file_fixed "release.sh disables auto-updates for ad-hoc packages" "$RELEASE_SCRIPT" 'MASKERADE_AUTO_UPDATE_ENABLED=NO'

  assert_fails "rejects --keychain without a value" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --keychain
  assert_fails "rejects nonexistent --keychain path" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --keychain "${TMP_DIR}/missing.keychain-db" --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests
  assert_fails "rejects --keychain path containing double quote" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --keychain "${TMP_DIR}/bad\"name.keychain-db" --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests
  assert_fails "rejects --keychain path containing dollar sign" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --keychain "${TMP_DIR}/bad\$name.keychain-db" --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests
  assert_fails "rejects --keychain path containing newline" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --keychain "${TMP_DIR}/bad"$'\n'"name.keychain-db" --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests

  assert_file_fixed "release.sh supports --keychain option" "$RELEASE_SCRIPT" "--keychain"
  assert_file_fixed "release.sh quotes --keychain inside OTHER_CODE_SIGN_FLAGS" "$RELEASE_SCRIPT" '--keychain \"${KEYCHAIN_PATH}\"'
  assert_file_fixed "release.sh passes --keychain to codesign for DMG signing" "$RELEASE_SCRIPT" '--keychain "$KEYCHAIN_PATH"'
  if grep -Eq 'codesign -d --entitlements.*\|\|[[:space:]]*true' "$RELEASE_SCRIPT"; then
    fail "release.sh does not swallow codesign -d --entitlements errors" "found '|| true' on codesign -d --entitlements"
  else
    pass "release.sh does not swallow codesign -d --entitlements errors"
  fi
  assert_file_fixed "release.sh parses hdiutil attach -plist" "$RELEASE_SCRIPT" '-plist'
  assert_file_fixed "release.sh reads MIN_OS from built Info.plist via PlistBuddy" "$RELEASE_SCRIPT" 'Print :LSMinimumSystemVersion'
  assert_file_fixed "release.sh passes layout icon coordinates to generate-dmg-background.swift" "$RELEASE_SCRIPT" '--left-icon-x "$DMG_LEFT_ICON_X"'
  assert_file_fixed "release.sh verifies codesign -dvv metadata" "$RELEASE_SCRIPT" 'codesign -dvv "$APP_PATH"'
  assert_file_fixed "release.sh asserts Hardened Runtime flag on app" "$RELEASE_SCRIPT" 'flags=.*runtime'
  assert_file_fixed "release.sh asserts secure Timestamp on app" "$RELEASE_SCRIPT" '^Timestamp='
  assert_file_fixed "release.sh asserts Developer ID Application authority on app" "$RELEASE_SCRIPT" '^Authority=Developer ID Application:'
  assert_file_fixed "release.sh zips Maskerade.app with ditto before notarization" "$RELEASE_SCRIPT" 'ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"'
  assert_file_fixed "release.sh passes --timeout 30m to notarytool submit" "$RELEASE_SCRIPT" '--timeout 30m'
  assert_file_fixed "release.sh captures notarytool exit code without set -e swallowing output" "$RELEASE_SCRIPT" '|| rc=$?'
  assert_file_fixed "release.sh staples Maskerade.app" "$RELEASE_SCRIPT" 'xcrun stapler staple "$APP_PATH"'
  assert_file_fixed "release.sh validates stapled Maskerade.app" "$RELEASE_SCRIPT" 'xcrun stapler validate "$APP_PATH"'
  assert_file_fixed "release.sh assesses Maskerade.app with spctl --type exec" "$RELEASE_SCRIPT" 'spctl --assess --type exec -vv "$APP_PATH"'
  assert_file_fixed "release.sh assesses DMG with spctl --type open" "$RELEASE_SCRIPT" 'spctl --assess --type open --context context:primary-signature -vv "$DMG_PATH"'
  assert_file_fixed "release.sh uses generate-dmg-dsstore.swift for DMG layout" "$RELEASE_SCRIPT" 'generate-dmg-dsstore.swift'
  if grep -Eq 'osascript|tell application "Finder"' "$RELEASE_SCRIPT"; then
    fail "release.sh does not depend on Finder AppleScript automation" "found osascript or Finder automation in release.sh"
  else
    pass "release.sh does not depend on Finder AppleScript automation"
  fi

  if [[ -x "$BG_GENERATOR" ]]; then
    pass "generate-dmg-background.swift exists and is executable"
    if grep -Fq "import AppKit" "$BG_GENERATOR"; then
      fail "generate-dmg-background.swift avoids AppKit for headless safety" "found import AppKit"
    else
      pass "generate-dmg-background.swift avoids AppKit for headless safety"
    fi
    local bg_bin="${TMP_DIR}/generate-dmg-background"
    assert_succeeds "generate-dmg-background.swift compiles cleanly with swiftc" \
      swiftc -module-cache-path "${TMP_DIR}/swift-module-cache" -o "$bg_bin" "$BG_GENERATOR"
    if [[ -x "$bg_bin" ]]; then
      assert_succeeds "generate-dmg-background.swift --help exits 0" "$bg_bin" --help
      assert_fails "generate-dmg-background.swift rejects empty --output" "$bg_bin" --output ""
      assert_fails "generate-dmg-background.swift rejects unsupported extension .jpg" "$bg_bin" --output "${TMP_DIR}/bad.jpg"
      local bg_preview="${TMP_DIR}/dmg-bg-preview.png"
      local bg_tiff="${TMP_DIR}/dmg-bg.tiff"
      assert_succeeds "generate-dmg-background.swift renders background tiff and preview png" \
        "$bg_bin" --output "$bg_tiff" --preview-png "$bg_preview" --left-icon-x 165 --right-icon-x 435 --icon-y 228
      assert_succeeds "DMG background includes menu bar icons and light label pills" \
        swift -module-cache-path "${TMP_DIR}/swift-module-cache" -e '
import CoreGraphics
import Foundation
import ImageIO

let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fputs("failed to load preview image\n", stderr); exit(1)
}
let w = img.width, h = img.height
guard w == 1200 && h == 800 else {
    fputs("unexpected dimensions: \(w)x\(h)\n", stderr); exit(1)
}
var data = [UInt8](repeating: 0, count: w * h * 4)
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { exit(1) }
ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))

func px(_ x: Int, _ y: Int) -> (Int, Int, Int) {
    let i = (y * w + x) * 4
    return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
}

// Verify pure-black menu bar contains bright left and right icons (2x: y=0..<48).
var leftBright = 0, rightBright = 0
for y in 4..<44 {
    for x in 20..<260 {
        let (r, g, b) = px(x, y)
        if r > 180 && g > 180 && b > 180 { leftBright += 1 }
    }
    for x in 960..<1180 {
        let (r, g, b) = px(x, y)
        if r > 180 && g > 180 && b > 180 { rightBright += 1 }
    }
}
guard leftBright > 100 && rightBright > 100 else {
    fputs("missing menu bar icons (leftBright=\(leftBright), rightBright=\(rightBright))\n", stderr)
    exit(1)
}

// Verify light label pills at both icon label centers (165, 302.5) and (435, 302.5) @2x.
for centerX in [330, 870] {
    let (r, g, b) = px(centerX, 605)
    guard r > 150 && g > 150 && b > 160 else {
        fputs("expected light label pill at (\(centerX), 605), got (\(r),\(g),\(b))\n", stderr)
        exit(1)
    }
}
' "$bg_preview"
    fi
  else
    fail "generate-dmg-background.swift exists and is executable" "missing or not executable: ${BG_GENERATOR}"
  fi

  if [[ -x "$DSSTORE_GENERATOR" ]]; then
    pass "generate-dmg-dsstore.swift exists and is executable"
    local dsstore_bin="${TMP_DIR}/generate-dmg-dsstore"
    assert_succeeds "generate-dmg-dsstore.swift compiles cleanly with swiftc" \
      swiftc -module-cache-path "${TMP_DIR}/swift-module-cache" -o "$dsstore_bin" "$DSSTORE_GENERATOR"

    if [[ -x "$dsstore_bin" ]]; then
      assert_succeeds "generate-dmg-dsstore.swift --help exits 0" \
        "$dsstore_bin" --help
      assert_fails "generate-dmg-dsstore.swift rejects missing required arguments" \
        "$dsstore_bin"
      assert_fails "generate-dmg-dsstore.swift rejects invalid --window-bounds" \
        "$dsstore_bin" \
          --mount-point "$TMP_DIR" --volume-name "Maskerade" --background ".background/bg.tiff" --window-bounds "bad"
      assert_fails "generate-dmg-dsstore.swift rejects invalid --icon format" \
        "$dsstore_bin" \
          --mount-point "$TMP_DIR" --volume-name "Maskerade" --background ".background/bg.tiff" --icon "missing-coords"
      assert_fails "generate-dmg-dsstore.swift rejects NaN --icon-size" \
        "$dsstore_bin" \
          --mount-point "$TMP_DIR" --volume-name "Maskerade" --background ".background/bg.tiff" --icon-size "nan"
      assert_fails "generate-dmg-dsstore.swift rejects inf --text-size" \
        "$dsstore_bin" \
          --mount-point "$TMP_DIR" --volume-name "Maskerade" --background ".background/bg.tiff" --text-size "inf"
      assert_fails "generate-dmg-dsstore.swift rejects empty --output" \
        "$dsstore_bin" \
          --mount-point "$TMP_DIR" --volume-name "Maskerade" --background ".background/bg.tiff" --output ""
      assert_fails "generate-dmg-dsstore.swift rejects duplicate --icon names" \
        "$dsstore_bin" \
          --mount-point "$TMP_DIR" --volume-name "Maskerade" --background ".background/bg.tiff" \
          --icon "Maskerade.app:165,228" --icon "maskerade.app:200,228"
      assert_fails "generate-dmg-dsstore.swift rejects '..' in --background" \
        "$dsstore_bin" \
          --mount-point "$TMP_DIR" --volume-name "Maskerade" --background "../escape.tiff"
      assert_fails "generate-dmg-dsstore.swift rejects '.' segment in --background" \
        "$dsstore_bin" \
          --mount-point "$TMP_DIR" --volume-name "Maskerade" --background "./bg.tiff"

      local mock_mount="${TMP_DIR}/mock-dsstore-mount"
      mkdir -p "${mock_mount}/.background"
      printf 'fake-tiff' > "${mock_mount}/.background/background.tiff"
      assert_succeeds "generate-dmg-dsstore.swift writes .DS_Store headlessly" \
        "$dsstore_bin" \
          --mount-point "$mock_mount" \
          --volume-name "Maskerade" \
          --background ".background/background.tiff" \
          --window-bounds "200,300,600,428" \
          --icon-size 112 \
          --text-size 13 \
          --icon "Maskerade.app:165,228" \
          --icon "Applications:435,228"
      assert_succeeds "generated mock .DS_Store passes binary layout verification" \
        verify_ds_store_file "${mock_mount}/.DS_Store"

      # Trigger multi-page B-tree splitting and verify non-empty leaves and UTF-16 sort order.
      local multipage_args=(
        --mount-point "$mock_mount"
        --volume-name "Maskerade"
        --background ".background/background.tiff"
        --output "${TMP_DIR}/multipage.DS_Store"
        --window-bounds "200,300,600,428"
        --icon-size 112
        --text-size 13
        --icon "Maskerade.app:165,228"
        --icon "Applications:435,228"
      )
      local i=0
      for i in $(seq -w 1 70); do
        multipage_args+=(--icon "Item_${i}_LongFilenameForBTreeSplitTest.txt:$((10 + 10#$i)),100")
      done
      assert_succeeds "generate-dmg-dsstore.swift splits multi-page B-tree cleanly" \
        "$dsstore_bin" "${multipage_args[@]}"
      assert_succeeds "multi-page .DS_Store has height >= 1, sorted keys, and no empty leaves" \
        verify_ds_store_file "${TMP_DIR}/multipage.DS_Store" "" 1
    fi
  else
    fail "generate-dmg-dsstore.swift exists and is executable" "missing or not executable: ${DSSTORE_GENERATOR}"
  fi

  local app_notary_line=""
  local dmg_create_line=""
  app_notary_line="$(grep -n 'notarize_artifact "\$APP_ZIP" "app"' "$RELEASE_SCRIPT" | head -n 1 | cut -d: -f1 || true)"
  dmg_create_line="$(grep -n 'hdiutil create' "$RELEASE_SCRIPT" | head -n 1 | cut -d: -f1 || true)"
  if [[ -n "$app_notary_line" && -n "$dmg_create_line" && "$app_notary_line" -lt "$dmg_create_line" ]]; then
    pass "release.sh notarizes Maskerade.app before creating DMG"
  else
    fail "release.sh notarizes Maskerade.app before creating DMG" \
      "app notarization line=${app_notary_line:-none}, hdiutil create line=${dmg_create_line:-none}"
  fi

  local rc=0
  local out=""
  out="$(
    unset DEVELOPER_ID_APPLICATION
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --output-dir "$guard_out" --skip-notarize --skip-tests 2>&1
  )" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    pass "fails safely when DEVELOPER_ID_APPLICATION is unset without --allow-adhoc"
  else
    fail "fails safely when DEVELOPER_ID_APPLICATION is unset without --allow-adhoc" \
      "expected non-zero exit, got 0: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-240)"
  fi

  rc=0
  out="$(
    DEVELOPER_ID_APPLICATION="" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --output-dir "$guard_out" --skip-notarize --skip-tests 2>&1
  )" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    pass "fails safely when DEVELOPER_ID_APPLICATION is empty without --allow-adhoc"
  else
    fail "fails safely when DEVELOPER_ID_APPLICATION is empty without --allow-adhoc" \
      "expected non-zero exit, got 0: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-240)"
  fi
}

run_packaging_smoke_test() {
  printf '\n== end-to-end packaging smoke test ==\n'

  if [[ ! -x "$RELEASE_SCRIPT" || ! -x "$RENDER_CASK" ]]; then
    fail "packaging prerequisites exist" "release.sh or render-cask.sh is missing or not executable"
    return
  fi

  local pkg_out="${TMP_DIR}/dist"
  local pkg_log="${TMP_DIR}/release.log"
  local rc=0

  env -u DEVELOPER_ID_APPLICATION "$RELEASE_SCRIPT" \
    --version "9.9.9" \
    --build-number "42" \
    --output-dir "$pkg_out" \
    --allow-adhoc \
    --skip-notarize \
    --skip-tests >"$pkg_log" 2>&1 || rc=$?

  if [[ "$rc" -eq 0 ]]; then
    pass "release.sh builds and packages 9.9.9 (build 42) in ad-hoc mode"
  else
    fail "release.sh builds and packages 9.9.9 (build 42) in ad-hoc mode" \
      "exit ${rc}; last 25 lines of release.log:"
    tail -n 25 "$pkg_log" | sed 's/^/      | /' >&2
    return
  fi

  local release_env="${pkg_out}/release.env"
  local dmg_path="${pkg_out}/Maskerade-9.9.9.dmg"
  local sha_path="${pkg_out}/Maskerade-9.9.9.dmg.sha256"

  if [[ -f "$dmg_path" ]]; then
    pass "Maskerade-9.9.9.dmg exists"
  else
    fail "Maskerade-9.9.9.dmg exists" "missing: ${dmg_path}"
    return
  fi

  if [[ -f "$sha_path" ]]; then
    pass "Maskerade-9.9.9.dmg.sha256 exists"
  else
    fail "Maskerade-9.9.9.dmg.sha256 exists" "missing: ${sha_path}"
  fi

  if [[ -f "$sha_path" ]]; then
    local shasum_out=""
    rc=0
    shasum_out="$(cd "$pkg_out" && shasum -a 256 -c "Maskerade-9.9.9.dmg.sha256" 2>&1)" || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      pass "shasum -a 256 -c passes for Maskerade-9.9.9.dmg.sha256"
    else
      fail "shasum -a 256 -c passes for Maskerade-9.9.9.dmg.sha256" "$shasum_out"
    fi
  fi

  local actual_sha=""
  actual_sha="$(shasum -a 256 "$dmg_path" | awk '{print $1}')"

  if [[ -f "$release_env" ]]; then
    pass "release.env exists"
    local env_version=""
    local env_build=""
    local env_sha=""
    local env_manifest=""
    env_version="$(read_env_value "$release_env" "VERSION")"
    env_build="$(read_env_value "$release_env" "BUILD_NUMBER")"
    env_sha="$(read_env_value "$release_env" "SHA256")"
    env_manifest="$(read_env_value "$release_env" "MANIFEST_PATH")"

    local canonical_pkg_out=""
    canonical_pkg_out="$(cd "$pkg_out" && pwd)"
    assert_eq "release.env exports VERSION=9.9.9" "$env_version" "9.9.9"
    assert_eq "release.env exports BUILD_NUMBER=42" "$env_build" "42"
    assert_eq "release.env exports SHA256 matching DMG" "$env_sha" "$actual_sha"
    assert_eq "release.env exports MANIFEST_PATH" "$env_manifest" "${canonical_pkg_out}/update.json"
  else
    fail "release.env exists" "missing: ${release_env}"
  fi

  local manifest_file="${pkg_out}/update.json"
  if [[ -f "$manifest_file" && -s "$manifest_file" ]]; then
    pass "update.json exists and is non-empty"
    assert_succeeds "update.json is valid JSON matching 9.9.9 / build 42 / DMG sha256" ruby -rjson -e '
      doc = JSON.parse(File.read(ARGV[0]))
      abort "version mismatch" unless doc["version"] == "9.9.9"
      abort "build mismatch" unless doc["build"] == 42
      abort "sha256 mismatch" unless doc["sha256"] == ARGV[1]
      abort "dmgURL mismatch" unless doc["dmgURL"] == "https://github.com/tsndr/Maskerade/releases/download/v9.9.9/Maskerade-9.9.9.dmg"
      abort "releaseNotesURL mismatch" unless doc["releaseNotesURL"] == "https://github.com/tsndr/Maskerade/releases/tag/v9.9.9"
    ' "$manifest_file" "$actual_sha"
  else
    fail "update.json exists and is non-empty" "missing or empty: ${manifest_file}"
  fi

  MOUNT_DIR="${TMP_DIR}/dmg-mount"
  mkdir -p "$MOUNT_DIR"

  local attach_out=""
  rc=0
  attach_out="$(hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT_DIR" "$dmg_path" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    DMG_MOUNTED=1
    pass "mounts Maskerade-9.9.9.dmg read-only"
  else
    fail "mounts Maskerade-9.9.9.dmg read-only" "$attach_out"
    return
  fi

  local mounted_app="${MOUNT_DIR}/Maskerade.app"
  local mounted_bin="${mounted_app}/Contents/MacOS/Maskerade"
  local mounted_plist="${mounted_app}/Contents/Info.plist"
  local mounted_apps_link="${MOUNT_DIR}/Applications"

  if [[ -d "$mounted_app" ]]; then
    pass "Maskerade.app exists inside mounted DMG"
  else
    fail "Maskerade.app exists inside mounted DMG" "missing: ${mounted_app}"
  fi

  if [[ -L "$mounted_apps_link" ]]; then
    local link_target=""
    link_target="$(readlink "$mounted_apps_link")"
    assert_eq "Applications symlink points to /Applications" "$link_target" "/Applications"
  else
    fail "Applications symlink points to /Applications" "missing symlink: ${mounted_apps_link}"
  fi

  local mounted_bg_dir="${MOUNT_DIR}/.background"
  local mounted_bg_file="${mounted_bg_dir}/background.tiff"
  local mounted_ds_store="${MOUNT_DIR}/.DS_Store"

  if [[ -f "$mounted_bg_file" && -s "$mounted_bg_file" ]]; then
    pass "DMG background artwork exists inside mounted DMG"
  else
    fail "DMG background artwork exists inside mounted DMG" "missing or empty: ${mounted_bg_file}"
  fi

  if ls -ldO "$mounted_bg_dir" 2>/dev/null | grep -Fq "hidden"; then
    pass ".background directory has hidden flag set"
  else
    fail ".background directory has hidden flag set" "flags: $(ls -ldO "$mounted_bg_dir" 2>&1 || true)"
  fi

  if [[ -f "$mounted_ds_store" && -s "$mounted_ds_store" ]]; then
    pass ".DS_Store exists inside mounted DMG"
    assert_succeeds "mounted DMG .DS_Store passes layout and bookmark resolution checks" \
      verify_ds_store_file "$mounted_ds_store" "$mounted_bg_file"
  else
    fail ".DS_Store exists inside mounted DMG" "missing or empty: ${mounted_ds_store}"
  fi

  if [[ -f "$mounted_bin" ]]; then
    local archs=""
    archs="$(lipo -archs "$mounted_bin" 2>/dev/null || true)"
    if [[ " ${archs} " == *" arm64 "* && " ${archs} " == *" x86_64 "* ]]; then
      pass "mounted binary is Universal (${archs})"
    else
      fail "mounted binary is Universal" "lipo -archs reported: '${archs}'"
    fi
  else
    fail "mounted binary exists" "missing: ${mounted_bin}"
  fi

  if [[ -f "$mounted_plist" ]]; then
    local short_ver=""
    local build_ver=""
    local auto_update_flag=""
    short_ver="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$mounted_plist" 2>/dev/null || true)"
    build_ver="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$mounted_plist" 2>/dev/null || true)"
    auto_update_flag="$(/usr/libexec/PlistBuddy -c "Print :MaskeradeAutoUpdateEnabled" "$mounted_plist" 2>/dev/null || true)"
    assert_eq "mounted Info.plist CFBundleShortVersionString == 9.9.9" "$short_ver" "9.9.9"
    assert_eq "mounted Info.plist CFBundleVersion == 42" "$build_ver" "42"
    assert_eq "mounted ad-hoc Info.plist MaskeradeAutoUpdateEnabled == NO" "$auto_update_flag" "NO"
  else
    fail "mounted Info.plist exists" "missing: ${mounted_plist}"
  fi

  if [[ -d "$mounted_app" ]]; then
    assert_succeeds "codesign --verify --deep --strict passes on mounted app" \
      codesign --verify --deep --strict "$mounted_app"

    local mounted_entitlements=""
    mounted_entitlements="$(codesign -d --entitlements - --xml "$mounted_app" 2>/dev/null)"
    if printf '%s' "$mounted_entitlements" | grep -Fq "com.apple.security.get-task-allow"; then
      fail "mounted app omits com.apple.security.get-task-allow entitlement" "found com.apple.security.get-task-allow"
    else
      pass "mounted app omits com.apple.security.get-task-allow entitlement"
    fi
  fi

  hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach -force "$MOUNT_DIR" -quiet
  DMG_MOUNTED=0

  local rendered_smoke_cask="${TMP_DIR}/maskerade-smoke.rb"
  rc=0
  "$RENDER_CASK" "9.9.9" "$actual_sha" >"$rendered_smoke_cask" 2>"${TMP_DIR}/render-smoke.err" || rc=$?
  if [[ "$rc" -eq 0 && -s "$rendered_smoke_cask" ]]; then
    pass "render-cask.sh renders cask for 9.9.9 with real DMG SHA-256"
    assert_succeeds "rendered smoke cask passes ruby -c" ruby -c "$rendered_smoke_cask"
    assert_file_fixed "rendered smoke cask has version 9.9.9" "$rendered_smoke_cask" 'version "9.9.9"'
    assert_file_fixed "rendered smoke cask has real DMG sha256" "$rendered_smoke_cask" "sha256 \"${actual_sha}\""
  else
    fail "render-cask.sh renders cask for 9.9.9 with real DMG SHA-256" \
      "exit ${rc}: $(cat "${TMP_DIR}/render-smoke.err")"
  fi
}

run_workflow_contract_tests() {
  printf '\n== GitHub Actions workflow contract tests ==\n'

  local ci_yml="${ROOT_DIR}/.github/workflows/ci.yml"
  local release_yml="${ROOT_DIR}/.github/workflows/release.yml"
  local pages_yml="${ROOT_DIR}/.github/workflows/pages.yml"
  local setup_action="${ROOT_DIR}/.github/actions/setup-macos-env/action.yml"

  assert_succeeds "ci.yml is valid YAML" ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$ci_yml"
  assert_succeeds "release.yml is valid YAML" ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$release_yml"
  assert_succeeds "pages.yml is valid YAML" ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$pages_yml"
  assert_succeeds "setup-macos-env/action.yml is valid YAML" ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$setup_action"

  assert_file_fixed "setup-macos-env prioritizes /opt/homebrew/bin before /usr/local/bin" \
    "$setup_action" 'for dir in /opt/homebrew/bin /usr/local/bin; do'

  local wf=""
  for wf in "$ci_yml" "$release_yml" "$pages_yml"; do
    local wf_name
    wf_name="$(basename "$wf")"
    assert_succeeds "${wf_name} pins every remote uses: (step and job) to a 40-char commit SHA" ruby -ryaml -e '
      doc = YAML.load_file(ARGV[0])
      uses = []
      (doc["jobs"] || {}).each_value do |job|
        next unless job.is_a?(Hash)
        uses << job["uses"] if job["uses"]
        (job["steps"] || []).each do |step|
          uses << step["uses"] if step.is_a?(Hash) && step["uses"]
        end
      end
      abort "no uses: entries found" if uses.empty?
      remote = uses.reject { |u| u.start_with?("./") }
      bad = remote.reject { |u| u =~ /\A[^@]+@[0-9a-f]{40}\z/ }
      abort "unpinned actions: #{bad.join(", ")}" unless bad.empty?
    ' "$wf"

    assert_succeeds "${wf_name} sets persist-credentials: false on every actions/checkout" ruby -ryaml -e '
      doc = YAML.load_file(ARGV[0])
      checkouts = 0
      (doc["jobs"] || {}).each do |jname, job|
        next unless job.is_a?(Hash)
        (job["steps"] || []).each do |step|
          next unless step.is_a?(Hash) && step["uses"].to_s.start_with?("actions/checkout@")
          checkouts += 1
          with_cfg = step["with"]
          unless with_cfg.is_a?(Hash) && with_cfg["persist-credentials"] == false
            abort "job #{jname} checkout missing persist-credentials: false"
          end
        end
      end
      abort "expected at least one actions/checkout" if checkouts == 0
    ' "$wf"

    assert_succeeds "${wf_name} defines timeout-minutes on every job" ruby -ryaml -e '
      doc = YAML.load_file(ARGV[0])
      jobs = doc["jobs"] || {}
      abort "no jobs found" if jobs.empty?
      missing = jobs.select { |_k, v| !v.is_a?(Hash) || !v["timeout-minutes"].is_a?(Integer) || v["timeout-minutes"] <= 0 }.keys
      abort "jobs missing timeout-minutes: #{missing.join(", ")}" unless missing.empty?
    ' "$wf"
  done

  assert_file_fixed "ci.yml gates self-hosted runner on push events" "$ci_yml" "github.event_name == 'push'"
  assert_file_fixed "ci.yml scopes self-hosted runner to tsndr/Maskerade" "$ci_yml" "github.repository == 'tsndr/Maskerade'"
  assert_file_fixed "ci.yml targets self-hosted macOS ARM64 runner" "$ci_yml" '["self-hosted", "macOS", "ARM64"]'
  assert_file_fixed "ci.yml falls back to GitHub-hosted macos-26 for PRs" "$ci_yml" "|| 'macos-26'"
  assert_file_fixed "ci.yml runs site tests" "$ci_yml" "node --test site/tests/site.test.mjs"

  assert_file_fixed "pages.yml excludes tests from staged site" "$pages_yml" "rm -rf _site/tests"
  assert_file_regex "pages.yml uploads staged _site directory" "$pages_yml" '^[[:space:]]*path:[[:space:]]*_site[[:space:]]*$'

  assert_file_fixed "release.yml targets self-hosted macOS ARM64 runner" "$release_yml" "runs-on: [self-hosted, macOS, ARM64]"
  assert_file_fixed "release.yml restricts non-dry-run dispatch to refs/heads/main" "$release_yml" 'refs/heads/main'
  assert_file_fixed "release.yml requires explicit version for non-dry-run workflow_dispatch" "$release_yml" 'Non-dry-run workflow_dispatch releases require an explicit version input'
  assert_file_fixed "release.yml refuses to publish placeholder version 0.0.0" "$release_yml" 'Refusing to publish placeholder version'
  assert_file_fixed "release.yml checks remote tag existence before workflow_dispatch publish" "$release_yml" 'git ls-remote --exit-code --tags origin "refs/tags/${TAG}"'
  if grep -Fq -- "--verify-project-version" "$release_yml"; then
    fail "release.yml does not require project.yml version sync" "found --verify-project-version in release.yml"
  else
    pass "release.yml does not require project.yml version sync"
  fi
  assert_file_fixed "release.yml sets umask 077 before handling signing material" "$release_yml" 'umask 077'
  assert_file_fixed "release.yml uses unique per-run keychain filename" "$release_yml" 'build-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}.keychain-db'
  assert_file_fixed "release.yml falls back to login.keychain-db when saved keychains file is empty" "$release_yml" 'login.keychain-db'
  assert_file_fixed "release.yml passes --keychain to release.sh" "$release_yml" '--keychain "$KEYCHAIN_PATH"'
  assert_file_fixed "release.yml isolates user keychain search list to temp keychain" "$release_yml" 'security list-keychains -d user -s "$KEYCHAIN_PATH"'
  assert_file_fixed "release.yml restores saved user keychain list on cleanup" "$release_yml" 'security list-keychains -d user -s "${RESTORE_KEYCHAINS[@]}"'
  assert_file_fixed "release.yml sets temp keychain as default user keychain" "$release_yml" 'security default-keychain -d user -s "$KEYCHAIN_PATH"'
  assert_file_fixed "release.yml restores saved default user keychain on cleanup" "$release_yml" 'security default-keychain -d user -s "$RESTORE_DEFAULT_KEYCHAIN"'
  assert_file_fixed "release.yml imports pinned Developer ID G2 intermediate CA" "$release_yml" 'DEV_ID_G2_SHA256="f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a"'
  assert_file_fixed "release.yml adds Developer ID G2 intermediate CA to temp keychain" "$release_yml" 'security add-certificates -k "$KEYCHAIN_PATH" "$DEV_ID_G2_CERT_PATH"'
  assert_file_fixed "release.yml validates signing identity in temp keychain" "$release_yml" 'security find-identity -v -p codesigning "$KEYCHAIN_PATH"'
  assert_file_fixed "release.yml sets temp keychain lock timeout to 1800s" "$release_yml" 'security set-keychain-settings -lut 1800 "$KEYCHAIN_PATH"'
  assert_file_fixed "release.yml restricts cert import to codesign and security" "$release_yml" '-T /usr/bin/codesign'
  assert_file_fixed "release.yml also permits security on imported cert" "$release_yml" '-T /usr/bin/security'
  if grep -Eq '^[[:space:]]*-A[[:space:]]*\\?$' "$release_yml"; then
    fail "release.yml does not use -A when importing signing cert" "found -A in release.yml"
  else
    pass "release.yml does not use -A when importing signing cert"
  fi
  if grep -Fq -- "--clobber" "$release_yml"; then
    fail "release.yml refuses to clobber existing GitHub Releases" "found --clobber in release.yml"
  else
    pass "release.yml refuses to clobber existing GitHub Releases"
  fi
  if grep -Fq "Maskerade-*.dmg" "$release_yml"; then
    fail "release.yml uses exact artifact paths instead of DMG globs" "found Maskerade-*.dmg glob in release.yml"
  else
    pass "release.yml uses exact artifact paths instead of DMG globs"
  fi
  assert_succeeds "release.yml separates build (contents: read), publish (contents: write), and bump-homebrew-cask (permissions: {})" ruby -ryaml -e '
    doc = YAML.load_file(ARGV[0])
    jobs = doc["jobs"] || {}
    rel = jobs["release"] or abort "missing release job"
    pub = jobs["publish"] or abort "missing publish job"
    bump = jobs["bump-homebrew-cask"] or abort "missing bump-homebrew-cask job"
    abort "release job should only have contents: read" unless rel["permissions"] == { "contents" => "read" }
    abort "publish job must have contents: write" unless pub["permissions"] == { "contents" => "write" }
    abort "bump-homebrew-cask must have empty permissions {}" unless bump["permissions"] == {}
    abort "publish job must depend on release" unless pub["needs"] == "release" || pub["needs"] == ["release"]
  ' "$release_yml"
  assert_file_fixed "release.yml publish job verifies artifact checksum with shasum -a 256 -c" "$release_yml" 'shasum -a 256 -c "Maskerade-${VERSION}.dmg.sha256"'
  assert_file_fixed "release.yml uploads update.json artifact" "$release_yml" 'build/release/update.json'
  assert_file_fixed "release.yml attaches update.json to GitHub Release" "$release_yml" 'gh release create "$TAG" "$DMG" "$SHA" "$MANIFEST"'
  assert_file_fixed "release.yml titles GitHub Releases with the tag" "$release_yml" '--title "$TAG"'
  assert_file_fixed "release.yml unsets HOMEBREW_NO_AUTO_UPDATE before cask bump" "$release_yml" "unset HOMEBREW_NO_AUTO_UPDATE"
  assert_file_fixed "release.yml prioritizes /opt/homebrew/bin before /usr/local/bin in cask bump" "$release_yml" 'for dir in /opt/homebrew/bin /usr/local/bin; do'
  assert_file_fixed "release.yml retries checking release URL reachability with curl timeouts" "$release_yml" 'curl --fail --silent --show-error --location --head --connect-timeout 10 --max-time 30 "$RELEASE_URL"'
  assert_file_fixed "release.yml passes HOMEBREW_GIT_NAME for cask bump" "$release_yml" "HOMEBREW_GIT_NAME:"
  if grep -Fq "git config --global" "$release_yml"; then
    fail "release.yml does not mutate global git config" "found 'git config --global' in release.yml"
  else
    pass "release.yml does not mutate global git config"
  fi
}

run_update_manifest_tests() {
  printf '\n== generate-update-manifest.sh contract tests ==\n'

  if [[ ! -x "$MANIFEST_GENERATOR" ]]; then
    fail "generate-update-manifest.sh exists and is executable" "missing or not executable: ${MANIFEST_GENERATOR}"
    return
  fi
  pass "generate-update-manifest.sh exists and is executable"

  if grep -Fq '.tmp.$$' "$MANIFEST_GENERATOR"; then
    fail "generate-update-manifest.sh uses mktemp instead of predictable .tmp.\$\$" "found .tmp.\$\$"
  else
    pass "generate-update-manifest.sh uses mktemp instead of predictable .tmp.\$\$"
  fi
  assert_file_fixed "generate-update-manifest.sh creates temp file with mktemp" "$MANIFEST_GENERATOR" 'mktemp'

  local valid_sha="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  local out_json="${TMP_DIR}/update-manifest.json"

  assert_fails "manifest rejects missing arguments" "$MANIFEST_GENERATOR"
  assert_fails "manifest rejects invalid version" "$MANIFEST_GENERATOR" --version "1.0" --build-number 1 --sha256 "$valid_sha"
  assert_fails "manifest rejects zero build number" "$MANIFEST_GENERATOR" --version "1.0.0" --build-number 0 --sha256 "$valid_sha"
  assert_fails "manifest rejects invalid sha256" "$MANIFEST_GENERATOR" --version "1.0.0" --build-number 1 --sha256 "not-hex"
  assert_fails "manifest rejects invalid min-os" "$MANIFEST_GENERATOR" --version "1.0.0" --build-number 1 --sha256 "$valid_sha" --min-os "26"
  assert_fails "manifest rejects invalid published-at" "$MANIFEST_GENERATOR" --version "1.0.0" --build-number 1 --sha256 "$valid_sha" --published-at "2026-12-23"
  assert_fails "manifest rejects impossible calendar date 2026-02-30T12:00:00Z" "$MANIFEST_GENERATOR" --version "1.0.0" --build-number 1 --sha256 "$valid_sha" --published-at "2026-02-30T12:00:00Z"
  assert_fails "manifest rejects non-leap day 2026-02-29T12:00:00Z" "$MANIFEST_GENERATOR" --version "1.0.0" --build-number 1 --sha256 "$valid_sha" --published-at "2026-02-29T12:00:00Z"
  assert_fails "manifest rejects invalid hour 2026-12-23T25:00:00Z" "$MANIFEST_GENERATOR" --version "1.0.0" --build-number 1 --sha256 "$valid_sha" --published-at "2026-12-23T25:00:00Z"
  assert_succeeds "manifest accepts valid leap day 2024-02-29T23:59:59Z" \
    "$MANIFEST_GENERATOR" --version "1.0.0" --build-number 1 --sha256 "$valid_sha" --published-at "2024-02-29T23:59:59Z"

  assert_succeeds "manifest generates valid update.json" \
    "$MANIFEST_GENERATOR" \
    --version "v1.2.3" \
    --build-number 42 \
    --sha256 "$valid_sha" \
    --min-os "26.0" \
    --published-at "2026-12-23T12:00:00Z" \
    --output "$out_json"

  assert_succeeds "manifest JSON has expected fields and URLs" ruby -rjson -e '
    doc = JSON.parse(File.read(ARGV[0]))
    abort "version" unless doc["version"] == "1.2.3"
    abort "build" unless doc["build"] == 42
    abort "minOS" unless doc["minimumSystemVersion"] == "26.0"
    abort "sha256" unless doc["sha256"] == ARGV[1]
    abort "dmgURL" unless doc["dmgURL"] == "https://github.com/tsndr/Maskerade/releases/download/v1.2.3/Maskerade-1.2.3.dmg"
    abort "notesURL" unless doc["releaseNotesURL"] == "https://github.com/tsndr/Maskerade/releases/tag/v1.2.3"
    abort "publishedAt" unless doc["publishedAt"] == "2026-12-23T12:00:00Z"
  ' "$out_json" "$valid_sha"
}

run_render_cask_tests
run_update_manifest_tests
run_release_guard_tests
run_workflow_contract_tests

if [[ "$WITH_PACKAGING" -eq 1 ]]; then
  run_packaging_smoke_test
fi

printf '\nSummary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"

if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
