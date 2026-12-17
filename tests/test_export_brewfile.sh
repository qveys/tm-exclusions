#!/usr/bin/env bash
# test_export_brewfile.sh — Standalone `brew bundle dump` export (issue #220).
#
# Covers --export-brewfile <file>: writing the generated Brewfile to an
# explicit path (including a destination with spaces), atomic refresh (the
# previous export survives a failed dump, no stray temp file), localized
# failures (missing brew, failed dump, unwritable destination), the standalone
# contract (no scan, no tmutil call, no sudo, no config creation), and that
# standard modes and --inventory never write a Brewfile. Everything runs
# against a mktemp -d tree, a fake HOME and stub brew/tmutil/sudo on PATH:
# no real Homebrew or Time Machine state is touched.
set -euo pipefail

EXPORT_TEST_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${EXPORT_TEST_DIR}/test_helpers.sh"

TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tm-export-brewfile.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
export HOME="$TEST_DIR/home"
export LANG=C LC_ALL=C
export TM_EXCLUSIONS_REPORT="$TEST_DIR/report"
export TMUTIL_CALLS="$TEST_DIR/tmutil_calls"
export BREW_CALLS="$TEST_DIR/brew_calls"
export SUDO_CALLS="$TEST_DIR/sudo_calls"
export BREW_FAIL=0
unset TM_EXCLUSIONS_SKIP_INVENTORY TM_EXCLUSIONS_EXTRA_CONF TM_EXCLUSIONS_REPORT_DESKTOP
unset TM_EXCLUSIONS_LOCALES_DIR TM_EXCLUSIONS_DEFAULT_CONF
mkdir -p "$HOME" "$TEST_DIR/bin" "$TEST_DIR/work"
: > "$TMUTIL_CALLS"
: > "$BREW_CALLS"
: > "$SUDO_CALLS"

cat > "$TEST_DIR/bin/brew" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$BREW_CALLS"
if [ "$1" = "bundle" ] && [ "$2" = "dump" ]; then
    [ "${HOMEBREW_NO_AUTO_UPDATE:-}" = 1 ] || exit 1
    [ "${HOMEBREW_NO_ANALYTICS:-}" = 1 ] || exit 1
    shift 2
    file=""
    for a in "$@"; do
        case "$a" in
            --file=*) file="${a#--file=}" ;;
        esac
    done
    [ -n "$file" ] || exit 1
    if [ "${BREW_FAIL:-0}" = "1" ]; then
        printf 'partial dump\n' > "$file"
        exit 1
    fi
    printf 'tap "homebrew/core"\nbrew "wget"\ncask "iterm2"\n' > "$file"
    exit 0
fi
exit 0
STUB
cat > "$TEST_DIR/bin/tmutil" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TMUTIL_CALLS"
if [ "$1" = isexcluded ]; then printf '[Included] %s\n' "$2"; fi
exit 0
STUB
cat > "$TEST_DIR/bin/sudo" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_CALLS"
case "$1" in
    -n|-v) exit 0 ;;
    tmutil) shift; exec tmutil "$@" ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$TEST_DIR/bin/"*
export PATH="$TEST_DIR/bin:$PATH"
SAVED_PATH="$PATH"

truncate_calls() {
    : > "$TMUTIL_CALLS"
    : > "$BREW_CALLS"
    : > "$SUDO_CALLS"
}

echo "--- Explicit export writes the Brewfile ---"
truncate_calls
run_cli 0 "$TEST_DIR/out-export" --export-brewfile "$TEST_DIR/work/Brewfile"
assert_file_contains "$TEST_DIR/work/Brewfile" 'brew "wget"' \
    "export writes the generated Brewfile to the requested path"
assert_file_contains "$TEST_DIR/work/Brewfile" 'tap "homebrew/core"' \
    "export includes taps in the manifest"
assert_true "brew bundle dump was invoked" grep -q "bundle" "$BREW_CALLS"

echo ""
echo "--- Destination with spaces ---"
mkdir -p "$TEST_DIR/work/my brew file"
truncate_calls
run_cli 0 "$TEST_DIR/out-spaces" --export-brewfile "$TEST_DIR/work/my brew file/Brewfile"
assert_file_contains "$TEST_DIR/work/my brew file/Brewfile" 'cask "iterm2"' \
    "export works with a destination containing spaces"

echo ""
echo "--- Standalone: no scan, no tmutil, no sudo, no config ---"
truncate_calls
run_cli 0 "$TEST_DIR/out-standalone" --export-brewfile "$TEST_DIR/work/standalone-Brewfile"
assert_eq "" "$(cat "$TMUTIL_CALLS")" "export makes no tmutil call"
assert_eq "" "$(cat "$SUDO_CALLS")" "export never invokes sudo"
assert_true "export creates no user config" \
    not test -e "$HOME/.config/tm_exclusions"
assert_true "export writes no report" not test -e "$TM_EXCLUSIONS_REPORT"

echo ""
echo "--- Refresh replaces only after successful generation ---"
printf 'OLD EXPORT\n' > "$TEST_DIR/work/refresh-Brewfile"
BREW_FAIL=1
export BREW_FAIL
run_cli 1 "$TEST_DIR/out-refresh-fail" --export-brewfile "$TEST_DIR/work/refresh-Brewfile"
BREW_FAIL=0
export BREW_FAIL
assert_eq "OLD EXPORT" "$(cat "$TEST_DIR/work/refresh-Brewfile")" \
    "a failed refresh preserves the previous export"
leftovers=0
for tmp_candidate in "$TEST_DIR/work"/refresh-Brewfile.tmp.*; do
    [[ -e "$tmp_candidate" ]] || continue
    leftovers=$((leftovers + 1))
done
assert_eq "0" "$leftovers" "a failed refresh leaves no temp file behind"
assert_output_contains "brew bundle dump" "failed dump reports a localized diagnostic" \
    cat "$TEST_DIR/out-refresh-fail"
run_cli 0 "$TEST_DIR/out-refresh-ok" --export-brewfile "$TEST_DIR/work/refresh-Brewfile"
assert_file_contains "$TEST_DIR/work/refresh-Brewfile" 'brew "wget"' \
    "a later successful run replaces the previous export"

echo ""
echo "--- Missing Homebrew ---"
mkdir -p "$TEST_DIR/nobin"
ln -s "$TEST_DIR/bin/tmutil" "$TEST_DIR/nobin/tmutil"
ln -s "$TEST_DIR/bin/sudo" "$TEST_DIR/nobin/sudo"
export PATH="$TEST_SHIM_DIR:$TEST_DIR/nobin:/usr/bin:/bin"
run_cli 1 "$TEST_DIR/out-nobrew" --export-brewfile "$TEST_DIR/work/nobrew-Brewfile"
export PATH="$SAVED_PATH"
assert_output_contains "brew not found in PATH" "missing brew reports a localized diagnostic" \
    cat "$TEST_DIR/out-nobrew"
assert_true "missing brew writes no file" not test -e "$TEST_DIR/work/nobrew-Brewfile"
export PATH="$TEST_SHIM_DIR:$TEST_DIR/nobin:/usr/bin:/bin"
run_cli 1 "$TEST_DIR/out-nobrew-fr" --lang fr \
    --export-brewfile "$TEST_DIR/work/nobrew-fr-Brewfile"
export PATH="$SAVED_PATH"
assert_output_contains "brew introuvable" "missing brew diagnostic is localized in French" \
    cat "$TEST_DIR/out-nobrew-fr"

echo ""
echo "--- Unwritable destination ---"
run_cli 1 "$TEST_DIR/out-nodir" --export-brewfile "$TEST_DIR/no-such-dir/Brewfile"
assert_output_contains "Could not write Brewfile to:" "missing directory reports a write diagnostic" \
    cat "$TEST_DIR/out-nodir"
run_cli 1 "$TEST_DIR/out-directory" --export-brewfile "$TEST_DIR/work"
assert_output_contains "Could not write Brewfile to:" "a directory is rejected as a destination" \
    cat "$TEST_DIR/out-directory"
if [[ "$(id -u)" -eq 0 ]]; then
    test_skip "root" "read-only destination file is still writable for root"
else
    printf 'OLD\n' > "$TEST_DIR/work/readonly-Brewfile"
    chmod 444 "$TEST_DIR/work/readonly-Brewfile"
    run_cli 1 "$TEST_DIR/out-readonly" --export-brewfile "$TEST_DIR/work/readonly-Brewfile"
    assert_eq "OLD" "$(cat "$TEST_DIR/work/readonly-Brewfile")" \
        "an unwritable destination keeps its previous content"
    assert_output_contains "Could not write Brewfile to:" "unwritable file reports a write diagnostic" \
        cat "$TEST_DIR/out-readonly"
fi

echo ""
echo "--- Conflicting options ---"
assert_exit_code 1 "export without a path fails" \
    bash "$TM_EXCLUSIONS" --export-brewfile
assert_exit_code 1 "export with an empty path fails" \
    bash "$TM_EXCLUSIONS" --export-brewfile ""
assert_exit_code 1 "export rejects --dry-run" \
    bash "$TM_EXCLUSIONS" --dry-run --export-brewfile "$TEST_DIR/work/x"
assert_exit_code 1 "export rejects --report-only" \
    bash "$TM_EXCLUSIONS" --report-only --export-brewfile "$TEST_DIR/work/x"
assert_exit_code 1 "export rejects --inventory" \
    bash "$TM_EXCLUSIONS" --inventory --export-brewfile "$TEST_DIR/work/x"

export EDITOR="$TEST_DIR/bin/sudo"
truncate_calls
for config_option in --help --version --list --edit --init; do
    run_cli 1 "$TEST_DIR/out-command-first" "$config_option" --export-brewfile "$TEST_DIR/work/x"
    assert_file_contains "$TEST_DIR/out-command-first" "Cannot combine --export-brewfile" \
        "$config_option followed by export reports a conflict"
    run_cli 1 "$TEST_DIR/out-export-first" --export-brewfile "$TEST_DIR/work/x" "$config_option"
    assert_file_contains "$TEST_DIR/out-export-first" "Cannot combine --export-brewfile" \
        "export followed by $config_option reports a conflict"
done
assert_exit_code 1 "help rejects the equals form of export" \
    bash "$TM_EXCLUSIONS" --help "--export-brewfile=$TEST_DIR/work/x"
assert_true "conflicts create no user config" not test -e "$HOME/.config/tm_exclusions"
assert_eq "" "$(cat "$SUDO_CALLS")" "conflicts never invoke the editor stub"
assert_eq "" "$(cat "$BREW_CALLS")" "conflicts never invoke brew"

echo ""
echo "--- Standard modes and --inventory produce no Brewfile ---"
truncate_calls
rm -f "$TM_EXCLUSIONS_REPORT"
run_cli 0 "$TEST_DIR/out-inv" --report-only --inventory
assert_true "report-only with inventory writes no Brewfile here" \
    not test -e "$TEST_DIR/Brewfile"
assert_true "report-only with inventory writes no Brewfile in the work dir" \
    not test -e "$TEST_DIR/work/auto-Brewfile"
assert_true "report-only still collects the inventory" \
    grep -q "=== Inventory (informational) ===" "$TM_EXCLUSIONS_REPORT"
run_cli 0 "$TEST_DIR/out-dry" --dry-run
assert_true "standard runs never invoke brew bundle" not grep -q "^bundle " "$BREW_CALLS"
assert_true "dry-run writes no Brewfile" not test -e "$TEST_DIR/Brewfile"
assert_true "dry-run still writes its report" test -s "$TM_EXCLUSIONS_REPORT"

echo ""
echo "--- --export-brewfile=<file> form and --help ---"
truncate_calls
run_cli 0 "$TEST_DIR/out-eqform" "--export-brewfile=$TEST_DIR/work/eq-Brewfile"
assert_file_contains "$TEST_DIR/work/eq-Brewfile" 'brew "wget"' \
    "the --export-brewfile=<file> form works"
assert_true "--help (en) documents --export-brewfile" grep -q -- "--export-brewfile" <<EOF
$(bash "$TM_EXCLUSIONS" --help)
EOF
assert_true "--help (fr) documents --export-brewfile" grep -q -- "--export-brewfile" <<EOF
$(bash "$TM_EXCLUSIONS" --lang fr --help)
EOF

# A suite that ran nothing must never pass.
if [[ "$TESTS_RUN" -le 0 ]]; then
    echo "FAIL: no assertion was executed" >&2
    exit 1
fi
test_summary
