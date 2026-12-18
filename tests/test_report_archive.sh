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
echo "--- Archive is owner-only even when the previous report was 0644 ---"
printf 'WORLD READABLE\n' > "$LAST"
chmod 644 "$LAST"
age_file "$LAST" 202601040800
run_cli 0 "$TEST_DIR/out-mode" --report-only
assert_file_contains "$CONF_DIR/report_20260104.txt" "WORLD READABLE" "0644 report is archived"
# GNU stat first: on Linux `stat -f` is a filesystem query that also succeeds.
mode="$(stat -c '%a' "$CONF_DIR/report_20260104.txt" 2>/dev/null || stat -f '%Lp' "$CONF_DIR/report_20260104.txt")"
assert_eq "600" "$mode" "archive of a 0644 report is set to 0600"

echo ""
echo "--- Symbolic link destination is written through, not archived ---"
mkdir -p "$TEST_DIR/linkdir"
printf 'LINK TARGET OLD\n' > "$TEST_DIR/linkdir/target.txt"
ln -s "$TEST_DIR/linkdir/target.txt" "$TEST_DIR/linkdir/link.txt"
TM_EXCLUSIONS_REPORT="$TEST_DIR/linkdir/link.txt" run_cli 0 "$TEST_DIR/out-link" --report-only
assert_true "the link is still a symbolic link" test -L "$TEST_DIR/linkdir/link.txt"
assert_true "the link target holds the new report" not grep -q "LINK TARGET OLD" "$TEST_DIR/linkdir/target.txt"
archives=0
for f in "$TEST_DIR"/linkdir/report_*.txt; do [[ -e "$f" ]] && archives=$((archives + 1)); done
assert_eq "0" "$archives" "no archive is created for a symbolic link"

echo ""
echo "--- Archive failure is counted in the saved report ---"
if [[ "$(id -u)" -eq 0 ]]; then
    test_skip root "a 0555 directory does not block renames for root"
else
    mkdir -p "$TEST_DIR/rodir"
    printf 'RO DIR OLD\n' > "$TEST_DIR/rodir/mine.txt"
    chmod 555 "$TEST_DIR/rodir"
    TM_EXCLUSIONS_REPORT="$TEST_DIR/rodir/mine.txt" bash "$TM_EXCLUSIONS" --report-only > "$TEST_DIR/out-rodir" 2>&1 || true
    chmod 755 "$TEST_DIR/rodir"
    assert_output_contains "Could not archive the previous report" "archive failure is warned about" \
        cat "$TEST_DIR/out-rodir"
    assert_true "saved report no longer holds the old content" not grep -q "RO DIR OLD" "$TEST_DIR/rodir/mine.txt"
    assert_true "saved report counts the archive error" grep -Eq '^Errors:[[:space:]]*[1-9]' "$TEST_DIR/rodir/mine.txt"
fi

echo ""
echo "--- A failed write restores the previous report ---"
mkdir -p "$TEST_DIR/restore"
printf 'RESTORE ME\n' > "$TEST_DIR/restore/chmod_fail_report.txt"
age_file "$TEST_DIR/restore/chmod_fail_report.txt" 202601050800
mkdir -p "$TEST_DIR/chmod-bin"
REAL_CHMOD="$(command -v chmod)"
cat > "$TEST_DIR/chmod-bin/chmod" <<STUB
#!/bin/bash
# Fails only for the new (still empty) report; the previous one is chmodded
# before the rename under its own name and must keep working.
case "\$*" in *chmod_fail_report.txt) [ -s "$TEST_DIR/restore/chmod_fail_report.txt" ] && exec "$REAL_CHMOD" "\$@"; exit 1 ;; esac
exec "$REAL_CHMOD" "\$@"
STUB
"$REAL_CHMOD" +x "$TEST_DIR/chmod-bin/chmod"
PATH="$TEST_DIR/chmod-bin:$PATH" TM_EXCLUSIONS_REPORT="$TEST_DIR/restore/chmod_fail_report.txt" \
    bash "$TM_EXCLUSIONS" --report-only > "$TEST_DIR/out-restore" 2>&1 || true
assert_file_contains "$TEST_DIR/restore/chmod_fail_report.txt" "RESTORE ME" \
    "previous report is back in place after the new write failed"
archives=0
for f in "$TEST_DIR"/restore/report_*.txt; do [[ -e "$f" ]] && archives=$((archives + 1)); done
assert_eq "0" "$archives" "no stray archive is left after the restore"

echo ""
echo "--- A report already named like its own archive keeps both reports ---"
mkdir -p "$TEST_DIR/selfname"
printf 'SELF OLD\n' > "$TEST_DIR/selfname/report_20260102.txt"
age_file "$TEST_DIR/selfname/report_20260102.txt" 202601020800
(cd "$TEST_DIR/selfname" && TM_EXCLUSIONS_REPORT=./report_20260102.txt bash "$TM_EXCLUSIONS" --report-only > "$TEST_DIR/out-selfname" 2>&1) || true
assert_file_contains "$TEST_DIR/selfname/report_20260102_2.txt" "SELF OLD" \
    "the old report goes to the next free archive name"
assert_file_contains "$TEST_DIR/selfname/report_20260102.txt" "Host:" \
    "the new report is written under the requested name"

echo ""
echo "--- A report named like its archive in another letter case keeps both reports ---"
mkdir -p "$TEST_DIR/casename"
printf 'CASE OLD\n' > "$TEST_DIR/casename/REPORT_20260102.TXT"
age_file "$TEST_DIR/casename/REPORT_20260102.TXT" 202601020800
TM_EXCLUSIONS_REPORT="$TEST_DIR/casename/REPORT_20260102.TXT" bash "$TM_EXCLUSIONS" --report-only > "$TEST_DIR/out-casename" 2>&1 || true
assert_file_contains "$TEST_DIR/casename/report_20260102_2.txt" "CASE OLD" \
    "the old report is kept under a distinct archive name"
assert_file_contains "$TEST_DIR/casename/REPORT_20260102.TXT" "Host:" \
    "the new report is written under the requested name"

echo ""
echo "--- A restore that fails announces where the previous report is ---"
mkdir -p "$TEST_DIR/restorefail" "$TEST_DIR/mv-bin"
printf 'RESTORE FAIL OLD\n' > "$TEST_DIR/restorefail/chmod_fail_report.txt"
age_file "$TEST_DIR/restorefail/chmod_fail_report.txt" 202601070800
REAL_MV="$(command -v mv)"
cat > "$TEST_DIR/mv-bin/mv" <<STUB
#!/bin/bash
# Only the restore (mv -f archive dest) fails.
case "\$1 \$2" in "-f --") exit 1 ;; esac
exec "$REAL_MV" "\$@"
STUB
"$REAL_CHMOD" +x "$TEST_DIR/mv-bin/mv"
cat > "$TEST_DIR/chmod-bin/chmod" <<STUB
#!/bin/bash
case "\$*" in *restorefail/chmod_fail_report.txt)
    [ -s "$TEST_DIR/restorefail/chmod_fail_report.txt" ] && exec "$REAL_CHMOD" "\$@"; exit 1 ;; esac
exec "$REAL_CHMOD" "\$@"
STUB
PATH="$TEST_DIR/mv-bin:$TEST_DIR/chmod-bin:$PATH" TM_EXCLUSIONS_REPORT="$TEST_DIR/restorefail/chmod_fail_report.txt" \
    bash "$TM_EXCLUSIONS" --report-only > "$TEST_DIR/out-restorefail" 2>&1 || true
assert_file_contains "$TEST_DIR/restorefail/report_20260107.txt" "RESTORE FAIL OLD" \
    "the previous report stays in its archive when the restore fails"
assert_output_contains "report_20260107.txt" "the archive path is announced when the restore fails" \
    cat "$TEST_DIR/out-restorefail"

echo ""
echo "--- A restore never overwrites a report published meanwhile ---"
mkdir -p "$TEST_DIR/publish"
printf 'PUBLISH OLD\n' > "$TEST_DIR/publish/chmod_fail_report.txt"
age_file "$TEST_DIR/publish/chmod_fail_report.txt" 202601060800
cat > "$TEST_DIR/chmod-bin/chmod" <<STUB
#!/bin/bash
# The previous report is chmodded under its own name first (still non-empty).
# When the new empty file is chmodded, simulate a concurrent run publishing
# its report there, then fail so the restore path runs.
case "\$*" in *publish/chmod_fail_report.txt)
    if [ -s "$TEST_DIR/publish/chmod_fail_report.txt" ]; then exec "$REAL_CHMOD" "\$@"; fi
    printf 'PUBLISHED BY ANOTHER RUN\n' > "$TEST_DIR/publish/chmod_fail_report.txt"; exit 1 ;; esac
exec "$REAL_CHMOD" "\$@"
STUB
PATH="$TEST_DIR/chmod-bin:$PATH" TM_EXCLUSIONS_REPORT="$TEST_DIR/publish/chmod_fail_report.txt" \
    bash "$TM_EXCLUSIONS" --report-only > "$TEST_DIR/out-publish" 2>&1 || true
assert_file_contains "$TEST_DIR/publish/chmod_fail_report.txt" "PUBLISHED BY ANOTHER RUN" \
    "the report published meanwhile is kept"
assert_file_contains "$TEST_DIR/publish/report_20260106.txt" "PUBLISH OLD" \
    "the previous report stays safe in its archive"
assert_output_contains "report_20260106.txt" "the kept archive is announced when the destination holds other content" \
    cat "$TEST_DIR/out-publish"

echo ""
echo "--- A dangling symlink holding the archive name is never replaced ---"
mkdir -p "$TEST_DIR/dangling"
printf 'DANGLING OLD\n' > "$TEST_DIR/dangling/mine.txt"
age_file "$TEST_DIR/dangling/mine.txt" 202601020800
ln -s "$TEST_DIR/dangling/missing-target" "$TEST_DIR/dangling/report_20260102.txt"
TM_EXCLUSIONS_REPORT="$TEST_DIR/dangling/mine.txt" run_cli 0 "$TEST_DIR/out-dangling" --report-only
assert_true "the dangling symlink is left in place" test -L "$TEST_DIR/dangling/report_20260102.txt"
assert_true "the dangling symlink target was not created" not test -e "$TEST_DIR/dangling/missing-target"
assert_file_contains "$TEST_DIR/dangling/report_20260102_2.txt" "DANGLING OLD" \
    "the archive goes to the next free name"

echo ""
echo "--- Concurrent archivers never share one archive name ---"
mkdir -p "$TEST_DIR/race"
for i in 1 2 3 4 5 6; do
    printf 'RACE %s\n' "$i" > "$TEST_DIR/race/r$i.txt"
    age_file "$TEST_DIR/race/r$i.txt" 202601020800
done
for i in 1 2 3 4 5 6; do
    TM_EXCLUSIONS_REPORT="$TEST_DIR/race/r$i.txt" bash "$TM_EXCLUSIONS" --report-only > "$TEST_DIR/out-race$i" 2>&1 &
done
wait
raced=0
for i in 1 2 3 4 5 6; do
    if grep -qh "^RACE $i\$" "$TEST_DIR"/race/report_20260102*.txt 2>/dev/null; then raced=$((raced + 1)); fi
done
assert_eq "6" "$raced" "all six concurrent previous reports survive in distinct archives"

echo ""
echo "--- Concurrent runs on the same report neither lose nor corrupt it ---"
mkdir -p "$TEST_DIR/same"
printf 'SAME OLD\n' > "$TEST_DIR/same/mine.txt"
age_file "$TEST_DIR/same/mine.txt" 202601020800
for i in 1 2 3 4 5 6; do
    TM_EXCLUSIONS_REPORT="$TEST_DIR/same/mine.txt" bash "$TM_EXCLUSIONS" --report-only > "$TEST_DIR/out-same$i" 2>&1 &
done
wait
assert_true "the shared report still exists after concurrent runs" test -s "$TEST_DIR/same/mine.txt"
assert_file_contains "$TEST_DIR/same/mine.txt" "Host:" "the shared report holds a complete new report"
assert_true "the old content survives in exactly one archive" \
    test "$(cat "$TEST_DIR"/same/report_*.txt 2>/dev/null | grep -c '^SAME OLD$')" -eq 1
leftover=0
for f in "$TEST_DIR"/same/.report_archiving.*; do [[ -e "$f" ]] && leftover=$((leftover + 1)); done
assert_eq "0" "$leftover" "no private temporary name is left behind"

echo ""
echo "--- French locale announces the archive ---"
printf 'FR OLD\n' > "$LAST"
age_file "$LAST" 202601030800
run_cli 0 "$TEST_DIR/out-fr" --lang fr --report-only
assert_output_contains "Rapport précédent archivé" "French run announces the archive" \
    cat "$TEST_DIR/out-fr"
assert_true "French run created report_20260103.txt" test -f "$CONF_DIR/report_20260103.txt"

test_summary
