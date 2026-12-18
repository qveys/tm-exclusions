#!/usr/bin/env bash
# test_report_archive.sh — archive the previous saved report before a new one
# replaces it: an existing report file is renamed to report_YYYYMMDD.txt (the
# date it was written) in the same directory, with a numeric suffix when that
# name is taken. Covers the default path, a custom TM_EXCLUSIONS_REPORT, the
# first run (nothing to archive), same-day collisions, a non-regular
# destination (/dev/null) and the Desktop copy (never archived).
# Everything runs against a mktemp -d tree, a fake HOME and a stub tmutil.
# Run: bash tests/test_report_archive.sh
set -euo pipefail

export LANG=C LC_ALL=C
export TM_EXCLUSIONS_SKIP_INVENTORY=1 TM_EXCLUSIONS_SKIP_DU=1
unset TM_EXCLUSIONS_REPORT TM_EXCLUSIONS_REPORT_DESKTOP NO_COLOR

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tm-report-archive.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
export HOME="$TEST_DIR/home"
mkdir -p "$HOME/.config/tm_exclusions" "$TEST_DIR/bin"
: > "$HOME/.config/tm_exclusions/custom.conf"

cat > "$TEST_DIR/bin/tmutil" <<'STUB'
#!/bin/sh
if [ "$1" = isexcluded ]; then printf '[Included] %s\n' "$2"; fi
exit 0
STUB
chmod +x "$TEST_DIR/bin/tmutil"
export PATH="$TEST_DIR/bin:$PATH"

CONF_DIR="$HOME/.config/tm_exclusions"
LAST="$CONF_DIR/last_report.txt"

# Portable "set mtime to YYYYMMDDhhmm" (touch -t works on BSD and GNU).
age_file() { touch -t "$2" "$1"; }

echo "--- First run: nothing to archive ---"
run_cli 0 "$TEST_DIR/out-first" --report-only
assert_true "first run writes last_report.txt" test -f "$LAST"
archives=0
for f in "$CONF_DIR"/report_*.txt; do [[ -e "$f" ]] && archives=$((archives + 1)); done
assert_eq "0" "$archives" "first run creates no archive"

echo ""
echo "--- Second run archives the previous report under its own date ---"
printf 'PREVIOUS REPORT\n' > "$LAST"
age_file "$LAST" 202601021200
run_cli 0 "$TEST_DIR/out-second" --report-only
assert_true "previous report archived as report_20260102.txt" test -f "$CONF_DIR/report_20260102.txt"
assert_file_contains "$CONF_DIR/report_20260102.txt" "PREVIOUS REPORT" \
    "archive keeps the previous report content"
assert_true "new last_report.txt is the fresh report" not grep -q "PREVIOUS REPORT" "$LAST"
assert_output_contains "report_20260102.txt" "run announces the archive path" \
    cat "$TEST_DIR/out-second"

echo ""
echo "--- Same-day collision never overwrites an archive ---"
printf 'SECOND SAME DAY\n' > "$LAST"
age_file "$LAST" 202601020900
run_cli 0 "$TEST_DIR/out-collision" --report-only
assert_file_contains "$CONF_DIR/report_20260102.txt" "PREVIOUS REPORT" \
    "existing archive is left untouched"
assert_file_contains "$CONF_DIR/report_20260102_2.txt" "SECOND SAME DAY" \
    "collision gets a _2 suffix"

echo ""
echo "--- Custom TM_EXCLUSIONS_REPORT: archive beside it ---"
mkdir -p "$TEST_DIR/custom"
printf 'CUSTOM OLD\n' > "$TEST_DIR/custom/mine.txt"
age_file "$TEST_DIR/custom/mine.txt" 202512311200
TM_EXCLUSIONS_REPORT="$TEST_DIR/custom/mine.txt" run_cli 0 "$TEST_DIR/out-custom" --report-only
assert_file_contains "$TEST_DIR/custom/report_20251231.txt" "CUSTOM OLD" \
    "archive is created next to a custom report path"
assert_true "custom report file holds the new report" not grep -q "CUSTOM OLD" "$TEST_DIR/custom/mine.txt"

echo ""
echo "--- Non-regular destination (/dev/null) is not archived ---"
TM_EXCLUSIONS_REPORT=/dev/null run_cli 0 "$TEST_DIR/out-devnull" --report-only
assert_true "/dev/null is still a character device" test -c /dev/null

echo ""
echo "--- Desktop copy is overwritten, never archived ---"
mkdir -p "$HOME/Desktop"
printf 'OLD DESKTOP\n' > "$HOME/Desktop/tm-exclusions_last_report.txt"
run_cli 0 "$TEST_DIR/out-desktop" --report-only --desktop-report
assert_true "no archive created on the Desktop" \
    not test -e "$HOME/Desktop/report_$(date +%Y%m%d).txt"
assert_true "Desktop copy replaced by the new report" \
    not grep -q "OLD DESKTOP" "$HOME/Desktop/tm-exclusions_last_report.txt"

echo ""
echo "--- French locale announces the archive ---"
printf 'FR OLD\n' > "$LAST"
age_file "$LAST" 202601030800
run_cli 0 "$TEST_DIR/out-fr" --lang fr --report-only
assert_output_contains "Rapport précédent archivé" "French run announces the archive" \
    cat "$TEST_DIR/out-fr"
assert_true "French run created report_20260103.txt" test -f "$CONF_DIR/report_20260103.txt"

test_summary
