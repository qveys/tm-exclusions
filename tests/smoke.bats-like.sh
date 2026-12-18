#!/usr/bin/env bash
# smoke.bats-like.sh — Smoke tests for tm-exclusions
# These tests validate CLI behavior without requiring real Time Machine mutation.
# Run: bash tests/smoke.bats-like.sh

set -euo pipefail

export LANG=C
export LC_ALL=C
# Avoid slow brew enumeration during report smoke (inventory is optional detail)
export TM_EXCLUSIONS_SKIP_INVENTORY=1
# Absolute catalog rules (e.g. /Library/Developer/CoreSimulator) would be
# measured with du on the real machine: minutes per report-only run. Sizes are
# not asserted here; the size-column block below unsets this to test du itself.
export TM_EXCLUSIONS_SKIP_DU=1

TEST_HOME="$(mktemp -d)"
trap '
    if [[ -n "${DU_HOME:-}" && -d "${DU_HOME}/restrictedparent/unreadable_subdir" ]]; then
        chmod 700 "${DU_HOME}/restrictedparent/unreadable_subdir"
    fi
    rm -rf "${TEST_HOME}"
' EXIT
export HOME="${TEST_HOME}"

# Never use the host Time Machine or Homebrew cache in smoke tests.
mkdir -p "$TEST_HOME/bin"
cat > "$TEST_HOME/bin/tmutil" <<'STUB'
#!/bin/sh
if [ "$1" = isexcluded ]; then printf '[Included] %s\n' "$2"; fi
exit 0
STUB
cat > "$TEST_HOME/bin/brew" <<'STUB'
#!/bin/sh
exit 0
STUB
cat > "$TEST_HOME/bin/sudo" <<'STUB'
#!/bin/sh
# No host privilege operations in tests.
case "$1" in
    -n|-v) exit 0 ;;
    tmutil) shift; exec tmutil "$@" ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$TEST_HOME/bin/"*
export PATH="$TEST_HOME/bin:$PATH"

SCRIPT_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${SCRIPT_DIR}/test_helpers.sh"

# Functions of the CLI (no `main` call) for the unit blocks below, written to a
# file in TEST_HOME (removed by the EXIT trap): `source <(...)` defines nothing
# under Bash 3.2 and would turn those blocks into silent false greens.
TM_FUNCS="${TEST_HOME}/tm_exclusions_functions.sh"
write_functions_file "$TM_FUNCS"

echo "tm-exclusions smoke tests"
echo "========================================"

# Keep the status and the output of a single invocation together. Scenarios
# with different flags, environment or fixtures still launch separate CLIs.
assert_success_output() {
    local file="$1" desc="$2" rc=0
    shift 2
    "$@" > "$file" 2>&1 || rc=$?
    assert_eq 0 "$rc" "$desc"
}

# ---- Help ----
echo ""
echo "--- Help output ---"

assert_success_output "$TEST_HOME/help" "--help exits 0" \
    bash "$TM_EXCLUSIONS" --help

assert_file_contains "$TEST_HOME/help" "Usage:" "--help shows usage line"

pushd -- "$ROOT/.." >/dev/null
RELATIVE_CLI="${ROOT##*/}/tm_exclusions.sh"

assert_success_output "$TEST_HOME/relative-help" "relative --help with CDPATH exits 0" \
    env CDPATH="$PWD" "$BASH" -- "$RELATIVE_CLI" --help

assert_file_contains "$TEST_HOME/relative-help" "Usage:" "relative --help with CDPATH shows usage"

assert_success_output "$TEST_HOME/relative-en-help" "relative --lang en --help with CDPATH exits 0" \
    env CDPATH="$PWD" "$BASH" -- "$RELATIVE_CLI" --lang en --help

assert_file_contains "$TEST_HOME/relative-en-help" "Usage:" "relative --lang en --help with CDPATH shows usage"

popd >/dev/null

assert_success_output "$TEST_HOME/short-help" "-h exits 0 (alias for --help)" \
    bash "$TM_EXCLUSIONS" -h

assert_file_contains "$TEST_HOME/short-help" "Usage:" "-h shows usage line"

assert_file_contains "$TEST_HOME/help" "dry-run" "--help mentions dry-run"

assert_file_contains "$TEST_HOME/help" "report-only" "--help mentions report-only"

assert_file_contains "$TEST_HOME/help" "uninstall" "--help mentions uninstall"

assert_file_contains "$TEST_HOME/help" "config" "--help mentions config management"

assert_file_contains "$TEST_HOME/help" "--force" "--help mentions --force"

assert_file_contains "$TEST_HOME/help" "--desktop-report" "--help mentions --desktop-report"
assert_file_contains "$TEST_HOME/help" "--inventory" "--help mentions --inventory"

# ---- Version ----
echo ""
echo "--- Version output ---"

EXPECTED_VERSION=$(sed -n 's/^readonly VERSION="\([^"]*\)"/\1/p' "$TM_EXCLUSIONS")

if [ -z "$EXPECTED_VERSION" ]; then
    echo "FAIL: could not extract VERSION from $TM_EXCLUSIONS — refusing to assert against empty string" >&2
    exit 1
fi

assert_success_output "$TEST_HOME/version" "--version exits 0" \
    bash "$TM_EXCLUSIONS" --version

assert_file_contains "$TEST_HOME/version" "tm-exclusions" "--version shows program name"

assert_file_contains "$TEST_HOME/version" "$EXPECTED_VERSION" "--version shows version number"

# ---- Makefile version target (#43) ----
echo ""
echo "--- Makefile version target ---"

assert_exit_code 0 \
    "make version exits 0" \
    make -C "$SCRIPT_DIR" --no-print-directory version

TESTS_RUN=$((TESTS_RUN + 1))
MAKE_VERSION_OUT="$(make -C "$SCRIPT_DIR" --no-print-directory version 2>&1)"
if [ "$MAKE_VERSION_OUT" = "$EXPECTED_VERSION" ]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b make version prints only the version string\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b make version output was %s (expected %s)\n' "$RED" "$NC" "$MAKE_VERSION_OUT" "$EXPECTED_VERSION"
fi

assert_output_contains "version" \
    "make help lists version target" \
    make -C "$SCRIPT_DIR" --no-print-directory help

# ---- Invalid arguments ----
echo ""
echo "--- Invalid argument handling ---"

assert_exit_code 1 \
    "unknown flag exits 1" \
    bash "$TM_EXCLUSIONS" --nonexistent-flag

assert_output_contains "Unknown argument" \
    "unknown flag shows error message" \
    bash "$TM_EXCLUSIONS" --nonexistent-flag

# ---- Dry-run mode ----
echo ""
echo "--- Dry-run mode ---"

assert_success_output "$TEST_HOME/dry-run" "--dry-run exits 0" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run

assert_file_contains "$TEST_HOME/dry-run" "dry-run" "--dry-run output mentions dry-run in report"

# ---- Report-only mode ----
echo ""
echo "--- Report-only mode ---"

assert_success_output "$TEST_HOME/report-only" "--report-only exits 0" \
    bash "$TM_EXCLUSIONS" --verbose --report-only

assert_file_contains "$TEST_HOME/report-only" "Report" "--report-only generates a report"

assert_file_contains "$TEST_HOME/report-only" "Host:" "--report-only report includes host header"

assert_file_contains "$TEST_HOME/report-only" "Inventory" "--report-only report includes inventory section"

assert_file_contains "$TEST_HOME/report-only" "Paths not yet excluded" "--report-only summary labels NEED paths correctly"

# ---- Report env (TM_EXCLUSIONS_REPORT*) ----
echo ""
echo "--- TM_EXCLUSIONS_REPORT ---"

REPORT_OUT="${TEST_HOME}/tm_exclusions_ci_report.txt"
rm -f "${REPORT_OUT}"
assert_exit_code 0 \
    "TM_EXCLUSIONS_REPORT dry-run writes file" \
    env TM_EXCLUSIONS_REPORT="${REPORT_OUT}" bash "$TM_EXCLUSIONS" --verbose --dry-run

if [[ ! -f "${REPORT_OUT}" ]]; then
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b TM_EXCLUSIONS_REPORT file missing\n' "$RED" "$NC"
else
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b TM_EXCLUSIONS_REPORT file created\n' "$GREEN" "$NC"
fi

assert_output_contains "Host:" \
    "TM_EXCLUSIONS_REPORT file contains report header" \
    cat "${REPORT_OUT}"

assert_output_contains "TM_EXCLUSIONS_SKIP_DU=1" \
    "TM_EXCLUSIONS_SKIP_DU=1 skips du section in report output" \
    env TM_EXCLUSIONS_SKIP_DU=1 bash "$TM_EXCLUSIONS" --verbose --dry-run

mkdir -p "${TEST_HOME}/Desktop"
DESK_COPY="${TEST_HOME}/Desktop/tm-exclusions_last_report.txt"
rm -f "${DESK_COPY}"
assert_exit_code 0 \
    "TM_EXCLUSIONS_REPORT_DESKTOP=1 writes Desktop copy" \
    env TM_EXCLUSIONS_REPORT_DESKTOP=1 bash "$TM_EXCLUSIONS" --verbose --dry-run

if [[ ! -f "${DESK_COPY}" ]]; then
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b Desktop report copy missing\n' "$RED" "$NC"
else
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b Desktop report copy created\n' "$GREEN" "$NC"
fi

# --desktop-report flag (equivalent to TM_EXCLUSIONS_REPORT_DESKTOP=1)
rm -f "${DESK_COPY}"
assert_exit_code 0 \
    "--desktop-report exits 0" \
    bash "$TM_EXCLUSIONS" --desktop-report --dry-run

if [[ ! -f "${DESK_COPY}" ]]; then
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b --desktop-report: Desktop copy missing\n' "$RED" "$NC"
else
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b --desktop-report: Desktop copy created\n' "$GREEN" "$NC"
fi

# Default-OFF: without --desktop-report and without the env var, no Desktop copy
rm -f "${DESK_COPY}"
assert_exit_code 0 \
    "default run (no flag, no env var) exits 0" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run

if [[ -f "${DESK_COPY}" ]]; then
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default run: Desktop copy should NOT exist\n' "$RED" "$NC"
else
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default run: no Desktop copy (default OFF)\n' "$GREEN" "$NC"
fi

# ---- Report files are private: mode 0600 (#149) ----
echo ""
echo "--- Report file mode 0600 ---"

# Octal permission bits: GNU stat first, BSD stat (macOS) otherwise.
file_mode() {
    # GNU first: on Linux `stat -f` succeeds with filesystem status, not the
    # file mode. BSD stat has no -c and falls through to -f.
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || echo "unknown"
}

MODE_HOME="$(mktemp -d "${TEST_HOME}/mode_home.XXXXXX")"
MODE_DEFAULT_REPORT="${MODE_HOME}/.config/tm_exclusions/last_report.txt"
MODE_ENV_REPORT="${MODE_HOME}/env_report.txt"
MODE_DESK="${MODE_HOME}/Desktop/tm-exclusions_last_report.txt"

# Default path, new file (run under a permissive umask so 0600 comes from the tool).
(umask 022; env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${MODE_HOME}" \
    bash "$TM_EXCLUSIONS" --dry-run >/dev/null 2>&1) || true
assert_eq "600" "$(file_mode "${MODE_DEFAULT_REPORT}")" "default report file is created with mode 0600"

# Default path, pre-existing 0644 file is tightened on rewrite.
chmod 644 "${MODE_DEFAULT_REPORT}"
(umask 022; env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${MODE_HOME}" \
    bash "$TM_EXCLUSIONS" --dry-run >/dev/null 2>&1) || true
assert_eq "600" "$(file_mode "${MODE_DEFAULT_REPORT}")" "pre-existing 0644 report is rewritten with mode 0600"
assert_file_contains "${MODE_DEFAULT_REPORT}" "Host:" "rewritten 0600 report still holds the report"

# Default path, read-only 0444 file owned by the user: the report path belongs
# to the tool, so the file is made writable (0600) and rewritten.
: > "${MODE_DEFAULT_REPORT}"
chmod 444 "${MODE_DEFAULT_REPORT}"
(umask 022; env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${MODE_HOME}" \
    bash "$TM_EXCLUSIONS" --dry-run >/dev/null 2>&1) || true
assert_eq "600" "$(file_mode "${MODE_DEFAULT_REPORT}")" "pre-existing 0444 report is rewritten with mode 0600"
assert_file_contains "${MODE_DEFAULT_REPORT}" "Host:" "read-only report is replaced by the new report"

# TM_EXCLUSIONS_REPORT, new file.
(umask 022; env -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${MODE_HOME}" TM_EXCLUSIONS_REPORT="${MODE_ENV_REPORT}" \
    bash "$TM_EXCLUSIONS" --dry-run >/dev/null 2>&1) || true
assert_eq "600" "$(file_mode "${MODE_ENV_REPORT}")" "TM_EXCLUSIONS_REPORT file is created with mode 0600"

# --desktop-report: new copy, then a pre-existing 0644 copy.
(umask 022; env -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${MODE_HOME}" TM_EXCLUSIONS_REPORT="${MODE_ENV_REPORT}" \
    bash "$TM_EXCLUSIONS" --desktop-report --dry-run >/dev/null 2>&1) || true
assert_eq "600" "$(file_mode "${MODE_DESK}")" "--desktop-report copy is created with mode 0600"
chmod 644 "${MODE_DESK}"
(umask 022; env -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${MODE_HOME}" TM_EXCLUSIONS_REPORT="${MODE_ENV_REPORT}" \
    bash "$TM_EXCLUSIONS" --desktop-report --dry-run >/dev/null 2>&1) || true
assert_eq "600" "$(file_mode "${MODE_DESK}")" "pre-existing 0644 Desktop copy is rewritten with mode 0600"

# chmod stub: logs every call and fails for paths containing "chmod_fail".
MODE_BIN="${MODE_HOME}/chmod-bin"
MODE_CHMOD_LOG="${MODE_HOME}/chmod.log"
mkdir -p "${MODE_BIN}"
REAL_CHMOD="$(command -v chmod)"
cat > "${MODE_BIN}/chmod" <<STUB
#!/bin/bash
printf '%s\\n' "\$*" >> "${MODE_CHMOD_LOG}"
case "\$*" in *chmod_fail*) exit 1 ;; esac
exec "${REAL_CHMOD}" "\$@"
STUB
"${REAL_CHMOD}" +x "${MODE_BIN}/chmod"

# A non-regular target (/dev/null) is written as before: saved, no chmod.
# The compact console report has no "Summary by rule" section; the full
# report (dumped only when the save fails) has one.
: > "${MODE_CHMOD_LOG}"
MODE_DEVNULL_OUT="${MODE_HOME}/devnull.out"
env -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${MODE_HOME}" PATH="${MODE_BIN}:${PATH}" \
    TM_EXCLUSIONS_REPORT=/dev/null bash "$TM_EXCLUSIONS" --lang en --dry-run > "${MODE_DEVNULL_OUT}" 2>&1 || true
assert_file_contains "${MODE_DEVNULL_OUT}" "Report saved to: /dev/null" "TM_EXCLUSIONS_REPORT=/dev/null is reported as saved"
assert_true "TM_EXCLUSIONS_REPORT=/dev/null does not warn about the save" \
    not grep -qF "Could not save report" "${MODE_DEVNULL_OUT}"
assert_true "TM_EXCLUSIONS_REPORT=/dev/null does not dump the report on stdout" \
    not grep -qF "=== Summary by rule ===" "${MODE_DEVNULL_OUT}"
assert_true "TM_EXCLUSIONS_REPORT=/dev/null: no chmod on /dev/null" \
    not grep -qF "/dev/null" "${MODE_CHMOD_LOG}"

# An existing report whose chmod fails keeps its content and is reported.
MODE_FAIL_REPORT="${MODE_HOME}/chmod_fail_report.txt"
printf 'OLD REPORT\n' > "${MODE_FAIL_REPORT}"
MODE_FAIL_OUT="${MODE_HOME}/chmod_fail.out"
env -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${MODE_HOME}" PATH="${MODE_BIN}:${PATH}" \
    TM_EXCLUSIONS_REPORT="${MODE_FAIL_REPORT}" bash "$TM_EXCLUSIONS" --lang en --dry-run > "${MODE_FAIL_OUT}" 2>&1 || true
assert_eq "OLD REPORT" "$(cat "${MODE_FAIL_REPORT}")" "report whose chmod fails keeps its previous content"
assert_file_contains "${MODE_FAIL_OUT}" "Could not save report to: ${MODE_FAIL_REPORT}" "report whose chmod fails is reported as not saved"

# ---- Homebrew inventory: casks and formulae listed by name (#48) ----
echo ""
echo "--- Homebrew inventory (#48) ---"

# Fake brew with known casks/formulae, shadowing the empty stub via PATH order.
BREW_BIN="${TEST_HOME}/brew-bin"
mkdir -p "${BREW_BIN}"
# Homebrew integration enables the whole inventory. Redirect only the system
# applications root so the real grouped du measures small fixture bundles.
mkdir -p "$TEST_HOME/test-system-apps/System.app" "$TEST_HOME/Applications/Smoke.app"
cat > "$BREW_BIN/find" <<'STUB'
#!/bin/sh
case "$1" in
    /Applications|/Applications/)
        shift; exec /usr/bin/find "$HOME/test-system-apps/" "$@" ;;
    -L)
        case "$2" in /Applications|/Applications/)
            shift 2; exec /usr/bin/find -L "$HOME/test-system-apps/" "$@" ;;
        esac ;;
esac
exec /usr/bin/find "$@"
STUB
cat > "${BREW_BIN}/tmutil" <<'STUB'
#!/bin/sh
if [ "$1" = isexcluded ]; then printf '[Included] %s\n' "$2"; fi
exit 0
STUB
cat > "${BREW_BIN}/brew" <<'STUB'
#!/bin/sh
case "$1" in
    --cache) exit 0 ;;
    list)
        case "$2" in
            --cask)
                printf '%s\n' firefox visual-studio-code docker-desktop iterm2 \
                    raycast google-chrome spotify slack zoom
                ;;
            --formula)
                printf '%s\n' git ripgrep jq fzf \
                    a-deliberately-long-formula-name-for-wrap-testing wget tree
                ;;
        esac
        ;;
esac
exit 0
STUB
chmod +x "${BREW_BIN}/"*

BREW_REPORT="${TEST_HOME}/brew-inventory-report.txt"
rm -f "${BREW_REPORT}"
BREW_ENV=(env -u TM_EXCLUSIONS_SKIP_INVENTORY TM_EXCLUSIONS_SKIP_DU=1 PATH="${BREW_BIN}:${PATH}" TM_EXCLUSIONS_REPORT="${BREW_REPORT}")

# Output goes to a file, not $(...): the sudo keepalive's orphaned sleep would
# otherwise hold the capture pipe open for up to 55 s per run.
BREW_OUT="${TEST_HOME}/brew-out.txt"
BREW_RC=0
"${BREW_ENV[@]}" bash "$TM_EXCLUSIONS" --inventory --verbose --dry-run > "${BREW_OUT}" 2>&1 || BREW_RC=$?
assert_eq 0 "${BREW_RC}" "brew present: --verbose --dry-run exits 0 with inventory enabled"
assert_file_contains "${BREW_OUT}" "Homebrew casks (9):" \
    "brew present: casks listed with their count"
assert_file_contains "${BREW_OUT}" "Homebrew formulas (7):" \
    "brew present: formulae listed with their count"
assert_file_contains "${BREW_OUT}" "a-deliberately-long-formula-name-for-wrap-testing" \
    "brew present: formula names appear in output, not just counts"
assert_file_contains "${BREW_OUT}" "firefox, visual-studio-code" \
    "brew present: cask names are wrapped on comma-separated lines"

assert_file_contains "$BREW_REPORT" "$TEST_HOME/Applications/Smoke.app" \
    "brew present: the same report includes the fixture application"
assert_file_contains "${BREW_REPORT}" "Homebrew casks (9):" \
    "brew present: saved report contains the cask list header"
assert_file_contains "${BREW_REPORT}" "firefox" \
    "brew present: saved report lists cask names"
assert_file_contains "${BREW_REPORT}" "ripgrep" \
    "brew present: saved report lists formula names"

TESTS_RUN=$((TESTS_RUN + 1))
if grep -qE ',$' "${BREW_REPORT}"; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b wrapped inventory lines must not end with a trailing comma\n' "$RED" "$NC"
    grep -nE ',$' "${BREW_REPORT}" >&2
else
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b no trailing comma on wrapped inventory lines\n' "$GREEN" "$NC"
fi

# brew absent from PATH: friendly notice, no list, exit unchanged.
NOBREW_BIN="${TEST_HOME}/nobrew-bin"
mkdir -p "${NOBREW_BIN}"
ln -s "$BREW_BIN/find" "$NOBREW_BIN/find"
cat > "${NOBREW_BIN}/tmutil" <<'STUB'
#!/bin/sh
if [ "$1" = isexcluded ]; then printf '[Included] %s\n' "$2"; fi
exit 0
STUB
cat > "${NOBREW_BIN}/sudo" <<'STUB'
#!/bin/sh
# No host privilege operations in tests.
case "$1" in
    -n|-v) exit 0 ;;
    tmutil) shift; exec tmutil "$@" ;;
    *) exit 1 ;;
esac
STUB
chmod +x "${NOBREW_BIN}/"*

# Output goes to a file, not $(...): the sudo keepalive's orphaned sleep would
# otherwise hold the capture pipe open for up to 55 s per run.
NOBREW_OUT="${TEST_HOME}/nobrew-out.txt"
NOBREW_RC=0
env -u TM_EXCLUSIONS_SKIP_INVENTORY TM_EXCLUSIONS_SKIP_DU=1 HOME="${TEST_HOME}" PATH="${TEST_SHIM_DIR}:${NOBREW_BIN}:/usr/bin:/bin" \
    bash "$TM_EXCLUSIONS" --inventory --verbose --dry-run > "${NOBREW_OUT}" 2>&1 || NOBREW_RC=$?
assert_eq 0 "${NOBREW_RC}" "brew absent: --verbose --dry-run exits 0"
assert_file_contains "${NOBREW_OUT}" "brew not found in PATH" \
    "brew absent: friendly notice is shown"
assert_file_lacks_regex "${NOBREW_OUT}" "Homebrew casks \(" \
    "brew absent: no cask list is produced"

# TM_EXCLUSIONS_SKIP_INVENTORY=1 still wins when brew is present.
SKIPINV_OUT="${TEST_HOME}/skipinv-out.txt"
env TM_EXCLUSIONS_SKIP_DU=1 PATH="${BREW_BIN}:${PATH}" \
    bash "$TM_EXCLUSIONS" --inventory --verbose --dry-run > "${SKIPINV_OUT}" 2>&1 || true
assert_file_contains "${SKIPINV_OUT}" "(skipped: TM_EXCLUSIONS_SKIP_INVENTORY=1)" \
    "skip flag: inventory skipped even with brew present"
assert_file_lacks_regex "${SKIPINV_OUT}" "Homebrew casks \(" \
    "skip flag: no cask list when inventory is skipped"

# The inventory is opt-in (#152): without --inventory, brew is never listed.
DEFINV_OUT="${TEST_HOME}/definv-out.txt"
DEFINV_REPORT="${TEST_HOME}/definv-report.txt"
env -u TM_EXCLUSIONS_SKIP_INVENTORY TM_EXCLUSIONS_SKIP_DU=1 PATH="${BREW_BIN}:${PATH}" TM_EXCLUSIONS_REPORT="${DEFINV_REPORT}" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run > "${DEFINV_OUT}" 2>&1 || true
assert_file_lacks_regex "${DEFINV_OUT}" "Homebrew casks \(|Homebrew formulas \(" \
    "default run: no Homebrew lists on stdout"
assert_file_lacks_regex "${DEFINV_REPORT}" "Homebrew casks \(|Homebrew formulas \(|brew not found" \
    "default run: no Homebrew lists in the saved report"
assert_file_contains "${DEFINV_REPORT}" "(not collected: add --inventory or setting|inventory|true to include it)" \
    "default run: the report says how to get the inventory"

# Unit: the wrapper never splits a name nor leaves a trailing comma.
# shellcheck disable=SC2016
assert_exit_code 0 "wrap_name_list wraps to width without trailing commas or split names" \
    bash -c '
set -euo pipefail
source "$1"
declare -F wrap_name_list >/dev/null
names="$(for ((i = 1; i <= 25; i++)); do printf "package-name-%s\n" "$i"; done)"
printf -v names "%s\n%s" "$names" "an-extremely-long-package-name-that-exceeds-the-wrap-width-on-purpose"
out="$(printf "%s\n" "$names" | wrap_name_list 40)"
[[ "$(printf "%s\n" "$out" | wc -l | tr -d " ")" -gt 1 ]]
while IFS= read -r line; do
    [[ "$line" != *, ]]
    if [[ "${#line}" -gt 40 ]]; then
        [[ "$line" = "an-extremely-long-package-name-that-exceeds-the-wrap-width-on-purpose" ]]
    fi
done <<< "$out"
for ((i = 1; i <= 25; i++)); do
    [[ "$out" == *"package-name-$i"* ]]
done
[[ "$out" == *"an-extremely-long-package-name-that-exceeds-the-wrap-width-on-purpose"* ]]
' _ "$TM_FUNCS"

# Unit: the 2-space indent counts toward the block width, and report_columns
# only queries the terminal when the caller pre-evaluated [[ -t 1 ]] = 1.
# shellcheck disable=SC2016
assert_exit_code 0 "brew_list_block keeps indented lines within the width; report_columns honors the tty flag" \
    bash -c '
set -euo pipefail
source "$1"
declare -F brew_list_block report_columns >/dev/null
brew() {
    case "$2" in
        --cask) printf "%s\n" "aaaaaaaaa" "bbbbbbbbbbbbbbbbbb" ;;
    esac
    return 0
}
out="$(brew_list_block --cask "Homebrew casks" 30)"
[[ "$(printf "%s\n" "$out" | head -n 1)" = "Homebrew casks (2):" ]]
# 9 + 2 + 18 = 29 unindented: with the old wrap (width 30) the indented line is
# 31 > 30 and this test must FAIL; with wrap width-2 it splits into 2 lines
# whose indented lengths are <= 30.
while IFS= read -r line; do
    [[ "${#line}" -le 30 ]]
    [[ "$line" != *, ]]
done <<< "$out"
[[ "$(report_columns)" = "80" ]]
[[ "$(report_columns 0)" = "80" ]]
tput() { printf "57\n"; }
[[ "$(report_columns 1)" = "57" ]]
tput() { printf "10\n"; }
[[ "$(report_columns 1)" = "80" ]]
' _ "$TM_FUNCS"

# Unit: interactive runs print the inventory body under a localized header.
# shellcheck disable=SC2016
assert_exit_code 0 "ui_print_inventory shows the inventory body inline" \
    bash -c '
set -euo pipefail
source "$1"
declare -F ui_print_inventory >/dev/null
source "$2/locales/en.sh"
declare_i18n_en
UI=1
UI_CYAN=""; UI_RESET=""; UI_DIM=""
inv="$(printf "=== Inventory (informational) ===\nHomebrew casks (2):\n  firefox, iterm2")"
ui_print_inventory "$inv" > "$3/inv-ui"
grep -q "Inventory" "$3/inv-ui"
grep -q "  Homebrew casks (2):" "$3/inv-ui"
grep -q "  firefox, iterm2" "$3/inv-ui"
if grep -q "^=== Inventory" "$3/inv-ui"; then exit 1; fi
source "$2/locales/fr.sh"
declare_i18n_fr
ui_print_inventory "$inv" > "$3/inv-ui-fr"
grep -q "Inventaire" "$3/inv-ui-fr"
' _ "$TM_FUNCS" "$SCRIPT_DIR" "$TEST_HOME"

# ---- Quiet mode ----
echo ""
echo "--- Quiet mode ---"

assert_exit_code 0 \
    "--quiet --dry-run exits 0" \
    bash "$TM_EXCLUSIONS" --quiet --dry-run

# ---- Language selection ----
echo ""
echo "--- Language selection ---"

assert_output_contains "Utilisation" \
    "--lang fr shows French help" \
    bash "$TM_EXCLUSIONS" --lang fr --help

assert_output_contains "Utilisation" \
    "--lang=fr shows French help" \
    bash "$TM_EXCLUSIONS" --lang=fr --help

assert_exit_code 1 \
    "--lang= rejects an empty language" \
    bash "$TM_EXCLUSIONS" --lang= --help

assert_output_contains "Usage:" \
    "--lang en shows English help" \
    bash "$TM_EXCLUSIONS" --lang en --help

assert_output_contains "Utilisation" \
    "LC_MESSAGES=fr_FR.UTF-8 shows French help (detect_language)" \
    env LC_ALL= LC_MESSAGES=fr_FR.UTF-8 LANG=C bash "$TM_EXCLUSIONS" --help

assert_exit_code 1 \
    "--lang rejects unsupported values" \
    bash "$TM_EXCLUSIONS" --lang de --help

assert_output_contains "Unsupported language" \
    "--lang de reports unsupported language, not missing locale files" \
    bash "$TM_EXCLUSIONS" --lang de --help

assert_output_not_contains "locale files not found" \
    "--lang de does not look like a broken locale install" \
    bash "$TM_EXCLUSIONS" --lang de --help

assert_output_contains "Unsupported language" \
    "--lang with path-like value reports unsupported language" \
    bash "$TM_EXCLUSIONS" --lang '../en' --help

assert_output_not_contains "locale files not found" \
    "--lang with path-like value does not look like a broken locale install" \
    bash "$TM_EXCLUSIONS" --lang '../en' --help

# ---- Config init ----
echo ""
echo "--- Config management ---"

assert_exit_code 0 \
    "--init exits 0" \
    bash "$TM_EXCLUSIONS" --init

assert_exit_code 0 \
    "--init is idempotent" \
    bash "$TM_EXCLUSIONS" --init

assert_exit_code 0 \
    "--list exits 0 after init" \
    bash "$TM_EXCLUSIONS" --list

# Test --add
assert_exit_code 0 \
    "--add path works" \
    bash "$TM_EXCLUSIONS" --add path "/tmp/test" "test reason"

assert_output_contains "/tmp/test" \
    "--list shows added rule" \
    bash "$TM_EXCLUSIONS" --list

ADD_HOME="$(mktemp -d "$TEST_HOME/add.XXXXXX")"
ADD_CONF="$ADD_HOME/.config/tm_exclusions/custom.conf"
mkdir -p "$(dirname "$ADD_CONF")"
ADD_TARGET='/tmp/cache [x]*?'
printf '#@Caches\n#path|%s|Commented out\n' "$ADD_TARGET" > "$ADD_CONF"
cp "$ADD_CONF" "$ADD_HOME/expected.conf"

for add_type in path prune keep pattern; do
    add_target="$ADD_TARGET"
    if [[ "$add_type" = pattern ]]; then
        add_target='cache [x]*?'
    fi
    assert_exit_code 0 "--add appends a distinct $add_type rule" \
        env HOME="$ADD_HOME" bash "$TM_EXCLUSIONS" --add "$add_type" "$add_target" 'original | reason'
    printf '%s|%s|original | reason\n' "$add_type" "$add_target" >> "$ADD_HOME/expected.conf"
    assert_exit_code 0 "--add retains the comment and appends exactly one $add_type row" \
        cmp -s "$ADD_HOME/expected.conf" "$ADD_CONF"

    assert_success_output "$ADD_HOME/output" "duplicate --add $add_type succeeds" \
        env HOME="$ADD_HOME" bash "$TM_EXCLUSIONS" --lang en --add "$add_type" "$add_target" 'different reason'
    assert_file_contains "$ADD_HOME/output" 'Rule already present in custom config:' \
        "duplicate --add $add_type reports the existing rule"
    assert_exit_code 0 "duplicate --add $add_type preserves the config bytes" \
        cmp -s "$ADD_HOME/expected.conf" "$ADD_CONF"
done

printf '#@Caches\npattern|cache abc|original | reason\npattern|cache [x]*?|original | reason' > "$ADD_CONF"
cp "$ADD_CONF" "$ADD_HOME/expected.conf"
assert_success_output "$ADD_HOME/output" "duplicate --add succeeds without a final newline" \
    env HOME="$ADD_HOME" bash "$TM_EXCLUSIONS" --lang fr --add pattern 'cache [x]*?' 'different reason'
assert_file_contains "$ADD_HOME/output" 'Règle déjà présente dans la configuration' \
    "duplicate --add reports the existing rule in French"
assert_exit_code 0 "duplicate --add preserves an unterminated config byte for byte" \
    cmp -s "$ADD_HOME/expected.conf" "$ADD_CONF"

assert_exit_code 0 "--add treats glob characters literally when appending a distinct rule" \
    env HOME="$ADD_HOME" bash "$TM_EXCLUSIONS" --add pattern 'cache [ab]*?' 'distinct reason'
printf '\npattern|cache [ab]*?|distinct reason\n' >> "$ADD_HOME/expected.conf"
assert_exit_code 0 "--add preserves the old row and separates the distinct new row" \
    cmp -s "$ADD_HOME/expected.conf" "$ADD_CONF"

assert_exit_code 1 \
    "--add rejects an empty target" \
    bash "$TM_EXCLUSIONS" --add pattern "" "empty target"

assert_exit_code 1 \
    "--add rejects a pattern with a slash" \
    bash "$TM_EXCLUSIONS" --add pattern "a/b" "slash in pattern"

assert_output_not_contains "slash in pattern" \
    "--add leaves invalid patterns out of the custom config" \
    cat "$HOME/.config/tm_exclusions/custom.conf"

assert_output_contains "Règle ajoutée" \
    "--lang fr after --add localizes the confirmation" \
    bash "$TM_EXCLUSIONS" --add pattern "localized cache" "test reason" --lang fr

assert_output_contains "Rule added" \
    "--add treats an option-shaped reason as literal text" \
    bash "$TM_EXCLUSIONS" --lang en --add pattern "literal reason cache" --quiet

assert_output_contains "Langue non supportée" \
    "--lang= validates a trailing language after --add" \
    bash "$TM_EXCLUSIONS" --lang fr --add pattern "invalid language cache" "test reason" --lang=de --lang=fr

# Test invalid type
assert_exit_code 1 \
    "--add invalid type exits 1" \
    bash "$TM_EXCLUSIONS" --add invalid "/tmp/test" "test reason"

assert_exit_code 1 \
    "--add rejects trailing args" \
    bash "$TM_EXCLUSIONS" --add path "/tmp/test" "test reason" --quiet

# Test --edit with multi-word EDITOR
assert_output_contains "MOCK_EDIT:arg1:" \
    "--edit supports EDITOR with arguments" \
    env EDITOR="printf MOCK_EDIT:%s:%s arg1" bash "$TM_EXCLUSIONS" --edit

# ---- Incompatible options ----
assert_exit_code 1 \
    "--force without --uninstall exits 1" \
    bash "$TM_EXCLUSIONS" --force --dry-run

assert_output_contains "--force requires --uninstall" \
    "--force without --uninstall explains how to use it" \
    bash "$TM_EXCLUSIONS" --force --dry-run

assert_exit_code 1 \
    "--uninstall followed by --report-only exits 1" \
    bash "$TM_EXCLUSIONS" --uninstall --report-only --dry-run

assert_exit_code 1 \
    "--report-only followed by --uninstall exits 1" \
    bash "$TM_EXCLUSIONS" --report-only --uninstall --dry-run

assert_output_contains "sont incompatibles" \
    "the mode conflict diagnostic is localized" \
    bash "$TM_EXCLUSIONS" --lang=fr --uninstall --report-only --dry-run

# ---- Uninstall dry-run ----
echo ""
echo "--- Uninstall dry-run ---"

assert_exit_code 0 \
    "--uninstall --dry-run exits 0" \
    bash "$TM_EXCLUSIONS" --verbose --uninstall --dry-run

# ---- Config parsing ----
echo ""
echo "--- Config parsing ---"

# Create a test config with known entries
mkdir -p "${TEST_HOME}/.config/tm_exclusions"
cat > "${TEST_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
# Test config
path|/tmp/test_static|Static test path
pattern|test_pattern_dir|Test pattern
prune|/tmp/test_prune|Test prune
EOF

assert_exit_code 0 \
    "dry-run with custom config exits 0" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run

# ---- Short flags ----
echo ""
echo "--- Short flags ---"

assert_exit_code 0 \
    "-q --dry-run exits 0 (short quiet flag)" \
    bash "$TM_EXCLUSIONS" -q --dry-run

# ---- Missing args for --add ----
echo ""
echo "--- Missing arguments ---"

assert_exit_code 1 \
    "--add with missing args exits 1" \
    bash "$TM_EXCLUSIONS" --add path

# ---- TM_EXCLUSIONS_DEFAULT_CONF (install-style override) ----
echo ""
echo "--- TM_EXCLUSIONS_DEFAULT_CONF ---"

MINIMAL_CONF="${TEST_HOME}/minimal-default.conf"
cat > "${MINIMAL_CONF}" << 'EOF'
# minimal default for smoke
path|/tmp/tm_exclusions_smoke_path|smoke test path
EOF

assert_exit_code 0 \
    "TM_EXCLUSIONS_DEFAULT_CONF dry-run exits 0" \
    env TM_EXCLUSIONS_DEFAULT_CONF="${MINIMAL_CONF}" bash "$TM_EXCLUSIONS" --verbose --dry-run

assert_output_contains "/tmp/tm_exclusions_smoke_path" \
    "TM_EXCLUSIONS_DEFAULT_CONF dry-run uses override file" \
    env TM_EXCLUSIONS_DEFAULT_CONF="${MINIMAL_CONF}" bash "$TM_EXCLUSIONS" --verbose --dry-run

# ---- Parity harness (#34) ----
echo ""
echo "--- Parity placeholders (epic #34) ---"

assert_output_contains "tm-exclusions" \
    "--version stable for packaging smoke" \
    bash "$TM_EXCLUSIONS" --version

# ---- Auto-init custom.conf on first run (#34) ----
echo ""
echo "--- Auto-init custom.conf ---"

AUTO_HOME="$(mktemp -d)"
export HOME="${AUTO_HOME}"
MINIMAL_CONF="${AUTO_HOME}/minimal.conf"
cat > "${MINIMAL_CONF}" << 'EOF'
path|/tmp/tm_exclusions_auto_init_path|smoke auto-init path
EOF

assert_exit_code 0 \
    "dry-run without prior --init creates custom.conf" \
    env TM_EXCLUSIONS_DEFAULT_CONF="${MINIMAL_CONF}" bash "$TM_EXCLUSIONS" --verbose --dry-run

if [[ ! -f "${AUTO_HOME}/.config/tm_exclusions/custom.conf" ]]; then
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b custom.conf missing after first dry-run\n' "$RED" "$NC"
else
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b custom.conf exists after first dry-run\n' "$GREEN" "$NC"
fi

rm -rf "${AUTO_HOME}"
export HOME="${TEST_HOME}"

# Never use the host Time Machine or Homebrew cache in smoke tests.
mkdir -p "$TEST_HOME/bin"
cat > "$TEST_HOME/bin/tmutil" <<'STUB'
#!/bin/sh
if [ "$1" = isexcluded ]; then printf '[Included] %s\n' "$2"; fi
exit 0
STUB
cat > "$TEST_HOME/bin/brew" <<'STUB'
#!/bin/sh
exit 0
STUB
cat > "$TEST_HOME/bin/sudo" <<'STUB'
#!/bin/sh
# No host privilege operations in tests.
case "$1" in
    -n|-v) exit 0 ;;
    tmutil) shift; exec tmutil "$@" ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$TEST_HOME/bin/"*
export PATH="$TEST_HOME/bin:$PATH"

# ---- Catalog invariants (#37) ----
echo ""
echo "--- Catalog invariants ---"

# SCRIPT_DIR is reassigned to repo root by test_helpers.sh on source.
# The "──" markers in the section regex below are Unicode box-drawing
# characters (U+2500); editors that auto-substitute them with ASCII
# hyphens will break the catalog invariants.
CONF="${SCRIPT_DIR}/config/default.conf"

# Active rules (path/pattern/prune lines, ignoring comments).
# Floor is pinned to the documented baseline so silent regressions fail CI.
# Bump this constant when intentionally growing the catalog.
MIN_ACTIVE_RULES=100
RULE_COUNT=$(grep -cE '^(path|pattern|prune)\|' "${CONF}" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${RULE_COUNT}" -ge "${MIN_ACTIVE_RULES}" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default.conf has >=%d active rules (got %d)\n' "$GREEN" "$NC" "${MIN_ACTIVE_RULES}" "${RULE_COUNT}"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default.conf has >=%d active rules (got %d)\n' "$RED" "$NC" "${MIN_ACTIVE_RULES}" "${RULE_COUNT}"
fi

# Distinct #@ category labels == EXPECTED_CATEGORY_COUNT. Single source of the
# number; scripts/add-category.sh bumps this exact line when it adds a category.
EXPECTED_CATEGORY_COUNT=26 # add-category: expected category count
LABEL_COUNT=$({ grep -E '^#@' "${CONF}" || true; } | sort -u | wc -l | tr -d ' ')
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${LABEL_COUNT}" -eq "${EXPECTED_CATEGORY_COUNT}" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default.conf has %d distinct #@ category labels\n' "$GREEN" "$NC" "${EXPECTED_CATEGORY_COUNT}"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default.conf has %d distinct #@ category labels (got %d)\n' "$RED" "$NC" "${EXPECTED_CATEGORY_COUNT}" "${LABEL_COUNT}"
fi

# Three section markers exist
SECTION_COUNT=$(grep -cE '^# ── (STATIC EXCLUSIONS|DYNAMIC SCAN PATTERNS|SCAN PRUNE ZONES)' "${CONF}" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${SECTION_COUNT}" -eq 3 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default.conf has the three section markers\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default.conf has the three section markers (got %d)\n' "$RED" "$NC" "${SECTION_COUNT}"
fi

# No rule uses the ~/ home prefix (must be $HOME/)
TILDE_COUNT=$(grep -cE '^(path|pattern|prune)\|~/' "${CONF}" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${TILDE_COUNT}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    # shellcheck disable=SC2016
    printf '%b  PASS%b default.conf uses $HOME/ not ~/ for home-rooted paths\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    # shellcheck disable=SC2016
    printf '%b  FAIL%b default.conf uses ~/ on %d lines (must be $HOME/)\n' "$RED" "$NC" "${TILDE_COUNT}"
fi

# Every (path|pattern|prune) line is preceded by a #@ marker within its section
ORPHAN_COUNT=$(awk '
    /^# ── (STATIC EXCLUSIONS|DYNAMIC SCAN PATTERNS|SCAN PRUNE ZONES)/ {cat=0; next}
    /^#@/ {cat=1; next}
    /^(path|pattern|prune)\|/ {if (!cat) print NR}
' "${CONF}" | wc -l | tr -d ' ')
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${ORPHAN_COUNT}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default.conf has no orphan rule outside a #@ category\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default.conf has %d rule(s) outside any #@ category\n' "$RED" "$NC" "${ORPHAN_COUNT}"
fi

# /private/var/folders is an active system-cache rule (#55)
TESTS_RUN=$((TESTS_RUN + 1))
if grep -qE '^path\|/private/var/folders\|' "${CONF}"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default.conf actively excludes /private/var/folders\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default.conf missing active path|/private/var/folders rule\n' "$RED" "$NC"
fi

# ---- Backup cache prune zones (#25) ----
echo ""
echo "--- Backup cache prune zones (#25) ---"

# Shipped default.conf must list the package-manager .bak/.old prune zones.
# Quoted heredoc keeps the literal $HOME prefix used in config/default.conf.
while IFS= read -r bak_target; do
    [[ -z "$bak_target" ]] && continue
    TESTS_RUN=$((TESTS_RUN + 1))
    if grep -qF "prune|${bak_target}|" "${CONF}"; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf '%b  PASS%b default.conf prunes %s\n' "$GREEN" "$NC" "${bak_target}"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf '%b  FAIL%b default.conf missing prune for %s\n' "$RED" "$NC" "${bak_target}"
    fi
done <<'EOF'
$HOME/.bun.bak
$HOME/.bun.old
$HOME/.npm.bak
$HOME/.npm.old
$HOME/.yarn.bak
$HOME/.yarn.old
$HOME/.pnpm-store.bak
$HOME/.pnpm-store.old
$HOME/.cargo.bak
$HOME/.cargo.old
EOF

BAK_HOME="$(mktemp -d)"
# Reproduce the real-world noise: ~/.bun.bak/install/cache/<pkg>/node_modules
mkdir -p "${BAK_HOME}/.bun.bak/install/cache/pkg/node_modules"
mkdir -p "${BAK_HOME}/.npm.bak/foo/node_modules"
mkdir -p "${BAK_HOME}/.yarn.bak/cache/node_modules"
mkdir -p "${BAK_HOME}/.bun.old/install/cache/pkg/node_modules"
# Control: a non-catalog .bak tree must still be scanned.
mkdir -p "${BAK_HOME}/.unrelated.bak/pkg/node_modules"
# Control: a normal project tree must still be excluded.
mkdir -p "${BAK_HOME}/Git/proj/node_modules"

BAK_OUT="$(env HOME="${BAK_HOME}" \
                TM_EXCLUSIONS_DEFAULT_CONF="${CONF}" \
                bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 || true)"

# Nested node_modules under .bun.bak must be pruned, not applied as an exclusion.
BAK_BUN_APPLY=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.bun\.bak/" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${BAK_BUN_APPLY}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b ~/.bun.bak nested matches are not excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b ~/.bun.bak should not emit exclusions, got %d\n' "$RED" "$NC" "${BAK_BUN_APPLY}"
fi

BAK_BUN_PRUNE=$(printf '%s\n' "${BAK_OUT}" | grep -cE "PRUNE  .*\.bun\.bak \(scan skipped, not an exclusion\)" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${BAK_BUN_PRUNE}" -ge 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b ~/.bun.bak nested matches emit prune skip\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b expected prune skip under ~/.bun.bak\n' "$RED" "$NC"
fi

BAK_NPM_APPLY=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.npm\.bak/" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${BAK_NPM_APPLY}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b ~/.npm.bak nested matches are not excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b ~/.npm.bak should not emit exclusions, got %d\n' "$RED" "$NC" "${BAK_NPM_APPLY}"
fi

BAK_YARN_APPLY=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.yarn\.bak/" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${BAK_YARN_APPLY}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b ~/.yarn.bak nested matches are not excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b ~/.yarn.bak should not emit exclusions, got %d\n' "$RED" "$NC" "${BAK_YARN_APPLY}"
fi

BAK_OLD_APPLY=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.bun\.old/" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${BAK_OLD_APPLY}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b ~/.bun.old nested matches are not excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b ~/.bun.old should not emit exclusions, got %d\n' "$RED" "$NC" "${BAK_OLD_APPLY}"
fi

# Non-catalog .unrelated.bak must still receive the node_modules exclusion.
UNRELATED_HITS=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.unrelated\.bak/pkg/node_modules$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${UNRELATED_HITS}" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b non-catalog ~/.unrelated.bak/pkg/node_modules is still excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b expected 1 exclusion for ~/.unrelated.bak/pkg/node_modules, got %d\n' "$RED" "$NC" "${UNRELATED_HITS}"
fi

PROJ_HITS=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*Git/proj/node_modules$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${PROJ_HITS}" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b normal Git/proj/node_modules is still excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b expected 1 exclusion for Git/proj/node_modules, got %d\n' "$RED" "$NC" "${PROJ_HITS}"
fi

rm -rf "${BAK_HOME}"

# ---- Granular CoreSimulator subdirs (#54) ----
echo ""
echo "--- CoreSimulator subdirs (#54) ---"

# Do not exclude the HOME parent tree.
# Literal $HOME in the catalog (not expanded); [$] matches a dollar sign.
CSIM_PARENT_COUNT=$(grep -cE '^path\|[$]HOME/Library/Developer/CoreSimulator\|' "${CONF}" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${CSIM_PARENT_COUNT}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default.conf does not exclude HOME CoreSimulator parent\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default.conf still excludes HOME CoreSimulator parent\n' "$RED" "$NC"
fi

CSIM_MISSING=""
for sub in Caches Temp Volumes; do
    if ! grep -qE "^path\\|[$]HOME/Library/Developer/CoreSimulator/${sub}\\|" "${CONF}"; then
        CSIM_MISSING="${CSIM_MISSING} ${sub}"
    fi
done
TESTS_RUN=$((TESTS_RUN + 1))
if [[ -z "${CSIM_MISSING}" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default.conf excludes CoreSimulator Caches/Temp/Volumes\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default.conf missing CoreSimulator subdir(s):%s\n' "$RED" "$NC" "${CSIM_MISSING}"
fi

CSIM_SYSTEM_COUNT=$(grep -cE '^path\|/Library/Developer/CoreSimulator\|' "${CONF}" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${CSIM_SYSTEM_COUNT}" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b default.conf still excludes system /Library/Developer/CoreSimulator\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b default.conf system CoreSimulator rule count is %d (expected 1)\n' "$RED" "$NC" "${CSIM_SYSTEM_COUNT}"
fi

# Upgrade: a leftover parent tmutil exclusion must be dropped (Copilot #54).
MIG_HOME="$(mktemp -d)"
mkdir -p "${MIG_HOME}/Library/Developer/CoreSimulator"
MIG_BIN="$(mktemp -d)"
cat > "${MIG_BIN}/tmutil" << 'EOF'
#!/bin/sh
cmd=$1
path=$2
parent="${HOME}/Library/Developer/CoreSimulator"
if [ "$cmd" = isexcluded ]; then
    if [ "${TMUTIL_STUB_EXCLUDE_PARENT:-}" = 1 ] && [ "$path" = "$parent" ]; then
        printf '[Excluded]  %s\n' "$path"
    else
        printf '[Included]  %s\n' "$path"
    fi
    exit 0
fi
exit 0
EOF
chmod +x "${MIG_BIN}/tmutil"
MIG_CONF="${MIG_HOME}/empty.conf"
: > "${MIG_CONF}"

MIG_OUT="$(env HOME="${MIG_HOME}" PATH="${MIG_BIN}:${PATH}" \
                TMUTIL_STUB_EXCLUDE_PARENT=1 \
                TM_EXCLUSIONS_DEFAULT_CONF="${MIG_CONF}" \
                bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 || true)"
MIG_HITS=$(printf '%s\n' "${MIG_OUT}" | grep -cF "WOULD_REMOVE ${MIG_HOME}/Library/Developer/CoreSimulator" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${MIG_HITS}" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b dry-run drops retired CoreSimulator parent exclusion\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b expected 1 WOULD_REMOVE for retired CoreSimulator parent, got %d\n' "$RED" "$NC" "${MIG_HITS}"
fi

MIG_CTRL="$(env HOME="${MIG_HOME}" PATH="${MIG_BIN}:${PATH}" \
                 TMUTIL_STUB_EXCLUDE_PARENT=0 \
                 TM_EXCLUSIONS_DEFAULT_CONF="${MIG_CONF}" \
                 bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 || true)"
MIG_CTRL_HITS=$(printf '%s\n' "${MIG_CTRL}" | grep -cF "WOULD_REMOVE ${MIG_HOME}/Library/Developer/CoreSimulator" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${MIG_CTRL_HITS}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b dry-run is silent when CoreSimulator parent is not excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b did not expect WOULD_REMOVE when parent is not excluded, got %d\n' "$RED" "$NC" "${MIG_CTRL_HITS}"
fi
rm -rf "${MIG_HOME}" "${MIG_BIN}"

# ---- Prefix-prune of redundant child exclusions (#23) ----
echo ""
echo "--- Prefix-prune (#23) ---"

PRUNE_HOME="$(mktemp -d)"
mkdir -p "${PRUNE_HOME}/Git/proj/node_modules/.pnpm/foo/node_modules"
mkdir -p "${PRUNE_HOME}/Git/proj/node_modules/.pnpm/bar/node_modules"
PRUNE_CONF="${PRUNE_HOME}/prune-test.conf"
cat > "${PRUNE_CONF}" << 'EOF'
pattern|node_modules|prefix-prune smoke
EOF

PRUNE_OUT="$(env HOME="${PRUNE_HOME}" \
                TM_EXCLUSIONS_DEFAULT_CONF="${PRUNE_CONF}" \
                bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 || true)"

# Parent must be processed exactly once (Applying ... OR Already excluded ...),
# not 3 times — once for /node_modules plus twice for .pnpm/{foo,bar}/node_modules
# under it. Match either log line because tmutil may already report the path as
# excluded on macOS hosts where the test root inherits an ancestor exclusion
# (e.g. /var/folders/* is auto-excluded by Time Machine).
PARENT_HITS=$(printf '%s\n' "${PRUNE_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*Git/proj/node_modules$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${PARENT_HITS}" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b parent node_modules processed exactly once\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b expected 1 parent line, got %d\n' "$RED" "$NC" "${PARENT_HITS}"
fi

# Nested .pnpm/<pkg>/node_modules must NOT be processed — covered by parent.
NESTED_HITS=$(printf '%s\n' "${PRUNE_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.pnpm/.*/node_modules" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${NESTED_HITS}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b nested .pnpm/<pkg>/node_modules not re-excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b nested .pnpm exclusions emitted: %d\n' "$RED" "$NC" "${NESTED_HITS}"
fi

rm -rf "${PRUNE_HOME}"

# ---- Prefix-prune handles glob metacharacters in paths (#23 review) ----
# Defensive coverage: directory names containing `*`, `?`, `[`, `]` must not
# accidentally match unrelated descendants. Quoted variable expansions in
# `case` patterns are literal, but a regression here would silently over-prune.
echo ""
echo "--- Prefix-prune: glob meta in paths (#23) ---"

GLOB_HOME="$(mktemp -d)"
mkdir -p "${GLOB_HOME}/proj[a]/node_modules"
mkdir -p "${GLOB_HOME}/projB/node_modules"
GLOB_CONF="${GLOB_HOME}/glob.conf"
cat > "${GLOB_CONF}" << 'EOF'
pattern|node_modules|glob meta smoke
EOF

GLOB_OUT="$(env HOME="${GLOB_HOME}" \
                TM_EXCLUSIONS_DEFAULT_CONF="${GLOB_CONF}" \
                bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 || true)"

# Both literal-bracket and adjacent siblings must each be processed exactly
# once. If `[a]` were treated as a glob class, `proj[a]/node_modules` would
# also "cover" `projB/node_modules` and only one of the two would survive.
GLOB_HITS=$(printf '%s\n' "${GLOB_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*node_modules$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${GLOB_HITS}" -eq 2 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b glob-meta sibling paths processed independently (got %d)\n' "$GREEN" "$NC" "${GLOB_HITS}"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b expected 2 distinct exclusions, got %d\n' "$RED" "$NC" "${GLOB_HITS}"
fi

rm -rf "${GLOB_HOME}"

# ---- du -sk tolerance for partially-readable paths (#18, #55) ----
# NOTE: chmod 000 on the subdir is vacuous on root CI runners (root ignores
# permission bits), so the test only exercises the pipefail fix on user runners.
echo ""
echo "--- du -sk tolerance for unreadable subdirs (#18, #55) ---"

DU_HOME="$(mktemp -d "${TEST_HOME}/du-test.XXXXXX")"
mkdir -p "${DU_HOME}/restrictedparent/unreadable_subdir"
chmod 000 "${DU_HOME}/restrictedparent/unreadable_subdir"
DU_CONF="${DU_HOME}/du-test.conf"
cat > "${DU_CONF}" << EOF
path|${DU_HOME}/restrictedparent|du tolerance test
EOF

# Allocate readable blocks alongside the unreadable child.
dd if=/dev/zero of="${DU_HOME}/restrictedparent/data" bs=1024 count=42 2>/dev/null
assert_success_output "${DU_HOME}/output" "--dry-run exits 0 with a partially unreadable path" \
    env -u TM_EXCLUSIONS_SKIP_DU HOME="${DU_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${DU_CONF}" \
        TM_EXCLUSIONS_REPORT="${DU_HOME}/report" bash "$TM_EXCLUSIONS" --lang en --verbose --dry-run

if [[ ! -r "${DU_HOME}/restrictedparent/unreadable_subdir" ]]; then
    DU_DISPLAY="$(awk -F '\t' '$2 ~ /\/restrictedparent$/ {print $1; exit}' "${DU_HOME}/report")"
    assert_file_contains "${DU_HOME}/report" \
        "Space that would be excluded (simulated): ≥ ${DU_DISPLAY} (partial, unmeasured paths: 1)" \
        "the simulated lower bound matches the partially unreadable directory in Disk usage (#147)"
fi

assert_exit_code 0 \
    "--report-only exits 0 with partially-unreadable path in config" \
    env -u TM_EXCLUSIONS_SKIP_DU HOME="${DU_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${DU_CONF}" \
        bash "$TM_EXCLUSIONS" --verbose --report-only

chmod 700 "${DU_HOME}/restrictedparent/unreadable_subdir"
rm -rf "${DU_HOME}"

# Stub `du` that prints a partial total then exits 1 — the /private/var/folders
# failure mode — so the isolation in du_size_kb is covered even as root.
echo ""
echo "--- du -sk stub exits 1 without aborting (#55) ---"

FAKE_DU_BIN="$(mktemp -d "${TEST_HOME}/fake-du.XXXXXX")"
cat > "${FAKE_DU_BIN}/du" << 'EOF'
#!/bin/sh
# Mimic BSD/GNU du on /private/var/folders: partial total, then fail.
echo "2047	dummy"
exit 1
EOF
chmod +x "${FAKE_DU_BIN}/du"

FAKE_DU_HOME="$(mktemp -d "${TEST_HOME}/fake-du-home.XXXXXX")"
mkdir -p "${FAKE_DU_HOME}/restrictedparent"
FAKE_DU_CONF="${FAKE_DU_HOME}/du-test.conf"
cat > "${FAKE_DU_CONF}" << EOF
path|${FAKE_DU_HOME}/restrictedparent|du stub test
EOF

assert_success_output "$FAKE_DU_HOME/output" "--dry-run exits 0 when du -sk returns non-zero (#55)" \
    env -u TM_EXCLUSIONS_SKIP_DU HOME="${FAKE_DU_HOME}" PATH="${FAKE_DU_BIN}:${PATH}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${FAKE_DU_CONF}" \
        bash "$TM_EXCLUSIONS" --lang en --verbose --dry-run

assert_file_contains "$FAKE_DU_HOME/output" $'1.9M\t' "Disk usage truncates the partial du size (#147)"
assert_file_contains "$FAKE_DU_HOME/output" \
    "Space that would be excluded (simulated): ≥ 1.9M (partial, unmeasured paths: 1)" \
    "the simulated lower bound reuses the partial du size (#147)"
assert_file_contains "$FAKE_DU_HOME/output" "    1.9M  ${FAKE_DU_HOME}/restrictedparent" \
    "the per-path column truncates the partial du size like Disk usage and the counter (#164)"
assert_file_lacks_regex "$FAKE_DU_HOME/output" "(^|[[:space:]])2\\.0M([[:space:]]|$)" \
    "no size field rounds the partial 2047 KiB up to 2.0M (#164)"

assert_file_contains "$FAKE_DU_HOME/output" "Total (sum of du -sk, KiB): 2047" "du total sums the partial KiB when du exits 1 (#55)"

rm -rf "${FAKE_DU_BIN}" "${FAKE_DU_HOME}"

# ---- Per-path disk size column (#45) ----
# Stub du with deterministic per-path sizes; every invocation is logged so the
# test can prove each existing path is walked exactly once (the per-path column
# and the end-of-run report share the same measurement).
echo ""
echo "--- Per-path disk size column (#45) ---"

SZ_BIN="$(mktemp -d "${TEST_HOME}/sz-du.XXXXXX")"
SZ_CALLS="${TEST_HOME}/sz-du-calls.log"
: > "${SZ_CALLS}"
SZ_HOME="$(mktemp -d "${TEST_HOME}/sz-home.XXXXXX")"
mkdir -p "${SZ_HOME}/caches/big" "${SZ_HOME}/caches/small" "${SZ_HOME}/caches/locked" "${SZ_HOME}/caches/vanish"
cat > "${SZ_BIN}/du" << EOF
#!/bin/sh
printf '%s\n' "\$*" >> "${SZ_CALLS}"
case "\$*" in
    *big*)    printf '1048576\t%s\n' "\$*"; exit 0 ;;
    *small*)  printf '42\t%s\n' "\$*"; exit 0 ;;
    *locked*) exit 1 ;;
    # vanish simulates a cache deleted between its measurement and the report.
    *vanish*) printf '1048576\t%s\n' "\$*"; rm -rf "${SZ_HOME}/caches/vanish"; exit 0 ;;
esac
printf '4\t%s\n' "\$*"; exit 0
EOF
chmod +x "${SZ_BIN}/du"

SZ_CONF="${SZ_HOME}/sz.conf"
cat > "${SZ_CONF}" << EOF
path|${SZ_HOME}/caches/big|big cache
path|${SZ_HOME}/caches/big|big cache again (duplicate rule on purpose)
path|${SZ_HOME}/caches/small|small cache
path|${SZ_HOME}/caches/locked|locked cache
path|${SZ_HOME}/caches/vanish|vanishing cache
path|${SZ_HOME}/gone|missing path
EOF

SZ_ENV=(env -u TM_EXCLUSIONS_SKIP_DU HOME="${SZ_HOME}" PATH="${SZ_BIN}:${PATH}" TM_EXCLUSIONS_DEFAULT_CONF="${SZ_CONF}")
SZ_OUT="${TEST_HOME}/sz-out.txt"
SZ_RC=0
"${SZ_ENV[@]}" bash "$TM_EXCLUSIONS" --verbose --dry-run > "${SZ_OUT}" 2>&1 || SZ_RC=$?
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${SZ_RC}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b dry-run with size column exits 0 (#45)\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b dry-run with size column exited %d (#45)\n' "$RED" "$NC" "$SZ_RC"
    tail -n 40 "${SZ_OUT}" >&2
fi

# Size displayed next to each path, right-aligned in a fixed 8-cell column.
assert_file_contains "${SZ_OUT}" \
    "$(printf '  [DRY-RUN] Applying exclusion: %8s  %s' '1.0G' "${SZ_HOME}/caches/big")" \
    "size 1.0G is shown next to the big path, aligned in 8 cells (#45)"
assert_file_contains "${SZ_OUT}" \
    "$(printf '  [DRY-RUN] Applying exclusion: %8s  %s' '42K' "${SZ_HOME}/caches/small")" \
    "size 42K is shown next to the small path, aligned in 8 cells (#45)"

# Placeholders: unreadable path (du fails) and missing path both show "-".
assert_file_contains "${SZ_OUT}" \
    "$(printf '  [DRY-RUN] Applying exclusion: %8s  %s' '-' "${SZ_HOME}/caches/locked")" \
    "unreadable path shows the - placeholder without failing (#45)"
assert_file_contains "${SZ_OUT}" \
    "$(printf '  Path not found, skipping: %8s  %s' '-' "${SZ_HOME}/gone")" \
    "missing path shows the - placeholder (#45)"

# The vanishing cache is measured (and displayed) before disappearing.
assert_file_contains "${SZ_OUT}" \
    "$(printf '  [DRY-RUN] Applying exclusion: %8s  %s' '1.0G' "${SZ_HOME}/caches/vanish")" \
    "vanishing path still shows its measured size at process time (#45)"

# Cumulative global counter at end of run (KiB line kept, formatted total added).
# The vanishing path was deleted after its measurement, so the total must count
# only big + small (1048618 KiB) — never 2097194 — i.e. summary and report share
# the same source (du_total_kb) (#45, #77 review).
assert_file_contains "${SZ_OUT}" \
    "Total (sum of du -sk, KiB): 1048618" \
    "cumulative KiB total sums the surviving per-path sizes (#45)"
assert_file_lacks_regex "${SZ_OUT}" \
    '2097194' \
    "deleted-mid-run path is excluded from the cumulative total (#77 review)"
# Dry-run: nothing is excluded yet, so "Excluded on disk" is empty; the sizes
# of the paths that would be excluded go to the simulated line (the locked path
# is unmeasured, so it is a lower bound; the vanishing path is gone when it
# would be recorded and is not counted).
assert_file_contains "${SZ_OUT}" \
    "Excluded on disk (total): 0K" \
    "dry-run: nothing excluded yet, so the excluded-on-disk total is 0K (#45)"
assert_file_contains "${SZ_OUT}" \
    "Space that would be excluded (simulated): ≥ 1.0G (partial, unmeasured paths: 1)" \
    "dry-run: simulated size of the paths that would be excluded, as a lower bound (#45)"
assert_file_lacks_regex "${SZ_OUT}" \
    'Disk usage total:' \
    "the old misleading 'Disk usage total' line is gone"

# Cost: one du invocation per distinct existing path — the duplicate big rule
# and the missing path must not add any walk (#45 review, bloquant).
SZ_DU_CALLS="$(wc -l < "${SZ_CALLS}" | tr -d '[:space:]')"
assert_eq 4 "${SZ_DU_CALLS}" \
    "repeated rule reuses the cached size: one du per distinct path (#45)"

# Quiet mode: no per-path size lines at all.
assert_output_not_contains "Applying exclusion:" \
    "quiet run prints no per-path application lines (#45)" \
    "${SZ_ENV[@]}" bash "$TM_EXCLUSIONS" -q --dry-run
assert_output_not_contains "Path not found, skipping:" \
    "quiet run prints no per-path not-found lines (#45)" \
    "${SZ_ENV[@]}" bash "$TM_EXCLUSIONS" -q --dry-run

# TM_EXCLUSIONS_SKIP_DU=1 keeps the plain line (no size column at all).
SZ_SD_OUT="${TEST_HOME}/sz-skipdu.txt"
"${SZ_ENV[@]}" env TM_EXCLUSIONS_SKIP_DU=1 bash "$TM_EXCLUSIONS" --verbose --dry-run > "${SZ_SD_OUT}" 2>&1 || true
assert_file_contains "${SZ_SD_OUT}" \
    "Applying exclusion: ${SZ_HOME}/caches/big" \
    "SKIP_DU=1 keeps the plain per-path line (#45)"
assert_file_lacks_regex "${SZ_SD_OUT}" \
    'exclusion: +([0-9.]+[KMGT]?|-)  ' \
    "SKIP_DU=1 shows no size column (#45)"

# Keep the audit fixture stable between runs by using only the two readable caches.
cat > "${SZ_CONF}" << EOF
path|${SZ_HOME}/caches/big|big cache
path|${SZ_HOME}/caches/small|small cache
EOF
cat > "${SZ_BIN}/uname" <<'STUB'
#!/bin/sh
echo Darwin
STUB
cat > "${SZ_BIN}/tmutil" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$HOME/audit-tmutil"
case "$1" in
    isexcluded)
        shift
        for path do
            case "$path" in
                */small) printf '[Excluded] %s\n' "$path" ;;
                *) printf '[Included] %s\n' "$path" ;;
            esac
        done
        ;;
    *) exit 1 ;;
esac
STUB
chmod +x "${SZ_BIN}/uname" "${SZ_BIN}/tmutil"

for audit_mode in --dry-run --report-only; do
    for sizing in default env flag; do
        audit_env=()
        audit_args=()
        case "$sizing" in
            env) audit_env=(TM_EXCLUSIONS_SKIP_DU=1) ;;
            flag) audit_args=(--no-size) ;;
        esac
        : > "${SZ_CALLS}"
        : > "${SZ_HOME}/audit-tmutil"
        assert_success_output "${SZ_HOME}/audit-${sizing}.stdout" "$audit_mode ($sizing) succeeds" \
            "${SZ_ENV[@]}" ${audit_env[@]+"${audit_env[@]}"} TM_EXCLUSIONS_REPORT="${SZ_HOME}/audit-${sizing}.report" \
            bash "$TM_EXCLUSIONS" --lang en --verbose "$audit_mode" ${audit_args[@]+"${audit_args[@]}"}
        assert_file_contains "${SZ_HOME}/audit-tmutil" 'isexcluded ' "$audit_mode ($sizing) checks Time Machine status"
        assert_file_lacks_regex "${SZ_HOME}/audit-tmutil" '^(add|remove)exclusion ' \
            "$audit_mode ($sizing) issues no exclusion mutations"
        case "$sizing" in
            default)
                assert_true "$audit_mode measures paths by default" test -s "${SZ_CALLS}"
                assert_file_contains "${SZ_HOME}/audit-default.report" 'Excluded on disk (total): 42K' \
                    "$audit_mode reports the measured excluded size by default"
                ;;
            *) assert_true "$audit_mode ($sizing) never calls du" test ! -s "${SZ_CALLS}" ;;
        esac
        grep -E '^(Paths checked:|Would exclude:|Paths not yet excluded|Already excluded:)' \
            "${SZ_HOME}/audit-${sizing}.report" > "${SZ_HOME}/audit-${sizing}.decisions"
    done
    assert_true "$audit_mode --no-size preserves exclusion decisions" \
        cmp -s "${SZ_HOME}/audit-default.decisions" "${SZ_HOME}/audit-flag.decisions"
    for output in stdout report; do
        # Report timestamps, output filenames and archive names can legitimately differ between runs.
        for sizing in env flag; do
            sed -e '/^Date: /d' -e '/Report saved to:/d' -e '/Previous report archived to:/d' "${SZ_HOME}/audit-${sizing}.${output}" \
                > "${SZ_HOME}/audit-${sizing}.normalized"
        done
        assert_true "$audit_mode --no-size matches the environment opt-out in $output" \
            cmp -s "${SZ_HOME}/audit-env.normalized" "${SZ_HOME}/audit-flag.normalized"
    done
done
for audit_lang in en fr; do
    assert_output_contains '--no-size' "$audit_lang help lists --no-size" \
        bash "$TM_EXCLUSIONS" --lang "$audit_lang" --help
done

# Unit check (#77 review): du_total_kb is the single source of the cumulative
# total — a path deleted after its measurement must be skipped, exactly like
# the report's per-path lines, so summary and report can never diverge.
# Temp file instead of process substitution: `source <(...)` does not load
# functions under Bash 3.2 (macOS default).
_du_src=$(mktemp "${TMPDIR:-/tmp}/tm-du-src.XXXXXX")
sed '/^main /d' "$TM_EXCLUSIONS" > "$_du_src"
# shellcheck disable=SC1090
source "$_du_src"
rm -f "$_du_src"
require_functions du_total_kb du_size_record
# Used inside the sourced script (du_total_kb), invisible to ShellCheck here.
# shellcheck disable=SC2034
DU_PATHS=""
# shellcheck disable=SC2034
DU_SIZES=""
SZ_VICTIM="${SZ_HOME}/caches/vanish2"
SZ_SURVIVOR="${SZ_HOME}/caches/survivor"
mkdir -p "${SZ_VICTIM}" "${SZ_SURVIVOR}"
du_size_record "${SZ_VICTIM}" "1048576"
du_size_record "${SZ_SURVIVOR}" "42"
# shellcheck disable=SC2034
DU_PATHS="${SZ_VICTIM}
${SZ_SURVIVOR}"
rm -rf "${SZ_VICTIM}"
assert_eq 42 "$(du_total_kb)" \
    "du_total_kb skips a path deleted after measurement — same source as the report (#77 review)"

# Run-3 review: the cumulative total must be computed ONCE and handed to the
# summary. A `hostname` stub deletes the beta cache while generate_report
# assembles the report header (`Host: $(hostname)`) — i.e. after the total is
# computed and before the interactive summary — and report must equal summary
# (red on d251be7e where ui_summary recomputed du_total_kb).
SZ_TM_BIN="$(mktemp -d "${TEST_HOME}/sz-tm.XXXXXX")"
SZ_HOST_RAN="${SZ_TM_BIN}/hostname.ran"
cat > "${SZ_TM_BIN}/hostname" << EOF
#!/bin/sh
rm -rf "${SZ_HOME}/caches/beta"
: > "${SZ_HOST_RAN}"
echo stub-host
EOF
chmod +x "${SZ_TM_BIN}/hostname"
SZ_ALPHA="${SZ_HOME}/caches/alpha"
SZ_BETA="${SZ_HOME}/caches/beta"
mkdir -p "${SZ_ALPHA}" "${SZ_BETA}"
# Load the English locale directly: TM_EXCLUSIONS_LOCALES_DIR is ignored under
# root and the sourced script's BASH_SOURCE is /dev/fd/NN, so load_i18n could
# exit 1 there (#77 run-3 review).
# shellcheck source=locales/en.sh
source "$ROOT/locales/en.sh"
declare_i18n_en
# Globals consumed by the sourced script — invisible to ShellCheck here.
# shellcheck disable=SC2034
MODE="apply"
# shellcheck disable=SC2034
DRY_RUN=1
# shellcheck disable=SC2034
QUIET=0
# shellcheck disable=SC2034
UI=1
# shellcheck disable=SC2034
HAS_TMUTIL=1
# shellcheck disable=SC2034
TOTAL_CHECKED=2
# shellcheck disable=SC2034
TOTAL_EXCLUDED=2
# shellcheck disable=SC2034
TOTAL_ALREADY=0
# shellcheck disable=SC2034
TOTAL_SKIPPED=0
# shellcheck disable=SC2034
TOTAL_ERRORS=0
# shellcheck disable=SC2034
TOTAL_BLOCKED=0
# shellcheck disable=SC2034
TOTAL_NOT_FOUND=0
# shellcheck disable=SC2034
TOTAL_REMOVED=0
# shellcheck disable=SC2034
REPORT_LINES=""
# shellcheck disable=SC2034
RULE_SUMMARY=""
# shellcheck disable=SC2034
RULE_CONTEXT=""
# shellcheck disable=SC2034
DU_PATHS="${SZ_ALPHA}
${SZ_BETA}"
# shellcheck disable=SC2034
DU_SIZES="$(printf '%s\t100\n%s\t50' "${SZ_ALPHA}" "${SZ_BETA}")"
SZ_REPORT="${TEST_HOME}/sz-report.txt"
SZ_SUMMARY="${TEST_HOME}/sz-summary.txt"
SZ_OLD_PATH="${PATH}"
PATH="${SZ_TM_BIN}:${PATH}"
# In-process report of precomputed sizes: the smoke-wide SKIP_DU must not hide
# the very lines asserted below.
unset TM_EXCLUSIONS_SKIP_DU
# Both paths were already excluded: the per-status figure comes from the journal
# written while each path was processed, not from a later walk of the tree.
# shellcheck disable=SC2034
SIZE_UNSAFE_NOW=0
# shellcheck disable=SC2034
PATH_SIZE_NP="${SZ_ALPHA}"
# shellcheck disable=SC2034
PATH_SIZE_KB=100
excl_track_path "${SZ_ALPHA}" A
# shellcheck disable=SC2034
PATH_SIZE_NP="${SZ_BETA}"
# shellcheck disable=SC2034
PATH_SIZE_KB=50
excl_track_path "${SZ_BETA}" A
TM_EXCLUSIONS_REPORT="${SZ_REPORT}" generate_report > "${SZ_SUMMARY}" 2>&1 || true
export TM_EXCLUSIONS_SKIP_DU=1
PATH="${SZ_OLD_PATH}"
assert_true "tree mutation point ran after the total (hostname stub invoked, beta removed)" \
    test -f "${SZ_HOST_RAN}" -a ! -e "${SZ_BETA}"
assert_file_contains "${SZ_REPORT}" "Total (sum of du -sk, KiB): 150" \
    "report total is computed before the tree changes (#77 run-3)"
assert_file_contains "${SZ_REPORT}" "Excluded on disk (total): 150K" \
    "report carries the formatted excluded-on-disk total (#45)"
assert_file_contains "${SZ_SUMMARY}" "Excluded on disk (total): 150K" \
    "interactive summary reuses the precomputed total — report == summary (#77 run-3)"
assert_file_lacks_regex "${SZ_SUMMARY}" 'Excluded on disk \(total\): 100K' \
    "summary never recomputes the total after the tree changes (#77 run-3)"
rm -rf "${SZ_TM_BIN}"

rm -rf "${SZ_BIN}" "${SZ_HOME}"

# ---- site-packages filter (#26) ----
# Test A: ~/.faketool/lib/python3.14/site-packages IS excluded (valid Python tool install)
# Test B: ~/random/site-packages is NOT excluded (bare site-packages, no python-versioned parent)
# Test C: ~/.faketool/python3.14/site-packages is NOT excluded (parent is pythonX.Y but grandparent != lib)
echo ""
echo "--- site-packages pattern filter (#26) ---"

SP_HOME="$(mktemp -d "${TEST_HOME}/sp-test.XXXXXX")"
mkdir -p "${SP_HOME}/.faketool/lib/python3.14/site-packages"
mkdir -p "${SP_HOME}/random/site-packages"
mkdir -p "${SP_HOME}/.faketool/python3.14/site-packages"
SP_CONF="${SP_HOME}/sp-test.conf"
cat > "${SP_CONF}" << 'EOF'
pattern|site-packages|Python lib/pythonX.Y/site-packages trees (regenerable pip output)
EOF

SP_OUT="$(env HOME="${SP_HOME}" \
              TM_EXCLUSIONS_DEFAULT_CONF="${SP_CONF}" \
              bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 || true)"

# Test A: valid lib/python3.14/site-packages must appear
SP_VALID_HITS=$(printf '%s\n' "${SP_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.faketool/lib/python3\.14/site-packages$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${SP_VALID_HITS}" -eq 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b lib/python3.14/site-packages under ~/.<tool> is excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b expected 1 exclusion for valid site-packages, got %d\n' "$RED" "$NC" "${SP_VALID_HITS}"
fi

# Test B: bare ~/random/site-packages must NOT appear (no python-versioned parent)
SP_BARE_HITS=$(printf '%s\n' "${SP_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*random/site-packages$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${SP_BARE_HITS}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b bare ~/random/site-packages (no python-versioned parent) is NOT excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b bare site-packages should not be excluded, got %d hit(s)\n' "$RED" "$NC" "${SP_BARE_HITS}"
fi

# Test C: ~/.faketool/python3.14/site-packages must NOT appear (parent is pythonX.Y but grandparent != lib)
SP_NOLIB_HITS=$(printf '%s\n' "${SP_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.faketool/python3\.14/site-packages$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${SP_NOLIB_HITS}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b ~/.faketool/python3.14/site-packages (no lib/ grandparent) is NOT excluded\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b python3.14/site-packages without lib/ grandparent should not be excluded, got %d hit(s)\n' "$RED" "$NC" "${SP_NOLIB_HITS}"
fi

rm -rf "${SP_HOME}"

# ---- TM_EXCLUSIONS_EXTRA_CONF (#17) ----
echo ""
echo "--- TM_EXCLUSIONS_EXTRA_CONF (#17) ---"

EXTRA_HOME="$(mktemp -d "${TEST_HOME}/extra-conf-test.XXXXXX")"
EXTRA_CONF="${EXTRA_HOME}/extra.conf"
EXTRA_DEFAULT="${EXTRA_HOME}/default.conf"
# A directory that will be matched by the pattern and then pruned
mkdir -p "${EXTRA_HOME}/FakeDropbox/Code/node_modules"

# Default config: scan for node_modules so the prune filter can fire
cat > "${EXTRA_DEFAULT}" << 'EOF'
pattern|node_modules|JS dependency tree — regenerable
EOF

# Extra config: prune the FakeDropbox subtree using its real path
cat > "${EXTRA_CONF}" << EOF
# Cloud-sync prune opt-in
prune|${EXTRA_HOME}/FakeDropbox|Cloud-sync tree — skip regenerable sub-directories
EOF

assert_exit_code 0 \
    "TM_EXCLUSIONS_EXTRA_CONF valid file — script exits 0" \
    env HOME="${EXTRA_HOME}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${EXTRA_DEFAULT}" \
        TM_EXCLUSIONS_EXTRA_CONF="${EXTRA_CONF}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run

assert_output_contains "PRUNE  ${EXTRA_HOME}/FakeDropbox (scan skipped, not an exclusion)" \
    "TM_EXCLUSIONS_EXTRA_CONF prune rule is applied (prune message emitted)" \
    env HOME="${EXTRA_HOME}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${EXTRA_DEFAULT}" \
        TM_EXCLUSIONS_EXTRA_CONF="${EXTRA_CONF}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run

# Test: missing file → script does NOT abort, warns on stderr
MISSING_CONF="${EXTRA_HOME}/does-not-exist.conf"

assert_exit_code 0 \
    "TM_EXCLUSIONS_EXTRA_CONF missing file — script exits 0 (does not abort)" \
    env HOME="${EXTRA_HOME}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${EXTRA_DEFAULT}" \
        TM_EXCLUSIONS_EXTRA_CONF="${MISSING_CONF}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run

EXTRA_WARN_STDERR="$(env HOME="${EXTRA_HOME}" \
    TM_EXCLUSIONS_DEFAULT_CONF="${EXTRA_DEFAULT}" \
    TM_EXCLUSIONS_EXTRA_CONF="${MISSING_CONF}" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 1>/dev/null || true)"
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "Warning:.*TM_EXCLUSIONS_EXTRA_CONF" <<<"${EXTRA_WARN_STDERR}"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b TM_EXCLUSIONS_EXTRA_CONF missing file prints warning to stderr\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b TM_EXCLUSIONS_EXTRA_CONF missing file should print warning\n' "$RED" "$NC"
fi

assert_output_not_contains "TM_EXCLUSIONS_EXTRA_CONF" \
    "no warning when extra conf not set" \
    env -u TM_EXCLUSIONS_EXTRA_CONF HOME="${EXTRA_HOME}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${EXTRA_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run

# Test: directory path → -r passes but -f fails → must warn (not silently no-op)
DIR_AS_CONF="${EXTRA_HOME}/some-dir"
mkdir -p "${DIR_AS_CONF}"

assert_exit_code 0 \
    "TM_EXCLUSIONS_EXTRA_CONF is a directory — script exits 0" \
    env HOME="${EXTRA_HOME}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${EXTRA_DEFAULT}" \
        TM_EXCLUSIONS_EXTRA_CONF="${DIR_AS_CONF}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run

DIR_WARN_STDERR="$(env HOME="${EXTRA_HOME}" \
    TM_EXCLUSIONS_DEFAULT_CONF="${EXTRA_DEFAULT}" \
    TM_EXCLUSIONS_EXTRA_CONF="${DIR_AS_CONF}" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 1>/dev/null || true)"
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "Warning:.*TM_EXCLUSIONS_EXTRA_CONF" <<<"${DIR_WARN_STDERR}"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b TM_EXCLUSIONS_EXTRA_CONF directory path prints warning to stderr\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b TM_EXCLUSIONS_EXTRA_CONF directory path should print warning\n' "$RED" "$NC"
fi

rm -rf "${EXTRA_HOME}"

# ---- Report destination settings (#52) ----
echo ""
echo "--- setting|report_path / desktop_report (#52) ---"

REPSET_HOME="$(mktemp -d "${TEST_HOME}/report-setting.XXXXXX")"
REPSET_DEFAULT="${REPSET_HOME}/default.conf"
cat > "${REPSET_DEFAULT}" << 'EOF'
path|/tmp/tm_exclusions_report_setting_path|smoke report setting
EOF
mkdir -p "${REPSET_HOME}/.config/tm_exclusions" "${REPSET_HOME}/Desktop" "${REPSET_HOME}/Documents"

# Primary report file from config (tilde expansion)
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|report_path|~/Documents/from-config.txt
EOF

assert_exit_code 0 \
    "setting|report_path dry-run exits 0" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF \
        HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run

TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${REPSET_HOME}/Documents/from-config.txt" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b setting|report_path writes configured file\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b setting|report_path did not write ~/Documents/from-config.txt\n' "$RED" "$NC"
fi

TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${REPSET_HOME}/.config/tm_exclusions/last_report.txt" ]]; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b setting|report_path should not write the built-in last_report.txt\n' "$RED" "$NC"
else
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b setting|report_path does not write built-in last_report.txt\n' "$GREEN" "$NC"
fi

# $HOME expansion in report_path value
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|report_path|$HOME/Documents/from-home-token.txt
EOF
assert_exit_code 0 \
    "setting|report_path with \$HOME token exits 0" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF \
        HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run
TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${REPSET_HOME}/Documents/from-home-token.txt" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b setting|report_path expands \$HOME in value\n" "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b setting|report_path \$HOME expansion missing file\n" "$RED" "$NC"
fi

# Env TM_EXCLUSIONS_REPORT overrides config report_path
ENV_REPORT="${REPSET_HOME}/from-env.txt"
rm -f "${REPSET_HOME}/Documents/from-config.txt"
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|report_path|~/Documents/from-config.txt
EOF
assert_exit_code 0 \
    "TM_EXCLUSIONS_REPORT overrides setting|report_path" \
    env HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        TM_EXCLUSIONS_REPORT="${ENV_REPORT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run
TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${ENV_REPORT}" && ! -f "${REPSET_HOME}/Documents/from-config.txt" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b TM_EXCLUSIONS_REPORT overrides setting|report_path\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b env report override: env=%s config=%s\n' "$RED" "$NC" \
        "$( [[ -f "${ENV_REPORT}" ]] && echo yes || echo no )" \
        "$( [[ -f "${REPSET_HOME}/Documents/from-config.txt" ]] && echo yes || echo no )"
fi

# desktop_report true without CLI/env
DESK_COPY="${REPSET_HOME}/Desktop/tm-exclusions_last_report.txt"
rm -f "${DESK_COPY}"
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|desktop_report|true
EOF
assert_exit_code 0 \
    "setting|desktop_report|true dry-run exits 0" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF -u TM_EXCLUSIONS_REPORT_DESKTOP \
        HOME="${REPSET_HOME}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run
TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${DESK_COPY}" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b setting|desktop_report|true writes Desktop copy\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b setting|desktop_report|true Desktop copy missing\n' "$RED" "$NC"
fi

# Env 0 overrides config true
rm -f "${DESK_COPY}"
assert_exit_code 0 \
    "TM_EXCLUSIONS_REPORT_DESKTOP=0 overrides setting|desktop_report|true" \
    env HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        TM_EXCLUSIONS_REPORT_DESKTOP=0 \
        bash "$TM_EXCLUSIONS" --verbose --dry-run
TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${DESK_COPY}" ]]; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b env=0 should suppress Desktop copy from config\n' "$RED" "$NC"
else
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b TM_EXCLUSIONS_REPORT_DESKTOP=0 overrides config desktop_report\n' "$GREEN" "$NC"
fi

# CLI flag overrides config false
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|desktop_report|false
EOF
rm -f "${DESK_COPY}"
assert_exit_code 0 \
    "--desktop-report overrides setting|desktop_report|false" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF -u TM_EXCLUSIONS_REPORT_DESKTOP \
        HOME="${REPSET_HOME}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --desktop-report --dry-run
TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${DESK_COPY}" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b --desktop-report overrides setting|desktop_report|false\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b CLI --desktop-report should write Desktop copy\n' "$RED" "$NC"
fi

# Extra conf setting last-wins over custom.conf
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|desktop_report|true
EOF
EXTRA_SET="${REPSET_HOME}/extra.conf"
cat > "${EXTRA_SET}" << 'EOF'
setting|desktop_report|false
EOF
rm -f "${DESK_COPY}"
assert_exit_code 0 \
    "later extra conf setting|desktop_report|false wins" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_REPORT_DESKTOP HOME="${REPSET_HOME}" \
        TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        TM_EXCLUSIONS_EXTRA_CONF="${EXTRA_SET}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run
TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${DESK_COPY}" ]]; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b extra conf desktop_report false should win over custom.conf true\n' "$RED" "$NC"
else
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b extra conf setting last-wins over custom.conf\n' "$GREEN" "$NC"
fi

# Report write failures warn without claiming success
: > "${REPSET_HOME}/blocked"
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|report_path|~/blocked/report.txt
EOF
WRITE_FAIL_OUT="${REPSET_HOME}/write-fail.out"
WRITE_FAIL_ERR="${REPSET_HOME}/write-fail.err"
TESTS_RUN=$((TESTS_RUN + 1))
if ! env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF HOME="${REPSET_HOME}" \
    TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run > "${WRITE_FAIL_OUT}" 2> "${WRITE_FAIL_ERR}"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b setting|report_path write failure exits non-zero\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b setting|report_path write failure exits 0\n' "$RED" "$NC"
fi
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "Could not save report to: ${REPSET_HOME}/blocked/report.txt" "${WRITE_FAIL_ERR}" \
    && ! grep -q "Report saved to: ${REPSET_HOME}/blocked/report.txt" "${WRITE_FAIL_OUT}"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b report write failure warns without success log\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b report write failure should warn and skip success log\n' "$RED" "$NC"
fi

# Two-field `setting|report_path` (no value) must not treat the key as a relative path
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|report_path
EOF
rm -f "${REPSET_HOME}/.config/tm_exclusions/last_report.txt" "${REPSET_HOME}/report_path"
MISSING_FIELD_ERR="${REPSET_HOME}/missing-field.err"
assert_exit_code 0 \
    "setting|report_path without value exits 0" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF \
        HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run
env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF \
    HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run >/dev/null 2>"${MISSING_FIELD_ERR}" || true
TESTS_RUN=$((TESTS_RUN + 1))
if grep -q "Empty report_path setting" "${MISSING_FIELD_ERR}" \
    && [[ -f "${REPSET_HOME}/.config/tm_exclusions/last_report.txt" ]] \
    && [[ ! -e "${REPSET_HOME}/report_path" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b setting|report_path without value warns and keeps default report\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b setting|report_path without value should warn and ignore\n' "$RED" "$NC"
fi

# Empty third field
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|report_path|
EOF
assert_output_contains "Empty report_path setting" \
    "setting|report_path| empty value warns" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF \
        HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run

# Invalid desktop_report value is ignored
rm -f "${DESK_COPY}"
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|desktop_report|maybe
EOF
assert_output_contains "Invalid desktop_report value" \
    "setting|desktop_report|maybe warns" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF -u TM_EXCLUSIONS_REPORT_DESKTOP \
        HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run
TESTS_RUN=$((TESTS_RUN + 1))
if [[ -f "${DESK_COPY}" ]]; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b invalid desktop_report should not write Desktop copy\n' "$RED" "$NC"
else
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b invalid desktop_report does not enable Desktop copy\n' "$GREEN" "$NC"
fi

# Unknown setting warns, still exits 0
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|not_a_real_key|zzz
EOF
assert_exit_code 0 \
    "unknown setting key exits 0" \
    env HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run
assert_output_contains "Unknown setting" \
    "unknown setting key warns" \
    env HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --verbose --dry-run

assert_output_contains "setting (report_path, desktop_report, scan_images, inventory)" \
    "--help mentions setting config type" \
    env HOME="${REPSET_HOME}" bash "$TM_EXCLUSIONS" --help

cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|report_path
EOF
assert_output_contains "report_path vide" \
    "--lang fr localizes empty report_path warning" \
    env -u TM_EXCLUSIONS_REPORT -u TM_EXCLUSIONS_EXTRA_CONF \
        HOME="${REPSET_HOME}" TM_EXCLUSIONS_DEFAULT_CONF="${REPSET_DEFAULT}" \
        bash "$TM_EXCLUSIONS" --lang fr --dry-run

# --list shows setting lines
cat > "${REPSET_HOME}/.config/tm_exclusions/custom.conf" << 'EOF'
setting|report_path|~/Documents/from-config.txt
EOF
assert_output_contains "setting|report_path" \
    "--list shows setting|report_path line" \
    env HOME="${REPSET_HOME}" bash "$TM_EXCLUSIONS" --list

rm -rf "${REPSET_HOME}"

# ---- Locale loading (#16) ----
echo ""
echo "--- Locale loading (#16) ---"

# TM_EXCLUSIONS_LOCALES_DIR is deliberately ignored when running as root, so that
# `sudo -E` cannot make the script source an attacker-controlled locale file
# (see resolve_locales_dir). The expected outcome therefore depends on the EUID.
LOCALE_MISSING_STDERR="$(env TM_EXCLUSIONS_LOCALES_DIR=/nonexistent \
    bash "$TM_EXCLUSIONS" --lang en --help 2>&1 1>/dev/null || true)"
LOCALE_EXIT=0
env TM_EXCLUSIONS_LOCALES_DIR=/nonexistent bash "$TM_EXCLUSIONS" --lang en --help >/dev/null 2>&1 || LOCALE_EXIT=$?

TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${EUID}" -eq 0 ]]; then
    # As root: the override must be ignored and the bundled locales used instead.
    if [[ "${LOCALE_EXIT}" -eq 0 ]]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf '%b  PASS%b TM_EXCLUSIONS_LOCALES_DIR is ignored when running as root\n' "$GREEN" "$NC"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf '%b  FAIL%b TM_EXCLUSIONS_LOCALES_DIR should be ignored as root (exit: %s)\n' "$RED" "$NC" "${LOCALE_EXIT}"
    fi
else
    if [[ "${LOCALE_EXIT}" -ne 0 ]]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf '%b  PASS%b TM_EXCLUSIONS_LOCALES_DIR=/nonexistent exits non-zero\n' "$GREEN" "$NC"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf '%b  FAIL%b TM_EXCLUSIONS_LOCALES_DIR=/nonexistent should exit non-zero\n' "$RED" "$NC"
    fi
fi

TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${EUID}" -eq 0 ]]; then
    if [[ -z "${LOCALE_MISSING_STDERR}" ]]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf '%b  PASS%b ignored override as root produces no locale error\n' "$GREEN" "$NC"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf '%b  FAIL%b ignored override as root should be silent (got: %s)\n' "$RED" "$NC" "${LOCALE_MISSING_STDERR}"
    fi
elif grep -q "locale files not found" <<<"${LOCALE_MISSING_STDERR}"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b missing locales dir prints clear error to stderr\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b missing locales dir should print clear error to stderr (got: %s)\n' "$RED" "$NC" "${LOCALE_MISSING_STDERR}"
fi

# Test: TM_EXCLUSIONS_LOCALES_DIR=<repo>/locales explicitly (env-var override works)
REPO_LOCALES_DIR="${SCRIPT_DIR}/locales"
assert_exit_code 0 \
    "TM_EXCLUSIONS_LOCALES_DIR=<repo>/locales --lang en --help exits 0" \
    env TM_EXCLUSIONS_LOCALES_DIR="${REPO_LOCALES_DIR}" bash "$TM_EXCLUSIONS" --lang en --help

assert_output_contains "Usage:" \
    "TM_EXCLUSIONS_LOCALES_DIR env-var override loads English locale" \
    env TM_EXCLUSIONS_LOCALES_DIR="${REPO_LOCALES_DIR}" bash "$TM_EXCLUSIONS" --lang en --help

assert_exit_code 0 \
    "TM_EXCLUSIONS_LOCALES_DIR=<repo>/locales --lang fr --help exits 0" \
    env TM_EXCLUSIONS_LOCALES_DIR="${REPO_LOCALES_DIR}" bash "$TM_EXCLUSIONS" --lang fr --help

assert_output_contains "Utilisation" \
    "TM_EXCLUSIONS_LOCALES_DIR env-var override loads French locale" \
    env TM_EXCLUSIONS_LOCALES_DIR="${REPO_LOCALES_DIR}" bash "$TM_EXCLUSIONS" --lang fr --help
# ---- Temporary file cleanup and signal trap ----
echo ""
echo "--- Temporary file cleanup and signal trap ---"

CLEANUP_DIR="$(mktemp -d "${TEST_HOME}/cleanup-test.XXXXXX")"
TMP_HOLD="${CLEANUP_DIR}/tmp"
mkdir -p "${TMP_HOLD}"

# Normal run leaves no temp files in TMPDIR
env TMPDIR="${TMP_HOLD}" bash "$TM_EXCLUSIONS" --verbose --dry-run >/dev/null 2>&1
REMAINING_TMP=$(find "${TMP_HOLD}" -name 'tm_exc_*' 2>/dev/null | wc -l | tr -d ' ')
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${REMAINING_TMP}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b no temp files leaked in TMPDIR after normal run\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b %d temp files leaked in TMPDIR after normal run\n' "$RED" "$NC" "${REMAINING_TMP}"
fi

# Signal trap (SIGTERM) removes registered temp files and terminates
SIG_TMP_FILE="${TMP_HOLD}/tm_exc_signal_test.tmp"
touch "${SIG_TMP_FILE}"

# The handler must re-raise SIGTERM after cleanup (POSIX exit status 128+15=143),
# not just remove the temp file, so a re-raise regression is caught even though
# the file-removal path alone would still pass.
# Exit 143 is also what an unarmed `kill -TERM` yields, so the handler functions
# are loaded from a file and verified (exit 97 if missing) before the signal.
SIG_FUNCS="${TEST_HOME}/signal_functions.sh"
sed -n \
    -e "/^sudo_keepalive_stop()/,/^}/p" \
    -e "/^register_tmp_file()/,/^}/p" \
    -e "/^cleanup_tmp_files()/,/^}/p" \
    -e "/^clear_progress()/,/^}/p" \
    -e "/^cleanup()/,/^}/p" \
    -e "/^on_signal()/,/^}/p" \
    "$TM_EXCLUSIONS" > "$SIG_FUNCS"
# shellcheck disable=SC2016
assert_exit_code 143 "signal handler re-raises SIGTERM (exit 143)" \
    bash -c '
source "$1"
declare -F register_tmp_file cleanup on_signal >/dev/null || exit 97
TMP_FILES=""
UI_PROGRESS=0
register_tmp_file "$2"
trap "cleanup" EXIT
trap "on_signal TERM" TERM
kill -TERM $$
exit 0 # not the last command of `bash -c`: Bash 3.2 then exits 0 instead of 143
' _ "${SIG_FUNCS}" "${SIG_TMP_FILE}"

TESTS_RUN=$((TESTS_RUN + 1))
if [[ ! -e "${SIG_TMP_FILE}" ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b signal handler removes registered temp files on SIGTERM\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b registered temp file was not cleaned up on SIGTERM\n' "$RED" "$NC"
fi

rm -rf "${CLEANUP_DIR}"
# ---- Auto-prune .bak / .old shadow copies (#25) ----
echo ""
echo "--- Auto-prune .bak/.old shadow copies (#25) ---"

BAK_HOME="$(mktemp -d "${TEST_HOME}/bak-test.XXXXXX")"
# Fake catalog tool directory and its .bak shadow copy with a matchable sub-path
mkdir -p "${BAK_HOME}/.faketool"
mkdir -p "${BAK_HOME}/.faketool.bak/install/cache/dist"
# An unrelated .bak tree that has NO matching catalog path|~/random entry
mkdir -p "${BAK_HOME}/random.bak/some/dist"
BAK_CONF="${BAK_HOME}/bak-test.conf"
cat > "${BAK_CONF}" << EOF
path|${BAK_HOME}/.faketool|Fake tool directory
pattern|dist|dist directories
EOF

BAK_OUT="$(env HOME="${BAK_HOME}" \
               TM_EXCLUSIONS_DEFAULT_CONF="${BAK_CONF}" \
               bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1 || true)"

# Test A (positive): .faketool itself must be processed as a static path
BAK_STATIC_HITS=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:|DRY-RUN.*Applying exclusion:|\[DRY-RUN\]).*\.faketool$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${BAK_STATIC_HITS}" -ge 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b .faketool static path is processed\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b .faketool static path was not processed (got %d hits)\n' "$RED" "$NC" "${BAK_STATIC_HITS}"
fi

# Test B (negative): .faketool.bak/install/cache/dist must NOT appear as an exclusion
BAK_SHADOW_HITS=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*\.faketool\.bak" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${BAK_SHADOW_HITS}" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b .faketool.bak shadow copy is pruned (not excluded)\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b .faketool.bak shadow copy was excluded (%d hit(s))\n' "$RED" "$NC" "${BAK_SHADOW_HITS}"
fi

# Test C: random.bak/some/dist (no catalog entry for ~/random) IS processed normally
BAK_RANDOM_HITS=$(printf '%s\n' "${BAK_OUT}" | grep -cE "(Applying exclusion:|Already excluded:).*random\.bak/some/dist$" || true)
TESTS_RUN=$((TESTS_RUN + 1))
if [[ "${BAK_RANDOM_HITS}" -ge 1 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b random.bak (no catalog entry) is still scanned normally\n' "$GREEN" "$NC"
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b random.bak should be scanned normally (got %d hits)\n' "$RED" "$NC" "${BAK_RANDOM_HITS}"
fi

rm -rf "${BAK_HOME}"

# ---- Selective Application Support caches (#53) ----
echo ""
echo "--- Application Support caches (#53) ---"

# Path globs expand to concrete directories; unmatched globs are dropped.
GLOB_HOME="$(mktemp -d)"
mkdir -p "${GLOB_HOME}/Library/Application Support/FakeIDE/v1/plugins"
mkdir -p "${GLOB_HOME}/Library/Application Support/FakeIDE/v2/plugins"
mkdir -p "${GLOB_HOME}/Library/Application Support/FakeIDE/v1/options"
GLOB_CONF="${GLOB_HOME}/glob-default.conf"
cat > "${GLOB_CONF}" << 'EOF'
path|$HOME/Library/Application Support/FakeIDE/*/plugins|glob expansion smoke
EOF
GLOB_OUT="$(env HOME="${GLOB_HOME}" \
    TM_EXCLUSIONS_DEFAULT_CONF="${GLOB_CONF}" \
    bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1)" || true

assert_output_contains "${GLOB_HOME}/Library/Application Support/FakeIDE/v1/plugins" \
    "path glob expands JetBrains-style */plugins (v1)" \
    printf '%s\n' "$GLOB_OUT"

assert_output_contains "${GLOB_HOME}/Library/Application Support/FakeIDE/v2/plugins" \
    "path glob expands JetBrains-style */plugins (v2)" \
    printf '%s\n' "$GLOB_OUT"

TESTS_RUN=$((TESTS_RUN + 1))
if grep -Fq "WOULD ${GLOB_HOME}/Library/Application Support/FakeIDE/*/plugins" <<<"${GLOB_OUT}"; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b unmatched/literal path glob leaked to output\n' "$RED" "$NC"
else
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b path glob does not leak a literal */plugins target\n' "$GREEN" "$NC"
fi

TESTS_RUN=$((TESTS_RUN + 1))
if grep -Fq "WOULD ${GLOB_HOME}/Library/Application Support/FakeIDE/v1/options [" <<<"${GLOB_OUT}"; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '%b  FAIL%b glob must not exclude sibling options/ (user settings)\n' "$RED" "$NC"
else
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '%b  PASS%b path glob does not exclude sibling options/ settings\n' "$GREEN" "$NC"
fi
rm -rf "${GLOB_HOME}"

# Default catalog: exclude known regenerable subdirs, keep settings/tokens.
AS_HOME="$(mktemp -d)"
mkdir -p "${AS_HOME}/Library/Application Support/Cursor/User/workspaceStorage"
mkdir -p "${AS_HOME}/Library/Application Support/Cursor/Cache"
printf '%s\n' '{}' > "${AS_HOME}/Library/Application Support/Cursor/User/settings.json"
mkdir -p "${AS_HOME}/Library/Application Support/JetBrains/IntelliJIdea2024.3/plugins"
mkdir -p "${AS_HOME}/Library/Application Support/JetBrains/IntelliJIdea2024.3/options"
mkdir -p "${AS_HOME}/Library/Application Support/Zed/languages"
mkdir -p "${AS_HOME}/Library/Application Support/discord/Cache"
mkdir -p "${AS_HOME}/Library/Application Support/auto-claude-ui/.venv"
mkdir -p "${AS_HOME}/Library/Application Support/auto-claude-ui/python-venv"
mkdir -p "${AS_HOME}/Library/Application Support/Antigravity/Code Cache"
mkdir -p "${AS_HOME}/Library/Application Support/Antigravity/GPUCache"
mkdir -p "${AS_HOME}/Library/Application Support/Antigravity/User"
printf '%s\n' '{}' > "${AS_HOME}/Library/Application Support/Antigravity/User/settings.json"
mkdir -p "${AS_HOME}/Library/Application Support/Antigravity IDE/Code Cache"
mkdir -p "${AS_HOME}/Library/Application Support/Antigravity IDE/GPUCache"
AS_OUT="$(env HOME="${AS_HOME}" bash "$TM_EXCLUSIONS" --verbose --dry-run 2>&1)" || true

for as_path in \
    "${AS_HOME}/Library/Application Support/Cursor/Cache" \
    "${AS_HOME}/Library/Application Support/JetBrains/IntelliJIdea2024.3/plugins" \
    "${AS_HOME}/Library/Application Support/Zed/languages" \
    "${AS_HOME}/Library/Application Support/discord/Cache" \
    "${AS_HOME}/Library/Application Support/auto-claude-ui/.venv" \
    "${AS_HOME}/Library/Application Support/auto-claude-ui/python-venv" \
    "${AS_HOME}/Library/Application Support/Antigravity/Code Cache" \
    "${AS_HOME}/Library/Application Support/Antigravity/GPUCache" \
    "${AS_HOME}/Library/Application Support/Antigravity IDE/Code Cache" \
    "${AS_HOME}/Library/Application Support/Antigravity IDE/GPUCache"
do
    TESTS_RUN=$((TESTS_RUN + 1))
    if grep -Fq "WOULD ${as_path} [" <<< "${AS_OUT}"; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf '%b  PASS%b dry-run would exclude %s\n' "$GREEN" "$NC" "${as_path#"${AS_HOME}"/}"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf '%b  FAIL%b dry-run did not exclude %s\n' "$RED" "$NC" "${as_path#"${AS_HOME}"/}"
    fi
done

for as_keep in \
    "${AS_HOME}/Library/Application Support/Cursor/User/workspaceStorage" \
    "${AS_HOME}/Library/Application Support/Cursor" \
    "${AS_HOME}/Library/Application Support/Cursor/User" \
    "${AS_HOME}/Library/Application Support/Cursor/User/settings.json" \
    "${AS_HOME}/Library/Application Support/JetBrains/IntelliJIdea2024.3/options" \
    "${AS_HOME}/Library/Application Support/discord" \
    "${AS_HOME}/Library/Application Support/auto-claude-ui" \
    "${AS_HOME}/Library/Application Support/Zed" \
    "${AS_HOME}/Library/Application Support/Antigravity" \
    "${AS_HOME}/Library/Application Support/Antigravity/User" \
    "${AS_HOME}/Library/Application Support/Antigravity/User/settings.json" \
    "${AS_HOME}/Library/Application Support/Antigravity IDE"
do
    TESTS_RUN=$((TESTS_RUN + 1))
    if grep -Fq "WOULD ${as_keep} [" <<< "${AS_OUT}"; then
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf '%b  FAIL%b must not exclude settings/parent path %s\n' "$RED" "$NC" "${as_keep#"${AS_HOME}"/}"
    else
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf '%b  PASS%b keeps settings/parent %s\n' "$GREEN" "$NC" "${as_keep#"${AS_HOME}"/}"
    fi
done
rm -rf "${AS_HOME}"

# ---- Terminal presentation (no Time Machine operations) ----
# Source definitions only, then exercise the same renderer used by the CLI.
# shellcheck disable=SC2016
assert_exit_code 0 "terminal progress, plain logs, quiet and bilingual summary" \
    bash -c '
set -euo pipefail
source "$1"
declare -F progress_start ui_summary >/dev/null
source "$2/locales/en.sh"
declare_i18n_en
init_ui
[[ "$UI" -eq 0 ]] # redirected stdout must stay plain
UI=1
UI_CYAN=$(printf "\033[36m")
UI_RESET=$(printf "\033[0m")
UI_HEADING=$(printf "\033[1;35m")
ui_section "📁" "Section" > "$3/heading"
ui_category "Category" >> "$3/heading"
grep -Fq "$UI_HEADING  ━━ 📁  Section$UI_RESET" "$3/heading"
grep -Fq "${UI_HEADING}══ Category ══$UI_RESET" "$3/heading"
progress_start "$(printf "one\ntwo")" > "$3/progress"
progress_step >> "$3/progress"
start_activity "Measuring" > "$3/counted-activity"
sleep 2
clear_progress >/dev/null
grep -Eq "50%  1/2.*Measuring.*[1-9]s" "$3/counted-activity"
SCAN_COLUMNS=22
progress_draw >/dev/null
start_activity "Measuring directory" > "$3/narrow"
sleep 2
clear_progress >/dev/null
grep -Eq "50%.*[1-9]s .*ry" "$3/narrow"
SCAN_COLUMNS=80
# The stage stays whole and the path keeps its end (the folder being measured).
long_path="$HOME/Library/Caches/a/rather/long/folder/name/uv"
start_activity "Mesure du dossier" "$long_path" > "$3/fit-activity"
clear_progress >/dev/null
grep -Fq "Mesure du dossier …" "$3/fit-activity"
grep -Fq "folder/name/uv" "$3/fit-activity"
# Too narrow for the stage: the end of the path is still shown.
SCAN_COLUMNS=40
start_activity "Mesure du dossier" "$long_path" > "$3/fit-narrow"
clear_progress >/dev/null
grep -Fq "…" "$3/fit-narrow"
grep -Fq "name/uv" "$3/fit-narrow"
# Many non-ASCII characters before the tail must not empty the line.
SCAN_COLUMNS=80
accents=""
for ((i=0; i<60; i++)); do accents="${accents}é"; done
start_activity "Mesure du dossier" "/$accents/folder/name/uv" > "$3/fit-accents"
clear_progress >/dev/null
grep -Fq "Mesure du dossier …" "$3/fit-accents"
grep -Fq "folder/name/uv" "$3/fit-accents"
# Wide characters at the end of the path: keep as many as fit, never none
# (UTF-8 locale; the suite itself runs in C).
for utf8 in C.UTF-8 en_US.UTF-8; do
    LC_ALL=$utf8 bash -c "probe=é; (( \${#probe} == 1 ))" 2>/dev/null || continue
    LC_ALL=$utf8 bash -c "set -eu; source \"\$1\"
        fit_tail /x/東京東京東京東京 8; [[ \$FIT_TAIL = 東京東京 ]]
        fit_tail /x/東京東京東京東京 9; [[ \$FIT_TAIL = 東京東京 ]]" _ "$1"
    break
done
fit_tail "abc" 0
[[ -z "$FIT_TAIL" ]]
# A byte locale (C) never cuts a UTF-8 character in two.
fit_tail "/x/東京東京" 7
[[ "$FIT_TAIL" = "京" ]]
SCAN_COLUMNS=40
# A width that cannot be read (stdout is a file) keeps the last known one.
UI_COLUMNS_AT=-1
prepare_status
[[ "$SCAN_COLUMNS" -eq 40 ]]
SCAN_COLUMNS=80
progress_step >> "$3/progress"
grep -q "100%  2/2" "$3/progress"
[[ "$UI_PROGRESS" -eq 0 ]]
progress_start "" > "$3/empty"
[[ ! -s "$3/empty" ]]
exec 5>"$3/debug"
DEBUG_LOG_FD=1
log_info "literal %s \\ path" > "$3/styled"
[[ "$(cat "$3/debug")" = "literal %s \\ path" ]]
[[ "$(cat "$3/styled")" == *"$UI_RESET"* ]]
QUIET=1
log_info "hidden" > "$3/quiet"
[[ ! -s "$3/quiet" ]]
QUIET=0
ui_summary "$MSG_REPORT_WOULD_EXCLUDE" > "$3/summary"
grep -q "Summary" "$3/summary"
source "$2/locales/fr.sh"
declare_i18n_fr
ui_summary "$MSG_REPORT_WOULD_EXCLUDE" > "$3/summary"
grep -q "Bilan" "$3/summary"
' _ "$TM_FUNCS" "$SCRIPT_DIR" "$TEST_HOME"

# ---- Live discovery: same traversal and candidates, single-line status ----
# shellcheck disable=SC2016
assert_exit_code 0 "live discovery preserves candidates, pruning and cap" \
    bash -c 'set -euo pipefail
source "$1"
declare -F collect_post_scan_paths >/dev/null
source "$2/locales/en.sh"
declare_i18n_en
CONF_SCAN_IMAGES=1
HOME="$3/discovery"
mkdir -p "$HOME/cache" "$HOME/project with spaces/subdir" \
    "$HOME/disk.sparsebundle/hidden.sparsebundle" \
    "$HOME/Library/Mobile Documents/cloud.sparsebundle"
dd if=/dev/zero of="$HOME/large.img" bs=1 count=0 seek=537919488 2>/dev/null
touch "$HOME/small.img"
brew() { printf "%s\n" "$HOME/cache"; }
tput() { printf "60\n"; }
collect_post_scan_paths > "$3/plain-discovery"
[[ ! -s "$3/plain-discovery" ]]
expected="$EXTRA_PATHS"
[[ "$expected" == *"$HOME/large.img"* && "$expected" == *"$HOME/disk.sparsebundle"* ]]
[[ "$expected" != *hidden* && "$expected" != *cloud* && "$expected" != *small.img* ]]
UI=1
collect_post_scan_paths > "$3/live-discovery"
[[ "$EXTRA_PATHS" = "$expected" && "$UI_PROGRESS" -eq 0 ]]
grep -q "project with spaces/subdir" "$3/live-discovery"
[[ "$(wc -l < "$3/live-discovery" | tr -d " ")" = 0 ]]
printf "%s\n" "$HOME/repo/node_modules" > "$3/scan-results"
start_activity "$MSG_SCANNING" "$HOME" "$3/scan-results" > "$3/activity"
sleep 2
clear_progress > /dev/null
[[ -z "$UI_ACTIVITY_PID" && "$UI_PROGRESS" -eq 0 ]]
grep -q "Last match ~/repo/node_modules" "$3/activity"
grep -Eq "[1-9][0-9]*s" "$3/activity"
UI=0
start_activity "$MSG_UI_MEASURE" > "$3/activity-plain"
[[ ! -s "$3/activity-plain" && -z "$UI_ACTIVITY_PID" ]]
UI=1
SCAN_COLUMNS=22
show_scan_path "$HOME/repo/node_modules" "1s · Last match " "1s " > "$3/narrow-match"
grep -q "1s .*ules" "$3/narrow-match"
SCAN_COLUMNS=15
show_scan_path "$HOME/repo/node_modules" "1s · Last match " "1s " > "$3/tiny-match"
grep -q "1s" "$3/tiny-match"
SCAN_COLUMNS=30
show_scan_path "$HOME/a very long directory name/with-tail" > "$3/short-discovery"
grep -q "with-tail" "$3/short-discovery"
frame=$(cat "$3/short-discovery")
begin=$(printf "\r\033[2K\033[?7l")
end=$(printf "\r\033[?7h")
[[ "$frame" == "$begin"*"$end" ]]
visible=${frame#"$begin"}
visible=${visible%"$end"}
[[ ${#visible} -lt 30 ]]
clear_progress > /dev/null
UI=0
for ((i=0; i<55; i++)); do mkdir "$HOME/image-$i.sparsebundle"; done
collect_post_scan_paths > "$3/plain-discovery"
[[ "$(printf "%s\n" "$EXTRA_PATHS" | wc -l | tr -d " ")" = 51 ]]
[[ ! -s "$3/plain-discovery" ]]
' _ "$TM_FUNCS" "$SCRIPT_DIR" "$TEST_HOME"

# ---- Grouped console output (#24) ----
echo ""
echo "--- Grouped console output (#24) ---"
BATCH_HOME="$TEST_HOME/batch-home"
BATCH_BIN="$TEST_HOME/batch-bin"
mkdir -p "$BATCH_HOME/.config/tm_exclusions" "$BATCH_BIN" \
    "$BATCH_HOME/Git/repo one/packages/a/node_modules" \
    "$BATCH_HOME/Git/repo one/packages/b/node_modules" \
    "$BATCH_HOME/Git/repo-extra/node_modules" \
    "$BATCH_HOME/.tool/a/dist" "$BATCH_HOME/.tool/b/dist" \
    "$BATCH_HOME/.tool/pruned/a/dist" "$BATCH_HOME/.tool/pruned/b/dist" \
    "$BATCH_HOME/.tool/pruned2/a/dist" \
    "$BATCH_HOME/already/cache"
: > "$BATCH_HOME/.config/tm_exclusions/custom.conf"
cat > "$BATCH_HOME/rules" <<'CONF'
path|$HOME/missing-one|missing cache one
path|$HOME/missing-two|missing cache two
path|$HOME/already/cache|existing exclusion
pattern|node_modules|dependencies
pattern|dist|build output
prune|$HOME/.tool/pruned|skip archived build output
prune|$HOME/.tool/pruned2|skip second archived build output
CONF
cat > "$BATCH_BIN/tmutil" <<'STUB'
#!/bin/sh
case "$1" in
    isexcluded)
        [ "${BATCH_STATUS_FAIL:-0}" != 1 ] || exit 1
        case "$2" in
            */already/cache) printf '[Excluded] %s\n' "$2" ;;
            */system-cache)
                if [ "${BATCH_SYSTEM_EXCLUDED:-0}" = 1 ]; then
                    printf '[Excluded] %s\n' "$2"
                else
                    printf '[Included] %s\n' "$2"
                fi ;;
            *) printf '[Included] %s\n' "$2" ;;
        esac ;;
esac
exit 0
STUB
cat > "$BATCH_BIN/sudo" <<'STUB'
#!/bin/sh
touch "$HOME/sudo-called"
exit 1
STUB
chmod +x "$BATCH_BIN/"*
BATCH_ENV=(env HOME="$BATCH_HOME" PATH="$BATCH_BIN:$PATH"
    TM_EXCLUSIONS_DEFAULT_CONF="$BATCH_HOME/rules"
    TM_EXCLUSIONS_REPORT="$BATCH_HOME/report" TM_EXCLUSIONS_SKIP_DU=1)

batch_run() {
    local rc=0 out="$1"
    shift
    "${BATCH_ENV[@]}" bash "$TM_EXCLUSIONS" "$@" > "$out" 2>&1 || rc=$?
    assert_eq 0 "$rc" "batch CLI exits 0: $*"
}

batch_run "$BATCH_HOME/default" --dry-run
assert_file_contains "$BATCH_HOME/default" \
    "$BATCH_HOME/Git/repo one → [DRY-RUN] Would exclude: 2" \
    "workspace matches collapse into one natural-root summary"
assert_file_contains "$BATCH_HOME/default" \
    "$BATCH_HOME/Git/repo-extra → [DRY-RUN] Would exclude: 1" \
    "similarly named repositories remain separate groups"
assert_file_contains "$BATCH_HOME/default" \
    "$BATCH_HOME/.tool → [DRY-RUN] Would exclude: 2" \
    "hidden-tool matches collapse into one root summary"
assert_file_contains "$BATCH_HOME/default" "$BATCH_HOME/.tool → Pruned: 2" \
    "prune matches collapse into one counter per root"
assert_file_contains "$BATCH_HOME/default" 'Missing paths: 2 (paths: -v)' \
    "missing static paths collapse into one counter"
assert_file_contains "$BATCH_HOME/default" 'Already excluded: 1 (paths: -v)' \
    "already-excluded paths are counted without per-path noise"
assert_file_lacks_regex "$BATCH_HOME/default" \
    'packages/[ab]/node_modules|missing-(one|two)|already/cache|pruned/[ab]/dist|^Details:' \
    "default stdout does not leak detailed paths through the report"
assert_eq 1 "$(grep -Fc "$BATCH_HOME/Git/repo one →" "$BATCH_HOME/default")" \
    "one line represents all matches for a repository"
assert_file_contains "$BATCH_HOME/report" \
    "WOULD $BATCH_HOME/Git/repo one/packages/a/node_modules" \
    "saved report retains individual exclusions"
assert_file_contains "$BATCH_HOME/report" "SKIP  $BATCH_HOME/missing-one (not found)" \
    "saved report retains missing static paths"
assert_file_contains "$BATCH_HOME/report" "PRUNE  $BATCH_HOME/.tool/pruned (scan skipped, not an exclusion)" \
    "saved report retains one prune decision per zone (#13: nested matches are no longer visited)"
assert_file_contains "$BATCH_HOME/report" "OK    $BATCH_HOME/already/cache" \
    "saved report retains already-excluded paths"
assert_eq 2 "$(grep -c '^PRUNE ' "$BATCH_HOME/report")" \
    "each reached prune zone has one PRUNE detail"
assert_file_contains "$BATCH_HOME/report" 'Prune zones: 2' \
    "saved report counts prune zones separately"
assert_file_contains "$BATCH_HOME/default" 'Prune zones: 2' \
    "console counts prune zones separately"
assert_file_contains "$BATCH_HOME/report" 'Skipped: 2' \
    "prune decisions do not increase Skipped"
assert_file_contains "$BATCH_HOME/report" '── Prune zones ──' \
    "prune decisions have their own category"
# $0 is the awk record, not a shell variable.
# shellcheck disable=SC2016
assert_true "PRUNE details stay under their dedicated category" \
    awk '/^── / {category=$0} /^PRUNE / {if (category != "── Prune zones ──") exit 1}' "$BATCH_HOME/report"
assert_file_contains "$BATCH_HOME/report" \
    "prune|$BATCH_HOME/.tool/pruned | skip archived build output" \
    "prune detail retains the covering rule provenance"
assert_file_lacks_regex "$BATCH_HOME/report" '^SKIP .*pruned|Pruning \(skipping scan of\):' \
    "prune decisions no longer use SKIP or the colon-terminated label"
sed '/^Date:/d' "$BATCH_HOME/report" > "$BATCH_HOME/report-reference"

for BATCH_FLAG in -v --verbose; do
    batch_run "$BATCH_HOME/verbose" "$BATCH_FLAG" --dry-run
    assert_file_contains "$BATCH_HOME/verbose" \
        "[DRY-RUN] Applying exclusion: $BATCH_HOME/Git/repo one/packages/a/node_modules" \
        "$BATCH_FLAG restores individual application lines"
    assert_file_contains "$BATCH_HOME/verbose" "Path not found, skipping: $BATCH_HOME/missing-one" \
        "$BATCH_FLAG restores missing-path lines"
    assert_file_contains "$BATCH_HOME/verbose" "Already excluded: $BATCH_HOME/already/cache" \
        "$BATCH_FLAG restores already-excluded lines"
    assert_file_contains "$BATCH_HOME/verbose" "PRUNE  $BATCH_HOME/.tool/pruned (scan skipped, not an exclusion)" \
        "$BATCH_FLAG restores individual prune lines (one per zone, #13)"
    assert_file_lacks_regex "$BATCH_HOME/verbose" ' → ' "$BATCH_FLAG emits no grouped lines"
    sed '/^Date:/d' "$BATCH_HOME/report" > "$BATCH_HOME/report-current"
    assert_true "$BATCH_FLAG leaves saved report identical" \
        cmp -s "$BATCH_HOME/report-reference" "$BATCH_HOME/report-current"
done

batch_run "$BATCH_HOME/quiet" --quiet --dry-run
assert_file_lacks_regex "$BATCH_HOME/quiet" \
    '^  (Applying exclusion:|Path not found, skipping:|PRUNE  )| → ' \
    "quiet output suppresses both progress details and grouped lines"
sed '/^Date:/d' "$BATCH_HOME/report" > "$BATCH_HOME/report-current"
assert_true "quiet keeps the same full saved report" \
    cmp -s "$BATCH_HOME/report-reference" "$BATCH_HOME/report-current"
assert_file_contains "$BATCH_HOME/quiet" \
    "WOULD $BATCH_HOME/Git/repo one/packages/a/node_modules" \
    "quiet stdout still includes the full report"
batch_run "$BATCH_HOME/quiet-verbose" --verbose --quiet --dry-run
assert_file_lacks_regex "$BATCH_HOME/quiet-verbose" 'Applying exclusion:| → ' \
    "quiet takes precedence over verbose"

batch_run "$BATCH_HOME/french" --lang fr --dry-run
assert_file_contains "$BATCH_HOME/french" \
    "$BATCH_HOME/Git/repo one → [SIMULATION] Seraient exclus : 2" \
    "root summaries are localized in French"
assert_file_contains "$BATCH_HOME/french" 'Chemins absents : 2 (chemins : -v)' \
    "missing-path summary is localized in French"
assert_file_contains "$BATCH_HOME/french" "Zones d'élagage : 2" \
    "prune counter is localized in French"
assert_file_contains "$BATCH_HOME/report" "── Zones d'élagage ──" \
    "prune category is localized in French"
assert_file_contains "$BATCH_HOME/report" \
    "PRUNE  $BATCH_HOME/.tool/pruned (scan ignoré, aucune exclusion)" \
    "French PRUNE detail explains that no exclusion is applied"
batch_run "$BATCH_HOME/audit" --report-only
assert_file_contains "$BATCH_HOME/audit" \
    "$BATCH_HOME/Git/repo one → Paths not yet excluded (action needed): 2" \
    "report-only summarizes needed exclusions without simulation labels"
batch_run "$BATCH_HOME/apply"
assert_file_contains "$BATCH_HOME/apply" \
    "$BATCH_HOME/Git/repo one → Newly excluded: 2" \
    "apply mode summarizes successfully applied exclusions"

# A failed report save must not strand details behind an unusable file path.
touch "$BATCH_HOME/blocked"
BATCH_RC=0
"${BATCH_ENV[@]}" TM_EXCLUSIONS_REPORT="$BATCH_HOME/blocked/report" \
    bash "$TM_EXCLUSIONS" --dry-run > "$BATCH_HOME/write-fail-out" \
    2> "$BATCH_HOME/write-fail-err" || BATCH_RC=$?
assert_eq 1 "$BATCH_RC" "failed report save still exits nonzero"
assert_file_contains "$BATCH_HOME/write-fail-out" \
    "WOULD $BATCH_HOME/Git/repo one/packages/a/node_modules" \
    "failed report save falls back to full details on stdout"
assert_file_contains "$BATCH_HOME/write-fail-err" 'Could not save report to:' \
    "failed report save remains individually visible"

# Actionable errors stay on stderr even while ordinary output is grouped.
BATCH_RC=0
"${BATCH_ENV[@]}" BATCH_STATUS_FAIL=1 bash "$TM_EXCLUSIONS" --dry-run \
    > "$BATCH_HOME/errors-out" 2> "$BATCH_HOME/errors-err" || BATCH_RC=$?
assert_eq 1 "$BATCH_RC" "grouped status failures still exit nonzero"
assert_file_contains "$BATCH_HOME/errors-err" \
    "Unable to determine Time Machine exclusion status: $BATCH_HOME/already/cache" \
    "grouping keeps actionable errors on stderr"
# Siblings of the temporary HOME exercise the handling of paths outside $HOME on
# every OS. The route follows the write permission (see path_needs_privilege):
# a read-only directory needs `sudo tmutil … -p`, a writable one does not.
system_cache="$TEST_HOME/system-cache"
mkdir -p "$system_cache"
chmod 555 "$system_cache"
printf 'path|%s|system cache\n' "$system_cache" >> "$BATCH_HOME/rules"
batch_run "$BATCH_HOME/system-out" --report-only </dev/null
assert_file_contains "$BATCH_HOME/report" "NEED  $system_cache" "system path is inspected in report-only"
assert_true "report-only never invokes sudo" test ! -e "$BATCH_HOME/sudo-called"
BATCH_RC=0
"${BATCH_ENV[@]}" bash "$TM_EXCLUSIONS" --dry-run \
    < /dev/null > "$BATCH_HOME/system-dry-out" 2>&1 || BATCH_RC=$?
assert_eq 1 "$BATCH_RC" "system path dry run without sudo exits nonzero"
assert_file_contains "$BATCH_HOME/report" "BLOCKED " \
    "dry run predicts the privilege block of a read-only path outside \$HOME"
assert_file_lacks_regex "$BATCH_HOME/report" "^WOULD $system_cache" \
    "dry run does not plan a privilege-blocked path"
rm -f "$BATCH_HOME/sudo-called"
BATCH_RC=0
"${BATCH_ENV[@]}" bash "$TM_EXCLUSIONS" \
    < /dev/null > "$BATCH_HOME/system-out" 2> "$BATCH_HOME/system-err" || BATCH_RC=$?
assert_eq 1 "$BATCH_RC" "system writes without privileges still exit nonzero"
assert_file_contains "$BATCH_HOME/system-err" \
    "Skipping (non-interactive / no sudo cache) for system path: $system_cache" \
    "grouping keeps system-path skips individually visible"
assert_file_contains "$BATCH_HOME/report" "BLOCKED " \
    "a read-only path outside \$HOME stays privilege-blocked"
# A privilege block is counted as Blocked, not as an Error, yet still fails the run.
assert_file_contains "$BATCH_HOME/report" 'Errors: 0' \
    "privilege block does not increase the Errors count"
assert_file_contains "$BATCH_HOME/report" 'Blocked (privileges): 1' \
    "privilege block increases the Blocked count"
BATCH_RC=0
"${BATCH_ENV[@]}" bash "$TM_EXCLUSIONS" --lang fr \
    < /dev/null > "$BATCH_HOME/system-fr-out" 2> "$BATCH_HOME/system-fr-err" || BATCH_RC=$?
assert_eq 1 "$BATCH_RC" "a privilege block exits 1 in French"
assert_file_contains "$BATCH_HOME/report" 'Erreurs : 0' "a French report keeps Errors at zero"
assert_file_contains "$BATCH_HOME/report" 'Bloqués (privilèges) : 1' "a French report counts the privilege block"

size_lines='^(Excluded on disk \(total\)|New this run|Under blocked or failed rules \(upper bound\)):'
BATCH_RC=0
"${BATCH_ENV[@]}" TM_EXCLUSIONS_SKIP_DU=0 bash "$TM_EXCLUSIONS" --quiet \
    < /dev/null > "$BATCH_HOME/system-quiet-out" 2> "$BATCH_HOME/system-quiet-err" || BATCH_RC=$?
assert_eq 1 "$BATCH_RC" "quiet apply still exits 1 for a privilege block"
assert_eq 'Excluded on disk (total)' \
    "$(grep -E "$size_lines" "$BATCH_HOME/system-quiet-out" | cut -d: -f1)" \
    "quiet stdout keeps only the excluded-on-disk size line"
assert_eq 3 "$(grep -Ec "$size_lines" "$BATCH_HOME/report")" \
    "quiet apply keeps all three size lines in the saved report"

BATCH_RC=0
"${BATCH_ENV[@]}" TM_EXCLUSIONS_SKIP_DU=0 BATCH_SYSTEM_EXCLUDED=1 bash "$TM_EXCLUSIONS" --uninstall --quiet \
    < /dev/null > "$BATCH_HOME/system-uninstall-out" 2> "$BATCH_HOME/system-uninstall-err" || BATCH_RC=$?
assert_eq 1 "$BATCH_RC" "a privilege block during uninstall exits 1"
assert_file_contains "$BATCH_HOME/report" 'Errors: 0' "blocked uninstall keeps Errors at zero"
assert_file_contains "$BATCH_HOME/report" 'Blocked (privileges): 1' "uninstall counts the privilege block"
assert_file_lacks_regex "$BATCH_HOME/system-uninstall-out" "$size_lines" "quiet uninstall omits size lines on stdout"
assert_file_lacks_regex "$BATCH_HOME/report" "$size_lines" "quiet uninstall omits size lines in the saved report"
chmod 755 "$system_cache"

# ---- User-writable paths outside $HOME: attribute exclusion, no sudo ----
echo ""
echo "--- User-writable paths outside \$HOME ---"
# The stub records every tmutil call and keeps an exclusion state in files:
# "<path>" in $WR_STATE/attr for the extended attribute, in $WR_STATE/fixed for
# a fixed-path (-p) exclusion. The -p calls fail unless WR_ROOT=1, which only
# the sudo stub sets — as the real tmutil does without root. Like the real
# tmutil, isexcluded answers [Excluded] below an excluded directory. Setting the
# attribute fails on the path named by WR_ATTR_FAIL.
WR_HOME="$TEST_HOME/wr-home"
WR_BIN="$TEST_HOME/wr-bin"
WR_STATE="$TEST_HOME/wr-state"
WR_OUT="$TEST_HOME/wr-outside"
mkdir -p "$WR_HOME/.config/tm_exclusions" "$WR_BIN" "$WR_STATE" \
    "$WR_OUT/writable" "$WR_OUT/readonly" "$WR_OUT/legacy" \
    "$WR_OUT/tree/child" "$WR_OUT/noattr"
: > "$WR_HOME/.config/tm_exclusions/custom.conf"
: > "$WR_STATE/attr"; : > "$WR_STATE/fixed"; : > "$WR_STATE/calls"
cat > "$WR_BIN/tmutil" <<'STUB'
#!/bin/sh
printf '%s%s\n' "${WR_ROOT:+sudo }" "$*" >> "$WR_STATE/calls"
drop() { grep -vxF -- "$2" "$1" > "$1.tmp"; mv "$1.tmp" "$1"; }
case "$1" in
    isexcluded)
        state='[Included]'
        p="$2"
        while :; do
            if grep -qxF -- "$p" "$WR_STATE/attr" || grep -qxF -- "$p" "$WR_STATE/fixed"; then
                state='[Excluded]'
                break
            fi
            [ "$p" != / ] || break
            p="$(dirname "$p")"
        done
        printf '%s %s\n' "$state" "$2" ;;
    addexclusion)
        if [ "$2" = -p ]; then
            [ "${WR_ROOT:-0}" = 1 ] || exit 1
            printf '%s\n' "$3" >> "$WR_STATE/fixed"
        else
            [ "$2" != "${WR_ATTR_FAIL:-}" ] || exit 1
            printf '%s\n' "$2" >> "$WR_STATE/attr"
        fi ;;
    removeexclusion)
        if [ "$2" = -p ]; then
            [ "${WR_ROOT:-0}" = 1 ] || exit 1
            drop "$WR_STATE/fixed" "$3"
        else
            drop "$WR_STATE/attr" "$2"
        fi ;;
esac
exit 0
STUB
# WR_SUDO=1: passwordless sudo is available. Default: sudo needs a password.
# WR_SUDO=prompt / deny: no cached credentials; `sudo -v` stands for the
# terminal prompt (logged in sudo-prompts), answered or refused. An answered
# prompt caches the credentials for the rest of the run.
# WR_SUDO and WR_ATTR_FAIL are set as a prefix of one wr_run call.
cat > "$WR_BIN/sudo" <<'STUB'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$WR_STATE/sudo-calls"
case "${WR_SUDO:-0}" in
    1) ;;
    prompt|deny)
        if [ ! -e "$WR_STATE/sudo-cached" ]; then
            [ "$1" = -v ] || exit 1
            printf 'prompt\n' >> "$WR_STATE/sudo-prompts"
            [ "$WR_SUDO" = prompt ] || exit 1
            : > "$WR_STATE/sudo-cached"
        fi ;;
    *) exit 1 ;;
esac
case "$1" in
    -n|-v) exit 0 ;;
    tmutil) shift; WR_ROOT=1 exec tmutil "$@" ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$WR_BIN/"*
WR_ENV=(env HOME="$WR_HOME" PATH="$WR_BIN:$PATH" WR_STATE="$WR_STATE"
    TM_EXCLUSIONS_DEFAULT_CONF="$WR_HOME/rules"
    TM_EXCLUSIONS_REPORT="$WR_HOME/report" TM_EXCLUSIONS_SKIP_DU=1)
wr_run() {
    WR_RC=0
    "${WR_ENV[@]}" bash "$TM_EXCLUSIONS" "$@" < /dev/null \
        > "$WR_HOME/out" 2> "$WR_HOME/err" || WR_RC=$?
}
# Same run with stdin on a pseudo-terminal, as in an interactive shell. The
# processing loops read heredocs, so only the startup check can see it (#163).
# Sets WR_TTY=0 when no `script` variant can allocate one.
wr_tty_run() {
    WR_RC=0
    WR_TTY=1
    if script -qec true /dev/null >/dev/null 2>&1; then
        "${WR_ENV[@]}" script -qec "$(printf '%q ' bash "$TM_EXCLUSIONS" "$@")" /dev/null \
            < /dev/null > "$WR_HOME/out" 2> "$WR_HOME/err" || WR_RC=$?
    elif script -q /dev/null true < /dev/null >/dev/null 2>&1; then
        "${WR_ENV[@]}" script -q /dev/null bash "$TM_EXCLUSIONS" "$@" \
            < /dev/null > "$WR_HOME/out" 2> "$WR_HOME/err" || WR_RC=$?
    else
        WR_TTY=0
    fi
}
wr_sudo_reset() {
    rm -f "$WR_STATE/sudo-calls" "$WR_STATE/sudo-prompts" "$WR_STATE/sudo-cached"
}

# Use an existing root-owned path. All tmutil and sudo calls go to the stubs.
printf 'path|/usr/bin|system directory\n' > "$WR_HOME/rules"
for dry_run in --dry-run ""; do
    wr_run ${dry_run:+"$dry_run"}
    assert_eq 1 "$WR_RC" "system exclusion without sudo exits 1 (${dry_run:-apply})"
    assert_file_contains "$WR_HOME/report" 'Blocked (privileges): 1' \
        "system exclusion without sudo counts one block (${dry_run:-apply})"
    assert_file_lacks_regex "$WR_HOME/report" '^WOULD /usr/bin' \
        "blocked system exclusion is not planned (${dry_run:-apply})"
done
rm -f "$WR_STATE/sudo-calls"
WR_SUDO=1 wr_run --dry-run --verbose
assert_eq 0 "$WR_RC" "system exclusion dry run with sudo exits 0"
assert_file_contains "$WR_HOME/report" 'WOULD /usr/bin (sudo)' "system exclusion plan marks sudo"
assert_file_contains "$WR_HOME/out" '/usr/bin (sudo)' "system exclusion console marks sudo"

printf '/usr/bin\n' > "$WR_STATE/fixed"
wr_run --uninstall --dry-run
assert_eq 1 "$WR_RC" "system removal dry run without sudo exits 1"
assert_file_contains "$WR_HOME/report" 'Blocked (privileges): 1' "system removal plan counts one block"
assert_file_lacks_regex "$WR_HOME/report" '^WOULD_REMOVE /usr/bin' "blocked system removal is not planned"
WR_SUDO=1 wr_run --uninstall --dry-run --verbose
assert_eq 0 "$WR_RC" "system removal dry run with sudo exits 0"
assert_file_contains "$WR_HOME/report" 'WOULD_REMOVE /usr/bin (sudo)' "system removal plan marks sudo"
assert_file_contains "$WR_HOME/out" '/usr/bin (sudo)' "system removal console marks sudo"
assert_true "dry runs only probe sudo non-interactively" test -z "$(grep -vxF 'sudo -n true' "$WR_STATE/sudo-calls")"

# Interactive runs (#163): a terminal and no cached credentials. Two root-owned
# paths check that sudo prompts once for the whole run.
printf 'path|/usr/bin|system directory\npath|/usr/lib|system libraries\n' > "$WR_HOME/rules"
: > "$WR_STATE/fixed"; : > "$WR_STATE/calls"; wr_sudo_reset
WR_SUDO=prompt wr_tty_run --dry-run
if [[ "$WR_TTY" -eq 0 ]]; then
    test_skip pty "interactive sudo routing: no \`script\` command can allocate a terminal"
else
    assert_eq 0 "$WR_RC" "interactive dry run without a sudo cache exits 0"
    assert_file_contains "$WR_HOME/report" 'WOULD /usr/bin (sudo)' \
        "interactive dry run without a sudo cache plans the sudo route, as apply would prompt"
    assert_true "interactive dry run never prompts for sudo" test ! -e "$WR_STATE/sudo-prompts"
    assert_true "interactive dry run only probes sudo non-interactively" \
        test -z "$(grep -vxF 'sudo -n true' "$WR_STATE/sudo-calls")"

    wr_sudo_reset
    WR_SUDO=prompt wr_tty_run
    assert_eq 0 "$WR_RC" "interactive apply without a sudo cache exits 0 after the prompt"
    assert_file_contains "$WR_HOME/report" 'ADD   /usr/bin' \
        "interactive apply excludes a privileged path after the prompt"
    assert_file_contains "$WR_STATE/calls" 'sudo addexclusion -p /usr/bin' \
        "interactive apply takes the sudo tmutil addexclusion -p route"
    assert_file_contains "$WR_STATE/calls" 'sudo addexclusion -p /usr/lib' \
        "interactive apply reuses the credentials for the next privileged path"
    assert_eq 1 "$(wc -l < "$WR_STATE/sudo-prompts" | tr -d ' ')" \
        "interactive apply prompts for sudo once"

    : > "$WR_STATE/fixed"; : > "$WR_STATE/calls"; wr_sudo_reset
    WR_SUDO=deny wr_tty_run
    assert_eq 1 "$WR_RC" "interactive apply with a refused prompt exits 1"
    assert_file_contains "$WR_HOME/report" 'Blocked (privileges): 2' \
        "a refused prompt blocks the privileged paths"
    assert_eq 1 "$(wc -l < "$WR_STATE/sudo-prompts" | tr -d ' ')" \
        "a refused prompt is not asked again for the next path"
    assert_file_lacks_regex "$WR_STATE/calls" '^sudo ' "a refused prompt runs no privileged tmutil call"
fi
# No terminal and no cache (cron, launchd, CI): blocked, no prompt.
: > "$WR_STATE/fixed"; : > "$WR_STATE/calls"; wr_sudo_reset
WR_SUDO=prompt wr_run
assert_eq 1 "$WR_RC" "non-interactive apply without a sudo cache exits 1"
assert_file_contains "$WR_HOME/report" 'Blocked (privileges): 2' \
    "non-interactive apply without a sudo cache blocks the privileged paths"
assert_true "non-interactive apply never prompts for sudo" test ! -e "$WR_STATE/sudo-prompts"
wr_sudo_reset
: > "$WR_STATE/fixed"
: > "$WR_STATE/calls"
rm -f "$WR_STATE/sudo-calls"
printf 'path|%s|writable outside home\n' "$WR_OUT/writable" > "$WR_HOME/rules"

# Root can write everywhere, so `-w` cannot route there: root keeps the
# fixed-path route (see path_needs_privilege) and these cases do not apply.
if [[ "${EUID}" -eq 0 ]]; then
    test_skip root "user-writable routing outside \$HOME: every path is writable for root"
else
    wr_run
    assert_eq 0 "$WR_RC" "writable path outside \$HOME is excluded without privileges (exit 0)"
    assert_file_contains "$WR_HOME/report" "ADD   $WR_OUT/writable" \
        "writable path outside \$HOME is reported as added"
    assert_file_contains "$WR_STATE/calls" "addexclusion $WR_OUT/writable" \
        "writable path outside \$HOME uses plain tmutil addexclusion"
    assert_file_lacks_regex "$WR_STATE/calls" 'addexclusion -p' \
        "writable path outside \$HOME never uses the fixed-path flag"
    assert_true "writable path outside \$HOME never invokes sudo" \
        test ! -e "$WR_STATE/sudo-calls"

    wr_run
    assert_eq 0 "$WR_RC" "second run on an attribute exclusion exits 0"
    assert_file_contains "$WR_HOME/report" "OK    $WR_OUT/writable (already excluded)" \
        "attribute exclusion outside \$HOME is recognized as already excluded"

    wr_run --uninstall
    assert_eq 0 "$WR_RC" "uninstall of an attribute exclusion outside \$HOME exits 0"
    assert_file_contains "$WR_HOME/report" "REMOVE $WR_OUT/writable" \
        "uninstall removes the attribute exclusion outside \$HOME"
    assert_file_contains "$WR_STATE/calls" "removeexclusion $WR_OUT/writable" \
        "uninstall uses plain tmutil removeexclusion on a writable path"
    assert_true "uninstall of an attribute exclusion never invokes sudo" \
        test ! -e "$WR_STATE/sudo-calls"
    assert_true "attribute exclusion is gone after uninstall" test ! -s "$WR_STATE/attr"

    # Legacy: a fixed-path exclusion set with `sudo … -p` by an older version on
    # a path the user can write. Both kinds read as [Excluded].
    printf 'path|%s|legacy fixed-path exclusion\n' "$WR_OUT/legacy" > "$WR_HOME/rules"
    printf '%s\n' "$WR_OUT/legacy" > "$WR_STATE/fixed"
    wr_run
    assert_file_contains "$WR_HOME/report" "OK    $WR_OUT/legacy (already excluded)" \
        "fixed-path exclusion is recognized as already excluded"
    wr_run --uninstall
    assert_eq 1 "$WR_RC" "legacy fixed-path removal without sudo exits nonzero"
    assert_file_contains "$WR_HOME/report" "BLOCKED " \
        "legacy fixed-path removal without sudo is privilege-blocked, not silently kept"
    assert_file_contains "$WR_STATE/fixed" "$WR_OUT/legacy" \
        "legacy fixed-path exclusion is untouched without sudo"
    rm -f "$WR_STATE/sudo-calls"
    WR_SUDO=1 wr_run --uninstall
    assert_eq 0 "$WR_RC" "legacy fixed-path removal with sudo exits 0"
    assert_file_contains "$WR_HOME/report" "REMOVE $WR_OUT/legacy" \
        "uninstall still removes a legacy fixed-path exclusion"
    assert_file_contains "$WR_STATE/calls" "sudo removeexclusion -p $WR_OUT/legacy" \
        "legacy fixed-path exclusion is removed with sudo tmutil removeexclusion -p"
    assert_true "legacy fixed-path exclusion is gone after uninstall" test ! -s "$WR_STATE/fixed"

    # A path the user cannot write keeps the privileged route in both modes.
    chmod 555 "$WR_OUT/readonly"
    printf 'path|%s|read-only outside home\n' "$WR_OUT/readonly" > "$WR_HOME/rules"
    : > "$WR_STATE/calls"
    WR_SUDO=1 wr_run
    assert_eq 0 "$WR_RC" "read-only path outside \$HOME is excluded when sudo is available"
    assert_file_contains "$WR_STATE/calls" "sudo addexclusion -p $WR_OUT/readonly" \
        "read-only path outside \$HOME still uses sudo tmutil addexclusion -p"
    WR_SUDO=1 wr_run --uninstall
    assert_eq 0 "$WR_RC" "read-only path outside \$HOME is removed when sudo is available"
    assert_file_contains "$WR_STATE/calls" "sudo removeexclusion -p $WR_OUT/readonly" \
        "read-only path outside \$HOME still uses sudo tmutil removeexclusion -p"
    chmod 755 "$WR_OUT/readonly"

    # Inherited status: only the parent carries the attribute, and the child
    # rule comes first. The child still reads [Excluded] after its own attribute
    # removal; that says nothing about a fixed-path exclusion, so no sudo.
    printf 'path|%s|child of an excluded directory\npath|%s|excluded directory\n' \
        "$WR_OUT/tree/child" "$WR_OUT/tree" > "$WR_HOME/rules"
    printf '%s\n' "$WR_OUT/tree" > "$WR_STATE/attr"
    : > "$WR_STATE/fixed"; : > "$WR_STATE/calls"; rm -f "$WR_STATE/sudo-calls"
    wr_run --uninstall
    assert_eq 0 "$WR_RC" "uninstall of a child below an excluded parent exits 0"
    assert_true "inherited exclusion status never invokes sudo" \
        test ! -e "$WR_STATE/sudo-calls"
    assert_file_lacks_regex "$WR_HOME/report" '^BLOCKED ' \
        "inherited exclusion status is not privilege-blocked"
    assert_file_contains "$WR_HOME/report" 'Blocked (privileges): 0' \
        "inherited exclusion status leaves the Blocked count at 0"
    assert_file_contains "$WR_HOME/report" "REMOVE $WR_OUT/tree " \
        "the excluded parent itself is removed"
    assert_true "parent attribute is gone after uninstall" test ! -s "$WR_STATE/attr"

    # The attribute cannot be set on a path that `-w` reports writable (ACL,
    # SIP): the fixed-path route is the fallback, privilege-blocked without sudo.
    printf 'path|%s|writable but attribute refused\n' "$WR_OUT/noattr" > "$WR_HOME/rules"
    : > "$WR_STATE/calls"
    WR_ATTR_FAIL="$WR_OUT/noattr" wr_run
    assert_eq 1 "$WR_RC" "refused attribute without sudo exits nonzero"
    assert_file_contains "$WR_HOME/report" "BLOCKED " \
        "refused attribute without sudo is privilege-blocked"
    assert_file_contains "$WR_HOME/report" 'Errors: 0' \
        "refused attribute without sudo is not counted as an error"
    assert_true "refused attribute without sudo sets no exclusion" \
        test ! -s "$WR_STATE/attr" -a ! -s "$WR_STATE/fixed"
    WR_SUDO=1 WR_ATTR_FAIL="$WR_OUT/noattr" wr_run
    assert_eq 0 "$WR_RC" "refused attribute with sudo exits 0"
    assert_file_contains "$WR_HOME/report" "ADD   $WR_OUT/noattr" \
        "refused attribute falls back to an added exclusion"
    assert_file_contains "$WR_STATE/calls" "sudo addexclusion -p $WR_OUT/noattr" \
        "refused attribute falls back to sudo tmutil addexclusion -p"
    WR_SUDO=1 wr_run --uninstall
    assert_eq 0 "$WR_RC" "uninstall after the fallback exits 0"
    assert_file_contains "$WR_STATE/calls" "sudo removeexclusion -p $WR_OUT/noattr" \
        "uninstall removes the fallback fixed-path exclusion"
    assert_true "fallback exclusion is gone after uninstall" test ! -s "$WR_STATE/fixed"
fi

# ---- Pattern matches in application bundles ----
echo "--- Application bundle matches ---"
APP_HOME="$TEST_HOME/app-home"
APP_PATH="$APP_HOME/Tool Box.app/Contents/Resources/node_modules"
PROJECT_PATH="$APP_HOME/project/node_modules"
# A real bundle has Contents/Info.plist; the extension is matched without case.
UPPER_PATH="$APP_HOME/Up.APP/Contents/Resources/node_modules"
# Folders only named *.app are not bundles: they must still be excluded.
DOMAIN_PATH="$APP_HOME/cal.app/node_modules"
DOT_APP_PATH="$APP_HOME/.app/node_modules"
NO_PLIST_PATH="$APP_HOME/foo.app/Contents/Resources/node_modules"
# A nested *.app with no plist, outside the outer bundle's Contents, is not a bundle.
FAKE_PATH="$APP_HOME/Outer.app/Fake.app/cOnTeNtS/node_modules"
# A nested app inside Outer.app/Contents is part of the outer bundle.
NESTED_PATH="$APP_HOME/Outer.app/contents/Inner.app/Contents/node_modules"
mkdir -p "$FAKE_PATH" "$NESTED_PATH"
: > "$APP_HOME/Outer.app/contents/Info.plist"
mkdir -p "$APP_PATH" "$PROJECT_PATH" "$UPPER_PATH" "$DOMAIN_PATH" "$DOT_APP_PATH" \
    "$NO_PLIST_PATH" "$APP_HOME/bin"
: > "$APP_HOME/Tool Box.app/Contents/Info.plist"
: > "$APP_HOME/Up.APP/Contents/Info.plist"
printf 'pattern|node_modules|dependencies\n' > "$APP_HOME/rules"
cat > "$APP_HOME/bin/tmutil" <<'STUB'
#!/bin/sh
printf '%s %s\n' "$1" "$2" >> "$HOME/tmutil.calls"
if [ "$1" = isexcluded ]; then
    case "$2" in
        */Tool\ Box.app/*) printf '[Excluded] %s\n' "$2" ;;
        *) printf '[Included] %s\n' "$2" ;;
    esac
fi
STUB
chmod +x "$APP_HOME/bin/tmutil"
APP_ENV=(env HOME="$APP_HOME" PATH="$APP_HOME/bin:$PATH"
    TM_EXCLUSIONS_DEFAULT_CONF="$APP_HOME/rules" TM_EXCLUSIONS_REPORT="$APP_HOME/report")

for mode in apply --dry-run --report-only; do
    flags=(--trace)
    case "$mode" in
        apply) result="ADD  " ;;
        --dry-run) flags+=("$mode"); result=WOULD ;;
        --report-only) flags+=("$mode"); result="NEED " ;;
    esac
    : > "$APP_HOME/tmutil.calls"
    assert_success_output "$APP_HOME/output" "bundle scan in $mode exits 0" \
        "${APP_ENV[@]}" bash "$TM_EXCLUSIONS" "${flags[@]}"
    assert_file_contains "$APP_HOME/report" "SKIP  $APP_PATH (inside an application bundle)" \
        "$mode reports the bundle match as skipped"
    assert_file_contains "$APP_HOME/output" "SKIP    $APP_PATH (inside an application bundle)" \
        "$mode traces the bundle skip reason"
    assert_eq 0 "$(grep -cF -- "$APP_PATH" "$APP_HOME/tmutil.calls" || true)" \
        "$mode makes no tmutil calls for the bundle match"
    assert_file_contains "$APP_HOME/report" "$result $PROJECT_PATH" \
        "$mode still processes the project match"
    assert_file_contains "$APP_HOME/report" "SKIP  $UPPER_PATH (inside an application bundle)" \
        "$mode matches the .app extension without regard to case"
    for not_bundle in "$DOMAIN_PATH" "$DOT_APP_PATH" "$NO_PLIST_PATH" "$FAKE_PATH"; do
        assert_file_contains "$APP_HOME/report" "$result $not_bundle" \
            "$mode still processes a *.app folder that is not a bundle: $not_bundle"
    done
    assert_file_contains "$APP_HOME/report" "SKIP  $NESTED_PATH (inside an application bundle)" \
        "$mode skips a nested app inside the outer bundle's lowercase contents"
    assert_file_contains "$APP_HOME/report" 'Paths checked: 8' \
        "$mode counts every bundle skip as a checked path"
    assert_file_contains "$APP_HOME/report" 'Skipped: 3' \
        "$mode counts only the three bundle skips as skipped"
done

assert_success_output "$APP_HOME/output" "bundle scan with --verbose exits 0" \
    "${APP_ENV[@]}" bash "$TM_EXCLUSIONS" --verbose
# The console detail line has two leading spaces and no SKIP token; the saved
# report echoed in --verbose holds the "SKIP  <path> (...)" line instead.
assert_true "--verbose lists the bundle skip like a path that is not found" \
    grep -Fxq -- "  $APP_PATH (inside an application bundle)" "$APP_HOME/output"

# A lone bundle match must not leave an empty category header without --verbose.
ONLY_HOME="$TEST_HOME/app-only-home"
mkdir -p "$ONLY_HOME/A.app/Contents/Resources/node_modules"
: > "$ONLY_HOME/A.app/Contents/Info.plist"
printf 'pattern|node_modules|dependencies\n' > "$ONLY_HOME/rules"
assert_success_output "$ONLY_HOME/output" "a lone bundle match exits 0" \
    env HOME="$ONLY_HOME" TM_EXCLUSIONS_DEFAULT_CONF="$ONLY_HOME/rules" \
        TM_EXCLUSIONS_REPORT="$ONLY_HOME/report" bash "$TM_EXCLUSIONS"
assert_file_contains "$ONLY_HOME/report" "SKIP  $ONLY_HOME/A.app/Contents/Resources/node_modules (inside an application bundle)" \
    "the lone bundle match is still reported"
assert_eq 0 "$(grep -c '══' "$ONLY_HOME/output" || true)" \
    "no category header is printed when no line sits under it"

# A lowercase `contents` directory with its own Info.plist is still a bundle.
LOWER_HOME="$TEST_HOME/app-lower-home"
mkdir -p "$LOWER_HOME/A.app/contents/node_modules"
: > "$LOWER_HOME/A.app/contents/Info.plist"
printf 'pattern|node_modules|dependencies\n' > "$LOWER_HOME/rules"
assert_success_output "$LOWER_HOME/output" "a lowercase contents bundle exits 0" \
    env HOME="$LOWER_HOME" TM_EXCLUSIONS_DEFAULT_CONF="$LOWER_HOME/rules" \
        TM_EXCLUSIONS_REPORT="$LOWER_HOME/report" bash "$TM_EXCLUSIONS"
assert_file_contains "$LOWER_HOME/report" "SKIP  $LOWER_HOME/A.app/contents/node_modules (inside an application bundle)" \
    "a lowercase contents directory with Info.plist is still a bundle"

# A bundle skip is neither "excluded on disk" nor "blocked": its 2 MiB stays out
# of every disk-usage figure, which only count the project match.
SIZE_HOME="$TEST_HOME/app-size-home"
mkdir -p "$SIZE_HOME/A.app/Contents/Resources/node_modules" "$SIZE_HOME/p/node_modules" "$SIZE_HOME/bin"
: > "$SIZE_HOME/A.app/Contents/Info.plist"
head -c 2097152 /dev/zero > "$SIZE_HOME/A.app/Contents/Resources/node_modules/big"
head -c 8192 /dev/zero > "$SIZE_HOME/p/node_modules/small"
printf 'pattern|node_modules|dependencies\n' > "$SIZE_HOME/rules"
cat > "$SIZE_HOME/bin/tmutil" <<'STUB'
#!/bin/sh
if [ "$1" = isexcluded ]; then printf '[Included] %s\n' "$2"; fi
STUB
chmod +x "$SIZE_HOME/bin/tmutil"
assert_success_output "$SIZE_HOME/output" "bundle skip with disk usage enabled exits 0" \
    env -u TM_EXCLUSIONS_SKIP_DU HOME="$SIZE_HOME" PATH="$SIZE_HOME/bin:$PATH" \
        TM_EXCLUSIONS_DEFAULT_CONF="$SIZE_HOME/rules" TM_EXCLUSIONS_REPORT="$SIZE_HOME/report" \
        bash "$TM_EXCLUSIONS"
assert_file_contains "$SIZE_HOME/report" "ADD   $SIZE_HOME/p/node_modules" \
    "the project match is measured and added"
assert_file_contains "$SIZE_HOME/report" "SKIP  $SIZE_HOME/A.app/Contents/Resources/node_modules (inside an application bundle)" \
    "the bundle match is skipped with disk usage enabled"
assert_file_lacks_regex "$SIZE_HOME/report" '(Excluded on disk \(total\)|New this run): [0-9.]+[MG]' \
    "a bundle skip adds nothing to the excluded sizes"
assert_file_lacks_regex "$SIZE_HOME/report" 'Under blocked or failed rules' \
    "a bundle skip is not counted as blocked"

# A keep rule disables name-based traversal pruning. The report lists each
# discovered bundle path, including the match protected by the keep rule.
KEEPB_HOME="$TEST_HOME/app-keep-home"
KEEPB_PATH="$KEEPB_HOME/B.app/Contents/Resources/node_modules"
mkdir -p "$KEEPB_PATH/dep/node_modules" "$KEEPB_PATH/dep2/node_modules"
: > "$KEEPB_HOME/B.app/Contents/Info.plist"
printf 'pattern|node_modules|dependencies\nkeep|%s|protect\n' \
    "$KEEPB_PATH/dep/node_modules" > "$KEEPB_HOME/rules"
assert_success_output "$KEEPB_HOME/output" "bundle scan with a keep rule exits 0" \
    env HOME="$KEEPB_HOME" TM_EXCLUSIONS_DEFAULT_CONF="$KEEPB_HOME/rules" \
        TM_EXCLUSIONS_REPORT="$KEEPB_HOME/report" bash "$TM_EXCLUSIONS" --report-only
for bundle_path in "$KEEPB_PATH" "$KEEPB_PATH/dep/node_modules" "$KEEPB_PATH/dep2/node_modules"; do
    assert_file_contains "$KEEPB_HOME/report" "SKIP  $bundle_path (inside an application bundle)" \
        "keep scan reports the individual bundle match: $bundle_path"
done
assert_true "keep scan counts three checked paths" \
    grep -Fxq -- 'Paths checked: 3' "$KEEPB_HOME/report"
assert_true "keep scan counts three bundle skips" \
    grep -Fxq -- 'Skipped: 3' "$KEEPB_HOME/report"

: > "$APP_HOME/tmutil.calls"
assert_success_output "$APP_HOME/output" "uninstall with a bundle match exits 0" \
    "${APP_ENV[@]}" bash "$TM_EXCLUSIONS" --uninstall
assert_file_contains "$APP_HOME/report" "REMOVE $APP_PATH" \
    "uninstall removes the previous bundle exclusion"
assert_file_contains "$APP_HOME/tmutil.calls" "removeexclusion $APP_PATH" \
    "uninstall calls tmutil for the bundle match"

# ---- tmutil addexclusion diagnostics ----
echo "--- tmutil addexclusion diagnostics ---"
ADD_HOME="$TEST_HOME/add-home"
ADD_SYSTEM="$TEST_HOME/add-system"
mkdir -p "$ADD_HOME/bin" "$ADD_HOME/failed" "$ADD_HOME/long" "$ADD_HOME/wide" "$ADD_HOME/silent" "$ADD_SYSTEM"
cat > "$ADD_HOME/rules" <<CONF
path|$ADD_HOME/failed|failed add
path|$ADD_HOME/silent|failed add without a diagnostic
path|$ADD_HOME/long|failed add with a very long diagnostic
path|$ADD_SYSTEM|failed system add
CONF
cat > "$ADD_HOME/bin/tmutil" <<'STUB'
#!/bin/sh
case "$1" in
    isexcluded) printf '[Included] %s\n' "$2" ;;
    addexclusion)
        case "$2" in
            */failed) printf 'Refused by Time Machine\r\nThe operation\twas \033[31mdenied\n' >&2 ;;
            */long) printf '%0300d\n' 0 | tr 0 x >&2 ;;
            */wide) printf 'x%s\n' "$(printf 'é%.0s' $(seq 150))" >&2 ;;
            -p) printf '%s\n' 'Fixed-path exclusion failed' >&2 ;;
        esac
        exit 1 ;;
esac
STUB
chmod +x "$ADD_HOME/bin/tmutil"
ADD_RC=0
env HOME="$ADD_HOME" PATH="$ADD_HOME/bin:$PATH" \
    TM_EXCLUSIONS_DEFAULT_CONF="$ADD_HOME/rules" TM_EXCLUSIONS_REPORT="$ADD_HOME/report" \
    bash "$TM_EXCLUSIONS" --trace > "$ADD_HOME/out" 2> "$ADD_HOME/err" || ADD_RC=$?
assert_eq 1 "$ADD_RC" "failed adds still exit nonzero"
add_failure="Error excluding: $ADD_HOME/failed (Refused by Time Machine The operation was [31mdenied)"
assert_file_contains "$ADD_HOME/report" "ERROR $add_failure" "the report includes multiline stderr on one line, control characters replaced"
long_diag="$(printf '%0200d' 0 | tr 0 x)..."
assert_file_contains "$ADD_HOME/report" "ERROR Error excluding: $ADD_HOME/long ($long_diag)" \
    "a long diagnostic is cut at 200 characters"
assert_eq 0 "$(LC_ALL=C grep -c "$(printf '\033')" "$ADD_HOME/report" || true)" \
    "the report holds no escape character from stderr"
assert_true "the stderr log includes the same one-line diagnostic" \
    grep -Fxq -- "$add_failure" "$ADD_HOME/err"
assert_file_contains "$ADD_HOME/err" "ERROR   $add_failure" "the trace includes the same one-line diagnostic"
assert_true "an empty diagnostic adds no suffix and does not reuse an earlier one" \
    grep -Fxq -- "Error excluding: $ADD_HOME/silent" "$ADD_HOME/err"
assert_file_contains "$ADD_HOME/report" "ERROR Error excluding: $ADD_SYSTEM (Fixed-path exclusion failed)" \
    "the report includes stderr from a privileged add"

# A byte-oriented locale (C) must not cut a UTF-8 character in half.
printf 'path|%s|wide diagnostic\n' "$ADD_HOME/wide" > "$ADD_HOME/rules-wide"
env HOME="$ADD_HOME" PATH="$ADD_HOME/bin:$PATH" LC_ALL=C \
    TM_EXCLUSIONS_DEFAULT_CONF="$ADD_HOME/rules-wide" TM_EXCLUSIONS_REPORT="$ADD_HOME/report-wide" \
    bash "$TM_EXCLUSIONS" > "$ADD_HOME/out-wide" 2> "$ADD_HOME/err-wide" || true
wide_diag="x$(printf 'é%.0s' $(seq 99))..."
assert_file_contains "$ADD_HOME/report-wide" "ERROR Error excluding: $ADD_HOME/wide ($wide_diag)" \
    "the byte-locale cut stops before a partial UTF-8 character"

# ---- Full Disk Access denials: per-path diagnostic, hint once ----
echo "--- Full Disk Access denials ---"
FDA_HOME="$TEST_HOME/fda-home"
FDA_SYS="$TEST_HOME/fda-sys"
FDA_CALLS="$TEST_HOME/fda-calls"
mkdir -p "$FDA_HOME/bin" "$FDA_HOME/denied1" "$FDA_HOME/denied2" "$FDA_HOME/generic" "$FDA_HOME/r1" "$FDA_SYS/denied-fixed"
chmod a-w "$FDA_SYS/denied-fixed"
cat > "$FDA_HOME/rules" <<CONF
path|$FDA_HOME/denied1|fda plain denial
path|$FDA_HOME/denied2|second fda plain denial
path|$FDA_HOME/generic|plain failure without fda
path|$FDA_SYS/denied-fixed|fda fixed-path denial
CONF
cat > "$FDA_HOME/bin/tmutil" <<'STUB'
#!/bin/sh
if [ "$1" = isexcluded ]; then
    state="${FDA_STATE:-Included}"
    if [ "$2" = "${FDA_INCLUDED_PARENT:-}" ]; then state=Included; fi
    printf '[%s] %s\n' "$state" "$2"
    exit 0
fi
printf '%s %s\n' "$1" "$2" >> "$FDA_CALLS"
case "$1" in
    addexclusion|removeexclusion)
        if [ "$2" = -p ]; then
            printf '%s\n' 'tmutil: This operation requires Full Disk Access' >&2
            exit 1
        fi
        case "$2" in
            */denied1|*/denied2|*/denied-fixed|*/r1)
                printf '%s\n' 'tmutil: This operation requires Full Disk Access' >&2 ;;
            *) printf '%s\n' 'Operation not permitted' >&2 ;;
        esac
        exit 1 ;;
esac
exit 0
STUB
chmod +x "$FDA_HOME/bin/tmutil"
: > "$FDA_CALLS"
FDA_RC=0
env HOME="$FDA_HOME" PATH="$FDA_HOME/bin:$PATH" FDA_STATE=Included FDA_CALLS="$FDA_CALLS" \
    TM_EXCLUSIONS_DEFAULT_CONF="$FDA_HOME/rules" TM_EXCLUSIONS_REPORT="$FDA_HOME/report" \
    bash "$TM_EXCLUSIONS" > "$FDA_HOME/out" 2> "$FDA_HOME/err" || FDA_RC=$?
assert_eq 1 "$FDA_RC" "fda denials still exit nonzero on apply"
assert_file_contains "$FDA_HOME/report" "ERROR Error excluding: $FDA_HOME/denied1 (tmutil: This operation requires Full Disk Access)" \
    "plain add denial keeps its diagnostic in the report"
assert_file_contains "$FDA_HOME/report" "ERROR Error excluding: $FDA_HOME/denied2 (tmutil: This operation requires Full Disk Access)" \
    "a second plain add denial keeps its diagnostic in the report"
assert_file_contains "$FDA_HOME/report" "ERROR Error excluding: $FDA_SYS/denied-fixed (tmutil: This operation requires Full Disk Access)" \
    "fixed-path add denial keeps its diagnostic in the report"
assert_file_contains "$FDA_HOME/report" "ERROR Error excluding: $FDA_HOME/generic (Operation not permitted)" \
    "a generic failure keeps its own diagnostic in the report"
assert_eq 1 "$(grep -cF -- 'Full Disk Access is required' "$FDA_HOME/report" || true)" \
    "repeated apply denials show the hint once in the report"
assert_eq 1 "$(grep -cF -- 'Full Disk Access is required' "$FDA_HOME/err" || true)" \
    "repeated apply denials show the hint once on stderr"
printf 'path|%s|generic only\n' "$FDA_HOME/generic" > "$FDA_HOME/g-rules"
env HOME="$FDA_HOME" PATH="$FDA_HOME/bin:$PATH" FDA_STATE=Included FDA_CALLS="$FDA_CALLS" \
    TM_EXCLUSIONS_DEFAULT_CONF="$FDA_HOME/g-rules" TM_EXCLUSIONS_REPORT="$FDA_HOME/g-report" \
    bash "$TM_EXCLUSIONS" > "$FDA_HOME/g-out" 2> "$FDA_HOME/g-err" || true
assert_file_lacks_regex "$FDA_HOME/g-report" 'Full Disk Access is required' \
    "a generic failure alone shows no fda hint in the report"
assert_file_lacks_regex "$FDA_HOME/g-err" 'Full Disk Access is required' \
    "a generic failure alone shows no fda hint on stderr"
: > "$FDA_CALLS"
env HOME="$FDA_HOME" PATH="$FDA_HOME/bin:$PATH" FDA_STATE=Included FDA_CALLS="$FDA_CALLS" \
    TM_EXCLUSIONS_DEFAULT_CONF="$FDA_HOME/rules" TM_EXCLUSIONS_REPORT="$FDA_HOME/dry-report" \
    bash "$TM_EXCLUSIONS" --dry-run > "$FDA_HOME/dry-out" 2> "$FDA_HOME/dry-err" || true
assert_file_lacks_regex "$FDA_CALLS" 'addexclusion|removeexclusion' \
    "a dry run issues no mutation calls to probe permissions"
assert_file_lacks_regex "$FDA_HOME/dry-report" 'Full Disk Access is required' \
    "a dry run shows no fda hint"
env HOME="$FDA_HOME" PATH="$FDA_HOME/bin:$PATH" FDA_STATE=Included FDA_CALLS="$FDA_CALLS" \
    TM_EXCLUSIONS_DEFAULT_CONF="$FDA_HOME/rules" TM_EXCLUSIONS_REPORT="$FDA_HOME/ro-report" \
    bash "$TM_EXCLUSIONS" --report-only > "$FDA_HOME/ro-out" 2> "$FDA_HOME/ro-err" || true
assert_file_lacks_regex "$FDA_CALLS" 'addexclusion|removeexclusion' \
    "a report-only run issues no mutation calls to probe permissions"
cat > "$FDA_HOME/u-rules" <<CONF
path|$FDA_HOME/r1|plain removal denial
path|$FDA_SYS/denied-fixed|fixed removal denial
CONF
FDA_U_RC=0
env HOME="$FDA_HOME" PATH="$FDA_HOME/bin:$PATH" FDA_STATE=Excluded FDA_CALLS="$FDA_CALLS" \
    TM_EXCLUSIONS_DEFAULT_CONF="$FDA_HOME/u-rules" TM_EXCLUSIONS_REPORT="$FDA_HOME/u-report" \
    bash "$TM_EXCLUSIONS" --uninstall > "$FDA_HOME/u-out" 2> "$FDA_HOME/u-err" || FDA_U_RC=$?
assert_eq 1 "$FDA_U_RC" "fda denials still exit nonzero on uninstall"
assert_file_contains "$FDA_HOME/u-report" "ERROR Error removing exclusion: $FDA_HOME/r1 (tmutil: This operation requires Full Disk Access)" \
    "plain removal denial keeps its diagnostic in the report"
assert_file_contains "$FDA_HOME/u-report" "ERROR Error removing exclusion: $FDA_SYS/denied-fixed (tmutil: This operation requires Full Disk Access)" \
    "fixed-path removal denial keeps its diagnostic in the report"
assert_eq 1 "$(grep -cF -- 'Full Disk Access is required' "$FDA_HOME/u-report" || true)" \
    "repeated uninstall denials show the hint once in the report"
assert_eq 1 "$(grep -cF -- 'Full Disk Access is required' "$FDA_HOME/u-err" || true)" \
    "repeated uninstall denials show the hint once on stderr"
printf 'path|%s|denial in french\n' "$FDA_HOME/denied1" > "$FDA_HOME/fr-rules"
env HOME="$FDA_HOME" PATH="$FDA_HOME/bin:$PATH" FDA_STATE=Included FDA_CALLS="$FDA_CALLS" \
    TM_EXCLUSIONS_DEFAULT_CONF="$FDA_HOME/fr-rules" TM_EXCLUSIONS_REPORT="$FDA_HOME/fr-report" \
    bash "$TM_EXCLUSIONS" --lang fr > "$FDA_HOME/fr-out" 2> "$FDA_HOME/fr-err" || true
assert_file_contains "$FDA_HOME/fr-report" "Accès complet au disque requis" \
    "the french run reports the localized hint"
# Missing credentials must still take the privilege-blocked path.
cat > "$FDA_HOME/bin/sudo" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod +x "$FDA_HOME/bin/sudo"
printf 'path|%s|missing sudo credentials\n' "$FDA_SYS/denied-fixed" > "$FDA_HOME/b-rules"
FDA_RC=0
env HOME="$FDA_HOME" PATH="$FDA_HOME/bin:$PATH" FDA_STATE=Included FDA_CALLS="$FDA_CALLS" \
    TM_EXCLUSIONS_DEFAULT_CONF="$FDA_HOME/b-rules" TM_EXCLUSIONS_REPORT="$FDA_HOME/b-report" \
    bash "$TM_EXCLUSIONS" > "$FDA_HOME/b-out" 2> "$FDA_HOME/b-err" || FDA_RC=$?
assert_eq 1 "$FDA_RC" "missing sudo credentials still exit nonzero"
assert_file_contains "$FDA_HOME/b-report" "BLOCKED " "missing sudo credentials remain privilege-blocked"
assert_file_lacks_regex "$FDA_HOME/b-report" 'Full Disk Access is required' \
    "missing sudo credentials show no fda hint"
# A writable non-home path tries a plain mutation before the sudo fallback.
mkdir "$FDA_SYS/denied1"
printf 'path|%s|denied before sudo fallback\n' "$FDA_SYS/denied1" > "$FDA_HOME/fallback-rules"
for fda_mode in apply uninstall; do
    fda_args=()
    fda_state=Included
    if [[ "$fda_mode" == uninstall ]]; then
        fda_args=(--uninstall)
        fda_state=Excluded
    fi
    FDA_RC=0
    fda_report="$FDA_HOME/fallback-$fda_mode-report"
    env HOME="$FDA_HOME" PATH="$FDA_HOME/bin:$PATH" FDA_STATE="$fda_state" FDA_CALLS="$FDA_CALLS" \
        FDA_INCLUDED_PARENT="$FDA_SYS" TM_EXCLUSIONS_DEFAULT_CONF="$FDA_HOME/fallback-rules" \
        TM_EXCLUSIONS_REPORT="$fda_report" bash "$TM_EXCLUSIONS" ${fda_args[@]+"${fda_args[@]}"} \
        > "$FDA_HOME/fallback-out" 2> "$FDA_HOME/fallback-err" || FDA_RC=$?
    assert_eq 1 "$FDA_RC" "$fda_mode exits nonzero when the sudo fallback is blocked"
    assert_file_contains "$fda_report" "BLOCKED Skipping (non-interactive / no sudo cache) for system path: $FDA_SYS/denied1 (tmutil: This operation requires Full Disk Access)" \
        "$fda_mode preserves the original denial on the privilege-blocked path"
    assert_eq 1 "$(grep -cF -- 'Full Disk Access is required' "$fda_report" || true)" \
        "$fda_mode reports the privacy hint once despite unavailable sudo"
    assert_file_lacks_regex "$fda_report" '^HINT .*\[' \
        "$fda_mode leaves rule context off the run-level hint"
    assert_eq 1 "$(awk -F '\t' '/denied before sudo fallback$/ && NF == 2 { print $1 }' "$fda_report")" \
        "$fda_mode counts only the path event in the rule summary"
done
chmod u+w "$FDA_SYS/denied-fixed"

# ---- Summary ----
test_summary
