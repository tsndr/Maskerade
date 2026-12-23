#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RENDER_CASK="${ROOT_DIR}/scripts/render-cask.sh"
RELEASE_SCRIPT="${ROOT_DIR}/scripts/release.sh"
PROJECT_YML="${ROOT_DIR}/project.yml"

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

  assert_fails "rejects --keychain without a value" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --keychain
  assert_fails "rejects nonexistent --keychain path" \
    "$RELEASE_SCRIPT" --version "1.0.0" --build-number 1 --keychain "${TMP_DIR}/missing.keychain-db" --output-dir "$guard_out" --allow-adhoc --skip-notarize --skip-tests

  assert_file_fixed "release.sh supports --keychain option" "$RELEASE_SCRIPT" "--keychain"
  assert_file_fixed "release.sh passes --keychain to codesign for app signing" "$RELEASE_SCRIPT" '--keychain ${KEYCHAIN_PATH}'
  assert_file_fixed "release.sh passes --keychain to codesign for DMG signing" "$RELEASE_SCRIPT" '--keychain "$KEYCHAIN_PATH"'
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
      "exit ${rc}; tail: $(tail -n 10 "$pkg_log" | tr '\n' ' ' | cut -c1-240)"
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
    env_version="$(bash -c 'set -euo pipefail; source "$1"; printf "%s" "${VERSION:-}"' _ "$release_env" 2>/dev/null || true)"
    env_build="$(bash -c 'set -euo pipefail; source "$1"; printf "%s" "${BUILD_NUMBER:-}"' _ "$release_env" 2>/dev/null || true)"
    env_sha="$(bash -c 'set -euo pipefail; source "$1"; printf "%s" "${SHA256:-}"' _ "$release_env" 2>/dev/null || true)"

    assert_eq "release.env exports VERSION=9.9.9" "$env_version" "9.9.9"
    assert_eq "release.env exports BUILD_NUMBER=42" "$env_build" "42"
    assert_eq "release.env exports SHA256 matching DMG" "$env_sha" "$actual_sha"
  else
    fail "release.env exists" "missing: ${release_env}"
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
    short_ver="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$mounted_plist" 2>/dev/null || true)"
    build_ver="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$mounted_plist" 2>/dev/null || true)"
    assert_eq "mounted Info.plist CFBundleShortVersionString == 9.9.9" "$short_ver" "9.9.9"
    assert_eq "mounted Info.plist CFBundleVersion == 42" "$build_ver" "42"
  else
    fail "mounted Info.plist exists" "missing: ${mounted_plist}"
  fi

  if [[ -d "$mounted_app" ]]; then
    assert_succeeds "codesign --verify --deep --strict passes on mounted app" \
      codesign --verify --deep --strict "$mounted_app"

    local mounted_entitlements=""
    mounted_entitlements="$(codesign -d --entitlements - --xml "$mounted_app" 2>/dev/null || true)"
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

  assert_succeeds "ci.yml is valid YAML" ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$ci_yml"
  assert_succeeds "release.yml is valid YAML" ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$release_yml"
  assert_succeeds "pages.yml is valid YAML" ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$pages_yml"

  local wf=""
  for wf in "$ci_yml" "$release_yml" "$pages_yml"; do
    local wf_name
    wf_name="$(basename "$wf")"
    assert_succeeds "${wf_name} pins every uses: to a 40-char commit SHA" ruby -ryaml -e '
      doc = YAML.load_file(ARGV[0])
      uses = []
      (doc["jobs"] || {}).each_value do |job|
        (job["steps"] || []).each do |step|
          uses << step["uses"] if step.is_a?(Hash) && step["uses"]
        end
      end
      abort "no uses: entries found" if uses.empty?
      bad = uses.reject { |u| u =~ /\A[^@]+@[0-9a-f]{40}\z/ }
      abort "unpinned actions: #{bad.join(", ")}" unless bad.empty?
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
  if grep -Fq -- "--verify-project-version" "$release_yml"; then
    fail "release.yml does not require project.yml version sync" "found --verify-project-version in release.yml"
  else
    pass "release.yml does not require project.yml version sync"
  fi
  assert_file_fixed "release.yml passes --keychain to release.sh" "$release_yml" '--keychain "$KEYCHAIN_PATH"'
  assert_file_fixed "release.yml isolates user keychain search list to temp keychain" "$release_yml" 'security list-keychains -d user -s "$KEYCHAIN_PATH"'
  assert_file_fixed "release.yml restores saved user keychain list on cleanup" "$release_yml" 'security list-keychains -d user -s "${RESTORE_KEYCHAINS[@]}"'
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
  assert_file_fixed "release.yml titles GitHub Releases with the tag" "$release_yml" '--title "$TAG"'
  assert_file_fixed "release.yml unsets HOMEBREW_NO_AUTO_UPDATE before cask bump" "$release_yml" "unset HOMEBREW_NO_AUTO_UPDATE"
  assert_file_fixed "release.yml retries checking release URL reachability" "$release_yml" 'curl --fail --silent --show-error --location --head "$RELEASE_URL"'
  assert_file_fixed "release.yml passes HOMEBREW_GIT_NAME for cask bump" "$release_yml" "HOMEBREW_GIT_NAME:"
  if grep -Fq "git config --global" "$release_yml"; then
    fail "release.yml does not mutate global git config" "found 'git config --global' in release.yml"
  else
    pass "release.yml does not mutate global git config"
  fi
}

run_render_cask_tests
run_release_guard_tests
run_workflow_contract_tests

if [[ "$WITH_PACKAGING" -eq 1 ]]; then
  run_packaging_smoke_test
fi

printf '\nSummary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"

if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
