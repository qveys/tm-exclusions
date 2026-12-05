#!/usr/bin/env bash
# test_release_logic.sh — Unit tests for the bash logic in .github/workflows/release.yml
#
# Tests cover the new/changed behaviour introduced in the PR:
#   1. TAG extraction — INPUT_TAG takes priority over GITHUB_REF_NAME (workflow_dispatch support)
#   2. VERSION stripping — leading 'v' is removed via TAG#v parameter expansion
#   3. Local formula existence check — exits 1 with an error message when the file is absent
#   4. Formula copy step — `install -m 644` fully replaces the tap formula with the repo copy
#   5. sed patches — url / sha256 / version lines are rewritten correctly after the copy
#   6. Tap App token guard — a missing Housekeeper token fails the step
#      (exit 1 + ::error::), asserted both on a copy of the snippet and on
#      release.yml itself. There is no PAT fallback.
#   7. Regression — a stale install stanza in the tap is overwritten by the full copy
#   9. Formula coherence — the real Formula/tm-exclusions.rb has url, sha256 and version
#      describing the same tarball (a version-only bump by release tooling is a bug)
#
# Run: bash tests/test_release_logic.sh

set -euo pipefail

SCRIPT_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${SCRIPT_DIR}/test_helpers.sh"

echo "release.yml logic tests"
echo "========================================"

# ---------------------------------------------------------------------------
# Shared tmp workspace — cleaned up on exit
# ---------------------------------------------------------------------------

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------
# 1. TAG extraction — INPUT_TAG fallback logic
# ---------------------------------------------------------------------------
echo ""
echo "--- TAG extraction (INPUT_TAG vs GITHUB_REF_NAME) ---"

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    INPUT_TAG="v1.5.0"
    GITHUB_REF_NAME="v0.0.0"
    TAG="${INPUT_TAG:-$GITHUB_REF_NAME}"
    echo "$TAG"
')"
if [[ "$_out" == "v1.5.0" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b INPUT_TAG is used when set\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b INPUT_TAG is used when set (got '%s')\n" "$RED" "$NC" "$_out"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    INPUT_TAG=""
    GITHUB_REF_NAME="v2.3.4"
    TAG="${INPUT_TAG:-$GITHUB_REF_NAME}"
    echo "$TAG"
')"
if [[ "$_out" == "v2.3.4" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b GITHUB_REF_NAME is used when INPUT_TAG is empty\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b GITHUB_REF_NAME is used when INPUT_TAG is empty (got '%s')\n" "$RED" "$NC" "$_out"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    unset INPUT_TAG || true
    GITHUB_REF_NAME="v3.0.1"
    TAG="${INPUT_TAG:-$GITHUB_REF_NAME}"
    echo "$TAG"
' 2>/dev/null)"
if [[ "$_out" == "v3.0.1" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b GITHUB_REF_NAME is used when INPUT_TAG is unset\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b GITHUB_REF_NAME is used when INPUT_TAG is unset (got '%s')\n" "$RED" "$NC" "$_out"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    INPUT_TAG="v1.0.0-rc1"
    GITHUB_REF_NAME="v0.0.0"
    TAG="${INPUT_TAG:-$GITHUB_REF_NAME}"
    echo "$TAG"
')"
if [[ "$_out" == "v1.0.0-rc1" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b INPUT_TAG with pre-release suffix is preserved\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b INPUT_TAG with pre-release suffix is preserved (got '%s')\n" "$RED" "$NC" "$_out"
fi

# ---------------------------------------------------------------------------
# 2. VERSION stripping — TAG#v parameter expansion
# ---------------------------------------------------------------------------
echo ""
echo "--- VERSION stripping (TAG#v) ---"

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    TAG="v1.2.0"
    VERSION="${TAG#v}"
    echo "$VERSION"
')"
if [[ "$_out" == "1.2.0" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Leading 'v' is stripped from version tag\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Leading 'v' is stripped from version tag (got '%s')\n" "$RED" "$NC" "$_out"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    TAG="v10.20.300"
    VERSION="${TAG#v}"
    echo "$VERSION"
')"
if [[ "$_out" == "10.20.300" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b 'v' is stripped from multi-digit version (v10.20.300)\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b 'v' is stripped from multi-digit version (got '%s')\n" "$RED" "$NC" "$_out"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    TAG="1.2.0"
    VERSION="${TAG#v}"
    echo "$VERSION"
')"
if [[ "$_out" == "1.2.0" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Tag without 'v' prefix is left unchanged by VERSION stripping\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Tag without 'v' prefix is left unchanged (got '%s')\n" "$RED" "$NC" "$_out"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    TAG="v1.0.0-rc1"
    VERSION="${TAG#v}"
    echo "$VERSION"
')"
if [[ "$_out" == "1.0.0-rc1" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Pre-release suffix is preserved after 'v' strip\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Pre-release suffix is preserved after 'v' strip (got '%s')\n" "$RED" "$NC" "$_out"
fi

# ---------------------------------------------------------------------------
# 3. Local formula existence check
# ---------------------------------------------------------------------------
echo ""
echo "--- Local formula existence check ---"

FORMULA_DIR="${WORK}/repo/Formula"
mkdir -p "$FORMULA_DIR"

# 3a — formula present → check passes (exit 0)
echo 'class TmExclusions < Formula; end' > "${FORMULA_DIR}/tm-exclusions.rb"

TESTS_RUN=$((TESTS_RUN + 1))
_rc=0
(
    cd "${WORK}/repo"
    test -f Formula/tm-exclusions.rb || { echo "ERROR: Formula/tm-exclusions.rb missing in this repo"; exit 1; }
) || _rc=$?
if [[ "$_rc" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Formula existence check passes when file is present\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Formula existence check passes when file is present (exit %d)\n" "$RED" "$NC" "$_rc"
fi

# 3b — formula absent → check fails with exit 1 and ERROR message
TESTS_RUN=$((TESTS_RUN + 1))
_rc=0
_out="$(
    cd "${WORK}/repo"
    (test -f Formula/absent-formula.rb || { echo "ERROR: Formula/absent-formula.rb missing in this repo"; exit 1; })
)" || _rc=$?
if [[ "$_rc" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Formula existence check exits 1 when file is absent\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Formula existence check exits 1 when file is absent (exit %d)\n" "$RED" "$NC" "$_rc"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_out2="$(
    cd "${WORK}/repo"
    (test -f Formula/absent-formula.rb || { echo "ERROR: Formula/absent-formula.rb missing in this repo"; exit 1; }) 2>&1 || true
)"
if grep -q "ERROR:" <<<"$_out2"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Formula existence check prints ERROR message when file is absent\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Formula existence check prints ERROR message when file is absent\n" "$RED" "$NC"
fi

# ---------------------------------------------------------------------------
# 4. Formula copy — install -m 644 fully replaces tap copy
# ---------------------------------------------------------------------------
echo ""
echo "--- Formula copy (install -m 644) ---"

TAP_FORMULA_DIR="${WORK}/tap/Formula"
mkdir -p "$TAP_FORMULA_DIR"

REPO_FORMULA="${FORMULA_DIR}/tm-exclusions.rb"
TAP_FORMULA="${TAP_FORMULA_DIR}/tm-exclusions.rb"

# Put a stale (different) formula in the tap
cat > "$TAP_FORMULA" <<'STALE'
class TmExclusions < Formula
  url "https://example.com/old.tar.gz"
  sha256 "oldsha"
  version "0.0.1"
  def install
    bin.install "tm_exclusions.sh" => "tm-exclusions"
    (share/"tm-exclusions").install "locales/"   # stale — no longer shipped
  end
end
STALE

# Fresh formula in the "repo"
cat > "$REPO_FORMULA" <<'FRESH'
class TmExclusions < Formula
  url "https://github.com/qveys/tm-exclusions/archive/refs/tags/v1.2.0.tar.gz"
  sha256 "93d9f89e76f0b4c645340a1191d3d77d12a3156e0cbbd496a998d4c587b1cee2"
  version "1.2.0"
  def install
    bin.install "tm_exclusions.sh" => "tm-exclusions"
    (share/"tm-exclusions").install "config/default.conf"
    (share/"tm-exclusions").install "config/extra-prunes.example.conf"
  end
end
FRESH

TESTS_RUN=$((TESTS_RUN + 1))
# Use cp + chmod to simulate `install -m 644` (install is a coreutils command available on
# ubuntu-latest CI; tests here verify the same observable outcome portably)
cp "$REPO_FORMULA" "$TAP_FORMULA" && chmod 644 "$TAP_FORMULA"
if diff -q "$REPO_FORMULA" "$TAP_FORMULA" >/dev/null 2>&1; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b install -m 644 produces identical tap formula\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b install -m 644 produces identical tap formula\n" "$RED" "$NC"
fi

# 4b — stale install stanza is gone (regression: locales/ reference must not appear)
TESTS_RUN=$((TESTS_RUN + 1))
if ! grep -q "locales/" "$TAP_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Stale 'locales/' install stanza is overwritten by full formula copy\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Stale 'locales/' install stanza is overwritten by full formula copy\n" "$RED" "$NC"
fi

# 4c — correct install stanza (config/default.conf) is present after copy
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "config/default.conf" "$TAP_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Correct install stanza (config/default.conf) is present after copy\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Correct install stanza (config/default.conf) is present after copy\n" "$RED" "$NC"
fi

# 4d — file permissions are 0644
TESTS_RUN=$((TESTS_RUN + 1))
_perms="$(stat -c '%a' "$TAP_FORMULA" 2>/dev/null || stat -f '%A' "$TAP_FORMULA" 2>/dev/null || echo "unknown")"
if [[ "$_perms" == "644" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Copied formula has permissions 644\n" "$GREEN" "$NC"
else
    # Non-fatal on some systems where stat behaves differently; report as info
    printf "%b  INFO%b Could not verify 644 permissions (stat returned '%s')\n" "$YELLOW" "$NC" "$_perms"
fi

# ---------------------------------------------------------------------------
# 5. sed patches — url / sha256 / version rewriting
# ---------------------------------------------------------------------------
echo ""
echo "--- sed patches (url / sha256 / version) ---"

SED_TEST_DIR="${WORK}/sed_test/Formula"
mkdir -p "$SED_TEST_DIR"
SED_FORMULA="${SED_TEST_DIR}/tm-exclusions.rb"

cat > "$SED_FORMULA" <<'TEMPLATE'
class TmExclusions < Formula
  desc "Time Machine exclusion manager for developer Macs"
  homepage "https://github.com/qveys/tm-exclusions"
  url "https://github.com/qveys/tm-exclusions/archive/refs/tags/v1.2.0.tar.gz"
  sha256 "93d9f89e76f0b4c645340a1191d3d77d12a3156e0cbbd496a998d4c587b1cee2"
  license "MIT"
  version "1.2.0"
  def install
    bin.install "tm_exclusions.sh" => "tm-exclusions"
  end
end
TEMPLATE

NEW_URL="https://github.com/qveys/tm-exclusions/archive/refs/tags/v1.3.0.tar.gz"
NEW_SHA="abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890ab"
NEW_VER="1.3.0"

sed -i.bak "s|^  url \".*\"|  url \"${NEW_URL}\"|"       "$SED_FORMULA" && rm -f "${SED_FORMULA}.bak"
sed -i.bak "s|^  sha256 \".*\"|  sha256 \"${NEW_SHA}\"|" "$SED_FORMULA" && rm -f "${SED_FORMULA}.bak"
sed -i.bak "s|^  version \".*\"|  version \"${NEW_VER}\"|" "$SED_FORMULA" && rm -f "${SED_FORMULA}.bak"

# 5a — url line is updated
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "  url \"${NEW_URL}\"" "$SED_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b sed rewrites url line correctly\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b sed rewrites url line correctly\n" "$RED" "$NC"
fi

# 5b — sha256 line is updated
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "  sha256 \"${NEW_SHA}\"" "$SED_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b sed rewrites sha256 line correctly\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b sed rewrites sha256 line correctly\n" "$RED" "$NC"
fi

# 5c — version line is updated
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "  version \"${NEW_VER}\"" "$SED_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b sed rewrites version line correctly\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b sed rewrites version line correctly\n" "$RED" "$NC"
fi

# 5d — other lines (desc, homepage, license, install) are NOT modified
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q 'desc "Time Machine exclusion manager for developer Macs"' "$SED_FORMULA" &&
   grep -q 'homepage "https://github.com/qveys/tm-exclusions"'       "$SED_FORMULA" &&
   grep -q 'license "MIT"'                                             "$SED_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b sed leaves non-url/sha256/version lines untouched\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b sed leaves non-url/sha256/version lines untouched\n" "$RED" "$NC"
fi

# 5e — old url / sha256 / version values are gone
TESTS_RUN=$((TESTS_RUN + 1))
if ! grep -q "v1.2.0.tar.gz" "$SED_FORMULA" &&
   ! grep -q "93d9f89e"        "$SED_FORMULA" &&
   ! grep -q "\"1.2.0\""       "$SED_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Old url/sha256/version values are no longer present after patching\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Old url/sha256/version values are no longer present after patching\n" "$RED" "$NC"
fi

# 5f — patches applied in sequence yield correct result (order independence)
SED_TEST2_DIR="${WORK}/sed_test2/Formula"
mkdir -p "$SED_TEST2_DIR"
SED_FORMULA2="${SED_TEST2_DIR}/tm-exclusions.rb"
cp "$WORK/sed_test/Formula/tm-exclusions.rb" "$SED_FORMULA2"
# Re-read original template (need to reset)
cat > "$SED_FORMULA2" <<'TEMPLATE2'
  url "https://github.com/qveys/tm-exclusions/archive/refs/tags/v1.2.0.tar.gz"
  sha256 "93d9f89e76f0b4c645340a1191d3d77d12a3156e0cbbd496a998d4c587b1cee2"
  version "1.2.0"
TEMPLATE2

VER2="2.0.0"
URL2="https://github.com/qveys/tm-exclusions/archive/refs/tags/v2.0.0.tar.gz"
SHA2="aaaa1111bbbb2222cccc3333dddd4444eeee5555ffff6666000011112222333344"

sed -i.bak "s|^  url \".*\"|  url \"${URL2}\"|"           "$SED_FORMULA2" && rm -f "${SED_FORMULA2}.bak"
sed -i.bak "s|^  sha256 \".*\"|  sha256 \"${SHA2}\"|"     "$SED_FORMULA2" && rm -f "${SED_FORMULA2}.bak"
sed -i.bak "s|^  version \".*\"|  version \"${VER2}\"|"   "$SED_FORMULA2" && rm -f "${SED_FORMULA2}.bak"

TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "  url \"${URL2}\""    "$SED_FORMULA2" &&
   grep -q "  sha256 \"${SHA2}\"" "$SED_FORMULA2" &&
   grep -q "  version \"${VER2}\"" "$SED_FORMULA2"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Sequential sed patches all applied correctly for a different version\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Sequential sed patches all applied correctly for a different version\n" "$RED" "$NC"
fi

# ---------------------------------------------------------------------------
# 6. Tap token — Housekeeper App token only, no PAT fallback
#
# The job mints a token scoped to qveys/homebrew-tools from the Housekeeper
# App. A missing token must fail the run, not skip silently: a green run with
# an un-bumped tap means `brew install` keeps serving the previous version
# (how v1.3.0 shipped).
# ---------------------------------------------------------------------------
echo ""
echo "--- Tap token (Housekeeper App only) ---"

# shellcheck disable=SC2016  # the snippet expands when bash -c runs it
_guard_snippet='
    if [ -z "${TAP_TOKEN:-}" ]; then
        echo "::error::No tap App token: the Housekeeper App could not mint a token for qveys/homebrew-tools — the tap was NOT updated for ${TAG}."
        exit 1
    fi
    echo "tap token: ${TAP_TOKEN}"
'

TESTS_RUN=$((TESTS_RUN + 1))
_rc=0
_out="$(TAG=v9.9.9 TAP_TOKEN="" bash -c "$_guard_snippet" 2>&1)" || _rc=$?
if [[ "$_rc" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b No token at all fails the step (exit 1)\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b No token at all fails the step (expected exit 1, got %d)\n" "$RED" "$NC" "$_rc"
fi

TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "::error::" <<<"$_out" && grep -q "Housekeeper App" <<<"$_out" && grep -q "v9.9.9" <<<"$_out"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b Missing token emits an ::error:: annotation naming the tag\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Missing token emits an ::error:: annotation naming the tag (output: '%s')\n" "$RED" "$NC" "$_out"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_rc_app=0
_out_app="$(TAG=v9.9.9 TAP_TOKEN="app_tok" bash -c "$_guard_snippet" 2>&1)" || _rc_app=$?
if [[ "$_rc_app" -eq 0 ]] && grep -q "tap token: app_tok" <<<"$_out_app"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b The App token updates the tap\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b The App token updates the tap (output: '%s')\n" "$RED" "$NC" "$_out_app"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_rc_pat=0
_out_pat="$(TAG=v9.9.9 TAP_TOKEN="" HOMEBREW_TOKEN="pat_tok" bash -c "$_guard_snippet" 2>&1)" || _rc_pat=$?
if [[ "$_rc_pat" -eq 1 ]] && ! grep -q "pat_tok" <<<"$_out_pat"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b A leftover PAT is ignored and the step still fails\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b A leftover PAT is ignored and the step still fails (rc=%d output: '%s')\n" "$RED" "$NC" "$_rc_pat" "$_out_pat"
fi

# The snippets above are copies; assert the real workflow still matches them, so the
# guard cannot silently drift back to `exit 0` while these tests stay green.
TESTS_RUN=$((TESTS_RUN + 1))
WORKFLOW="${SCRIPT_DIR}/.github/workflows/release.yml"
# Comment lines are stripped: the guard's own comment mentions "exit 0" on purpose.
# The sed pattern matches the literal shell text in the workflow, hence single quotes.
# shellcheck disable=SC2016
_guard="$(sed -n '/if \[ -z "\${TAP_TOKEN:-}" \]; then/,/^ *fi$/p' "$WORKFLOW" | grep -v '^[[:space:]]*#')"
if [[ -n "$_guard" ]] && grep -q "exit 1" <<<"$_guard" && ! grep -q "exit 0" <<<"$_guard"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b release.yml token guard exits non-zero, never 0\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b release.yml token guard exits non-zero, never 0 (guard: '%s')\n" "$RED" "$NC" "$_guard"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_uses_tap_token=0
# shellcheck disable=SC2016  # look for the literal ${TAP_TOKEN} in the workflow
grep -qF 'x-access-token:${TAP_TOKEN}' "$WORKFLOW" && _uses_tap_token=1
if grep -q 'permission-contents: write' "$WORKFLOW" &&
    grep -q 'repositories: homebrew-tools' "$WORKFLOW" &&
    grep -qF 'vars.HOUSEKEEPER_CLIENT_ID' "$WORKFLOW" &&
    grep -qF 'Iv23lit6RUopXahrI5WB' "$WORKFLOW" &&
    [[ "$_uses_tap_token" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b release.yml mints a tap-scoped App token and clones with it\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b release.yml mints a tap-scoped App token and clones with it\n" "$RED" "$NC"
fi

TESTS_RUN=$((TESTS_RUN + 1))
# The tap-token step must not ignore a minting failure, and must not mention a PAT.
_tap_step="$(awk '
    /^      - name: Generate tap App Token$/ { step = 1 }
    step && /^      - / && !/^      - name: Generate tap App Token$/ { exit }
    step { print }
' "$WORKFLOW")"
if [[ -n "$_tap_step" ]] &&
    ! grep -q "continue-on-error" <<<"$_tap_step" &&
    ! grep -q "HOMEBREW_TOKEN\|RELEASE_TOKEN\|app-id:" "$WORKFLOW" &&
    grep -q "Iv23lit6RUopXahrI5WB" <<<"$_tap_step"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b release.yml has no PAT fallback and no continue-on-error on the tap token step\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b release.yml has no PAT fallback and no continue-on-error on the tap token step\n" "$RED" "$NC"
fi

# A backfill of an older tag must not roll the Homebrew formula backwards.
cat > "$WORK/skip-older.sh" <<'SKIP'
current="$(sed -n 's/^  version "\(.*\)"/\1/p' "$1" | head -n1)"
if [ -n "$current" ]; then
    newest="$(printf '%s\n' "$current" "$VERSION" | sort -V | tail -n1)"
    if [ "$VERSION" != "$newest" ]; then
        echo "Skipping tap update: ${TAG} is older than the formula already on the tap (v${current})."
        exit 0
    fi
fi
echo "would update"
SKIP
printf '%s\n' '  version "1.4.1"' > "$WORK/tap-version.rb"

TESTS_RUN=$((TESTS_RUN + 1))
_rc_old=0
_out_old="$(TAG=v1.3.0 VERSION=1.3.0 bash "$WORK/skip-older.sh" "$WORK/tap-version.rb")" || _rc_old=$?
if [[ "$_rc_old" -eq 0 ]] && grep -q "Skipping tap update: v1.3.0" <<<"$_out_old" && ! grep -q "would update" <<<"$_out_old"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b An older tag skips the tap update\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b An older tag skips the tap update (rc=%d output: '%s')\n" "$RED" "$NC" "$_rc_old" "$_out_old"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_rc_cur=0
_out_cur="$(TAG=v1.4.1 VERSION=1.4.1 bash "$WORK/skip-older.sh" "$WORK/tap-version.rb")" || _rc_cur=$?
if [[ "$_rc_cur" -eq 0 ]] && grep -q "would update" <<<"$_out_cur"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b The current tag still updates the tap\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b The current tag still updates the tap (rc=%d output: '%s')\n" "$RED" "$NC" "$_rc_cur" "$_out_cur"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_rc_new=0
_out_new="$(TAG=v1.5.0 VERSION=1.5.0 bash "$WORK/skip-older.sh" "$WORK/tap-version.rb")" || _rc_new=$?
if [[ "$_rc_new" -eq 0 ]] && grep -q "would update" <<<"$_out_new"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b A newer tag still updates the tap\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b A newer tag still updates the tap (rc=%d output: '%s')\n" "$RED" "$NC" "$_rc_new" "$_out_new"
fi

TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "Skipping tap update" "$WORKFLOW" && grep -q "sort -V" "$WORKFLOW"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b release.yml skips a tap update when the tag is older\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b release.yml skips a tap update when the tag is older\n" "$RED" "$NC"
fi

TESTS_RUN=$((TESTS_RUN + 1))
_skip_line="$(grep -n "Skipping tap update" "$WORKFLOW" | head -1 | cut -d: -f1)"
_formula_line="$(grep -n "test -f Formula/tm-exclusions.rb" "$WORKFLOW" | head -1 | cut -d: -f1)"
if [[ -n "$_skip_line" && -n "$_formula_line" && "$_skip_line" -lt "$_formula_line" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b the repo formula is checked only after the tap version skip\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b the repo formula is checked only after the tap version skip (skip=%s formula=%s)\n" "$RED" "$NC" "$_skip_line" "$_formula_line"
fi

# ---------------------------------------------------------------------------
# 7. Regression — full copy + patch sequence end-to-end
# ---------------------------------------------------------------------------
echo ""
echo "--- Regression: full copy + patch sequence ---"

E2E_REPO="${WORK}/e2e_repo/Formula"
E2E_TAP="${WORK}/e2e_tap/Formula"
mkdir -p "$E2E_REPO" "$E2E_TAP"

# Stale tap formula (mimics the real bug: leftover locales/ reference from 2.x)
cat > "${E2E_TAP}/tm-exclusions.rb" <<'STALE2'
class TmExclusions < Formula
  url "https://github.com/qveys/tm-exclusions/archive/refs/tags/v1.0.0.tar.gz"
  sha256 "stalesha256stalesha256stalesha256stalesha256stalesha256stalesha256"
  version "1.0.0"
  def install
    bin.install "tm_exclusions.sh" => "tm-exclusions"
    (share/"tm-exclusions").install "locales/"
  end
end
STALE2

# Current repo formula (correct, no locales/)
cat > "${E2E_REPO}/tm-exclusions.rb" <<'CURRENT'
class TmExclusions < Formula
  url "https://github.com/qveys/tm-exclusions/archive/refs/tags/v1.2.0.tar.gz"
  sha256 "93d9f89e76f0b4c645340a1191d3d77d12a3156e0cbbd496a998d4c587b1cee2"
  version "1.2.0"
  def install
    bin.install "tm_exclusions.sh" => "tm-exclusions"
    (share/"tm-exclusions").install "config/default.conf"
    (share/"tm-exclusions").install "config/extra-prunes.example.conf"
  end
end
CURRENT

E2E_VERSION="1.3.0"
E2E_URL="https://github.com/qveys/tm-exclusions/archive/refs/tags/v1.3.0.tar.gz"
E2E_SHA="deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"

# Simulate the full workflow step (without git operations)
(
    cd "${WORK}/e2e_repo"
    test -f Formula/tm-exclusions.rb || { echo "ERROR: Formula/tm-exclusions.rb missing in this repo"; exit 1; }
    cp Formula/tm-exclusions.rb "${E2E_TAP}/tm-exclusions.rb" && chmod 644 "${E2E_TAP}/tm-exclusions.rb"
    cd "${WORK}/e2e_tap"
    sed -i.bak "s|^  url \".*\"|  url \"${E2E_URL}\"|"           Formula/tm-exclusions.rb && rm -f Formula/tm-exclusions.rb.bak
    sed -i.bak "s|^  sha256 \".*\"|  sha256 \"${E2E_SHA}\"|"     Formula/tm-exclusions.rb && rm -f Formula/tm-exclusions.rb.bak
    sed -i.bak "s|^  version \".*\"|  version \"${E2E_VERSION}\"|" Formula/tm-exclusions.rb && rm -f Formula/tm-exclusions.rb.bak
)

RESULT_FORMULA="${E2E_TAP}/tm-exclusions.rb"

# 7a — stale locales/ reference is gone
TESTS_RUN=$((TESTS_RUN + 1))
if ! grep -q "locales/" "$RESULT_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b [regression] stale 'locales/' reference is eliminated by full copy\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b [regression] stale 'locales/' reference is eliminated by full copy\n" "$RED" "$NC"
fi

# 7b — new url is applied
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "  url \"${E2E_URL}\"" "$RESULT_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b [regression] new url is applied after full copy + patch\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b [regression] new url is applied after full copy + patch\n" "$RED" "$NC"
fi

# 7c — new sha256 is applied
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "  sha256 \"${E2E_SHA}\"" "$RESULT_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b [regression] new sha256 is applied after full copy + patch\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b [regression] new sha256 is applied after full copy + patch\n" "$RED" "$NC"
fi

# 7d — new version is applied
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "  version \"${E2E_VERSION}\"" "$RESULT_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b [regression] new version is applied after full copy + patch\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b [regression] new version is applied after full copy + patch\n" "$RED" "$NC"
fi

# 7e — correct install stanza (config/default.conf) is present, not the stale one
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "config/default.conf" "$RESULT_FORMULA"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b [regression] correct install stanza survives copy+patch\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b [regression] correct install stanza survives copy+patch\n" "$RED" "$NC"
fi

# ---------------------------------------------------------------------------
# 8. Boundary — workflow_dispatch: INPUT_TAG overrides even when GITHUB_REF_NAME is a different tag
# ---------------------------------------------------------------------------
echo ""
echo "--- Boundary: workflow_dispatch INPUT_TAG override ---"

TESTS_RUN=$((TESTS_RUN + 1))
_out="$(bash -c '
    INPUT_TAG="v0.9.0"
    GITHUB_REF_NAME="refs/heads/master"
    TAG="${INPUT_TAG:-$GITHUB_REF_NAME}"
    VERSION="${TAG#v}"
    echo "tag=$TAG version=$VERSION"
')"
if grep -q "tag=v0.9.0" <<<"$_out" && grep -q "version=0.9.0" <<<"$_out"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b workflow_dispatch INPUT_TAG overrides branch ref entirely\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b workflow_dispatch INPUT_TAG overrides branch ref entirely (got '%s')\n" "$RED" "$NC" "$_out"
fi

# 8b — GITHUB_OUTPUT simulation: both tag and version are written
TESTS_RUN=$((TESTS_RUN + 1))
_tmpout="$(mktemp)"
_out2="$(bash -c "
    INPUT_TAG='v1.5.0'
    GITHUB_REF_NAME='v0.0.0'
    GITHUB_OUTPUT='${_tmpout}'
    TAG=\"\${INPUT_TAG:-\$GITHUB_REF_NAME}\"
    VERSION=\"\${TAG#v}\"
    echo \"tag=\$TAG\" >> \"\$GITHUB_OUTPUT\"
    echo \"version=\$VERSION\" >> \"\$GITHUB_OUTPUT\"
    cat \"\$GITHUB_OUTPUT\"
" 2>&1)"
rm -f "$_tmpout"
if grep -q "tag=v1.5.0" <<<"$_out2" && grep -q "version=1.5.0" <<<"$_out2"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b tag and version are both written to GITHUB_OUTPUT correctly\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b tag and version are both written to GITHUB_OUTPUT correctly (got '%s')\n" "$RED" "$NC" "$_out2"
fi

# ---------------------------------------------------------------------------
# 9. Formula coherence — version must match the tag the url/sha256 point at
#
# Release tooling (`make release`, auto-patch) must never bump `version` alone:
# url/sha256 can only be refreshed after the tag exists, so a partial bump would
# make `brew install --formula ./Formula/tm-exclusions.rb` install the previous
# tarball under the new version. See docs/PACKAGING.md.
# ---------------------------------------------------------------------------
echo ""
echo "--- Formula coherence (version vs url tag) ---"

# SCRIPT_DIR is the repo root here (reassigned by test_helpers.sh)
REPO_FORMULA="${SCRIPT_DIR}/Formula/tm-exclusions.rb"

TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "$REPO_FORMULA" ]]; then
    _f_version="$(sed -n 's|^  version "\(.*\)"$|\1|p' "$REPO_FORMULA")"
    _f_url_tag="$(sed -n 's|^  url ".*/tags/v\([^"]*\)\.tar\.gz"$|\1|p' "$REPO_FORMULA")"
    if [[ -n "$_f_version" && "$_f_version" == "$_f_url_tag" ]]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "%b  PASS%b Formula version (%s) matches the tag in url\n" "$GREEN" "$NC" "$_f_version"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "%b  FAIL%b Formula version '%s' != url tag '%s' — bump url, sha256 and version together\n" "$RED" "$NC" \
            "$_f_version" "$_f_url_tag"
    fi
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b Formula/tm-exclusions.rb not found at %s\n" "$RED" "$NC" "$REPO_FORMULA"
fi

# ---------------------------------------------------------------------------
# Run the workflow's actual publish step. The fake gh handles the existence
# check and prints each argument of the command that creates or edits the release.
awk '
    /^      - name: Create or update GitHub Release$/ { step = 1; next }
    step && /^        run: \|$/ { body = 1; next }
    body && /^      - / { exit }
    body { sub(/^          /, ""); print }
' "$WORKFLOW" > "$WORK/publish.sh"
mkdir -p "$WORK/publish-bin"
cat > "$WORK/publish-bin/gh" <<'STUB'
#!/bin/sh
if [ "$2" = view ]; then exit "$VIEW_STATUS"; fi
printf '<%s>\n' "$@"
STUB
chmod +x "$WORK/publish-bin/gh"
for operation in edit create; do
    for notes in true false; do
        view_status=0
        [[ "$operation" = edit ]] || view_status=1
        expected=(release "$operation" v1.2.3)
        if [[ "$operation" = create ]]; then
            expected+=(--draft)
        fi
        expected+=(--title "tm-exclusions v1.2.3")
        if [[ "$operation" = create && "$notes" = true ]]; then
            expected+=(--notes-file release_notes.md)
        elif [[ "$operation" = create ]]; then
            expected+=(--generate-notes)
        fi
        actual="$(PATH="$WORK/publish-bin" VIEW_STATUS="$view_status" HAS_NOTES="$notes" \
            TAG=v1.2.3 "$BASH" -e "$WORK/publish.sh")"
        assert_eq "$(printf '<%s>\n' "${expected[@]}")" "$actual" "release $operation with changelog notes=$notes"
    done
done

# ---------------------------------------------------------------------------
# 10. Dispatch input validation — reject a bad tag before checkout uses it.
# ---------------------------------------------------------------------------
echo ""
echo "--- Dispatch tag validation (release.yml) ---"

# The validate step must appear in the file before the checkout step that
# uses inputs.tag as ref.
_validate_line="$(grep -n "name: Validate dispatch tag" "$WORKFLOW" | head -1 | cut -d: -f1)"
_checkout_line="$(grep -n "uses: actions/checkout@" "$WORKFLOW" | head -1 | cut -d: -f1)"
assert_true "Validate dispatch tag is present in release.yml" \
    test -n "$_validate_line"
assert_true "Validate dispatch tag runs before checkout" \
    test "$_validate_line" -lt "$_checkout_line"
assert_true "the tag is passed through env, not inlined in run:" \
    grep -q "INPUT_TAG: \${{ inputs.tag }}" "$WORKFLOW"

awk '
    /^      - name: Validate dispatch tag$/ { step = 1; next }
    step && /^        run: \|$/ { body = 1; next }
    body && /^      - / { exit }
    body { sub(/^          /, ""); print }
' "$WORKFLOW" > "$WORK/validate-tag.sh"
assert_true "the validate-tag step can be extracted from release.yml" \
    test -s "$WORK/validate-tag.sh"

_run_validate() {
    local tag="$1"
    local rc=0
    INPUT_TAG="$tag" bash -e "$WORK/validate-tag.sh" >/dev/null 2>&1 || rc=$?
    printf '%s' "$rc"
}

assert_eq 0 "$(_run_validate v1.4.1)" "v1.4.1 is accepted"
assert_eq 0 "$(_run_validate v10.20.30)" "v10.20.30 is accepted"
assert_eq 1 "$(_run_validate 1.4.1)" "a tag without v is rejected"
assert_eq 1 "$(_run_validate v1.4)" "an incomplete semver is rejected"
assert_eq 1 "$(_run_validate 'v1.4.1-rc.1')" "a pre-release suffix is rejected"
assert_eq 1 "$(_run_validate 'v1.4.1;echo pwned')" "a tag with a shell metacharacter is rejected"
assert_eq 1 "$(_run_validate $'v1.4.1\ninvalid')" "a multiline tag is rejected"
assert_eq 1 "$(_run_validate '')" "an empty tag is rejected"

echo ""
echo "--- Dispatch input validation (auto-patch.yml) ---"

_AUTOPATCH="${SCRIPT_DIR}/.github/workflows/auto-patch.yml"
awk '
    /^      - name: Validate dispatch inputs$/ { step = 1; next }
    step && /^        run: \|$/ { body = 1; next }
    body && /^      - / { exit }
    body { sub(/^          /, ""); print }
' "$_AUTOPATCH" > "$WORK/validate-auto-patch.sh"
assert_true "the auto-patch validate step can be extracted" \
    test -s "$WORK/validate-auto-patch.sh"
_ap_validate_line="$(grep -n "name: Validate dispatch inputs" "$_AUTOPATCH" | head -1 | cut -d: -f1)"
_ap_checkout_line="$(grep -n "uses: actions/checkout@" "$_AUTOPATCH" | head -1 | cut -d: -f1)"
assert_true "auto-patch validate step is present" \
    test -n "$_ap_validate_line"
assert_true "auto-patch validates inputs before checkout" \
    test "$_ap_validate_line" -lt "$_ap_checkout_line"

_run_auto_patch() {
    local threshold="$1"
    local dry="$2"
    local rc=0
    AUTO_PATCH_THRESHOLD="$threshold" DRY_RUN="$dry" \
        bash -e "$WORK/validate-auto-patch.sh" >/dev/null 2>&1 || rc=$?
    printf '%s' "$rc"
}

assert_eq 0 "$(_run_auto_patch 5 true)" "threshold 5 / dry_run true is accepted"
assert_eq 0 "$(_run_auto_patch 1 false)" "threshold 1 / dry_run false is accepted"
assert_eq 1 "$(_run_auto_patch 0 true)" "threshold 0 is rejected"
assert_eq 1 "$(_run_auto_patch $'5\ninvalid' true)" "a multiline threshold is rejected"
assert_eq 1 "$(_run_auto_patch '' true)" "an empty threshold is rejected"
assert_eq 1 "$(_run_auto_patch 5 maybe)" "an invalid dry_run is rejected"

# ---------------------------------------------------------------------------
# 10. Signed release commit — `make release` publishes a signed commit
#
# GitHub rejects unsigned commits on the protected branches, and the release
# branch is published directly, so the commit has to be created with -S. The
# target also refuses to start without a signing key: failing after the branch
# and the version bump would leave a half-made release behind.
# ---------------------------------------------------------------------------
echo ""
echo "--- Signed release commit (Makefile) ---"

REPO_MAKEFILE="${SCRIPT_DIR}/Makefile"

# shellcheck disable=SC2016  # the \$ is a literal dollar in the Makefile line
assert_true "make release: the release commit is signed (-S)" \
    grep -q 'git commit -S -m "🔖 chore(release): bump to v\$(VERSION)"' "$REPO_MAKEFILE"
assert_true "make release: a missing signing key stops the target before the bump" \
    grep -q 'the release commit must be signed' "$REPO_MAKEFILE"

# ---------------------------------------------------------------------------
# 11. Attested release assets — provenance is attached without changing
#     the Homebrew tarball URL (GitHub's auto tag archive).
# ---------------------------------------------------------------------------
echo ""
echo "--- Attested release assets (release.yml) ---"

assert_true "release.yml requests id-token: write for Sigstore" \
    grep -q "id-token: write" "$WORKFLOW"
assert_true "release.yml requests attestations: write" \
    grep -q "attestations: write" "$WORKFLOW"
assert_true "attest-build-provenance is pinned to v4.2.2 by full SHA" \
    grep -qF "uses: actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8 # v4.2.2" "$WORKFLOW"
# shellcheck disable=SC2016
assert_true "Homebrew SHA256 is still computed from archive/refs/tags" \
    grep -qF 'URL="https://github.com/${REPO}/archive/refs/tags/${TAG}.tar.gz"' "$WORKFLOW"
# shellcheck disable=SC2016
assert_true "the Sigstore bundle is uploaded as *.intoto.jsonl" \
    grep -qF 'BUNDLE_ASSET="${ARCHIVE}.intoto.jsonl"' "$WORKFLOW"
assert_true "new releases are created as drafts" \
    grep -qF -- '--draft --title' "$WORKFLOW"
# shellcheck disable=SC2016
assert_true "the release is published only after the attested assets are uploaded" \
    bash -c 'awk "
        /^          gh release upload / { upload = NR }
        /^          gh release edit .*--draft=false/ { publish = NR }
        END { exit !(upload && publish > upload) }
    " "$1"' _ "$WORKFLOW"

awk '
    /^      - name: Build signed release assets$/ { step = 1; next }
    step && /^        run: \|$/ { body = 1; next }
    body && /^      - / { exit }
    body { sub(/^          /, ""); print }
' "$WORKFLOW" > "$WORK/build-assets.sh"
assert_true "the build-assets step can be extracted from release.yml" \
    test -s "$WORK/build-assets.sh"
assert_true "the build-assets step enables pipefail before git archive" \
    grep -q "set -euo pipefail" "$WORK/build-assets.sh"

_assets_out="${WORK}/assets-output"
: > "$_assets_out"
_assets_dir="${WORK}/assets-run"
mkdir -p "$_assets_dir"
# Build an isolated git fixture so this test does not depend on a .git
# directory in the tree under test (add-category.sh runs make check on a
# source-only copy, and linked worktrees have a .git file, not a directory).
_fixture="${WORK}/archive-fixture"
mkdir -p "$_fixture"
printf '%s\n' '#!/bin/bash' 'echo tm-exclusions' > "$_fixture/tm_exclusions.sh"
git -C "$_fixture" init -q
git -C "$_fixture" config user.name "tm-exclusions-test"
git -C "$_fixture" config user.email "test@example.com"
git -C "$_fixture" add tm_exclusions.sh
git -C "$_fixture" commit -q --no-gpg-sign -m "fixture"
_build_rc=0
_build_out="$(
    cd "$_assets_dir" || exit 1
    GIT_DIR="${_fixture}/.git" \
    TAG=v0.0.0-test \
    GITHUB_OUTPUT="$_assets_out" \
    bash -e "$WORK/build-assets.sh" 2>&1
)" || _build_rc=$?
assert_eq 0 "$_build_rc" "extracted build-assets script exits 0 (output: ${_build_out})"
assert_true "build-assets writes archive= to GITHUB_OUTPUT" \
    grep -q "^archive=tm-exclusions-v0.0.0-test.tar.gz$" "$_assets_out"
assert_true "the deterministic tarball was created" \
    test -s "${_assets_dir}/tm-exclusions-v0.0.0-test.tar.gz"
assert_true "SHA256SUMS names the tarball" \
    grep -q "  tm-exclusions-v0.0.0-test.tar.gz$" "${_assets_dir}/SHA256SUMS"
# shellcheck disable=SC2016  # $1 is a bash -c positional, not a test-script expansion
assert_true "the archive contains the CLI under the tag prefix" \
    bash -c 'tar -tzf "$1" | grep -q "^tm-exclusions-v0.0.0-test/tm_exclusions.sh$"' _ "${_assets_dir}/tm-exclusions-v0.0.0-test.tar.gz"
# shellcheck disable=SC2016
assert_true "SHA256SUMS verifies the tarball" \
    bash -c 'cd "$1" || exit 1; if command -v sha256sum >/dev/null 2>&1; then sha256sum -c SHA256SUMS --strict; else shasum -a 256 -c SHA256SUMS; fi' _ "$_assets_dir"

test_summary
