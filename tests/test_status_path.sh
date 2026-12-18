#!/usr/bin/env bash
# shellcheck disable=SC2329,SC2016,SC2030,SC2031 # helpers run indirectly; bash -c bodies expand their own arguments
# test_status_path.sh — Time Machine status of one path (--status, --children, #224)
#
# tmutil is stubbed: it answers [Excluded]/[Included] from a list (a parent in
# the list also covers its descendants, like the real inherited exclusion),
# answers an unrecognized text for "weird" paths, fails for "broken" paths, and
# logs every call so the suite can prove the command only reads.
#
# Verifies:
#   - the effective status of a file or directory, inherited exclusions included
#   - --children: one level only, hidden entries, empty directory, byte order,
#     names with spaces and tabs
#   - missing target, --children on a file, unreadable/unrecognized answers:
#     diagnostics and a non-zero exit; a failed query is never "included"
#   - no mutation, no sudo, config and saved report untouched
#   - usage errors, French output, help text
# Run: bash tests/test_status_path.sh   (Bash 3.2 and 5)
set -euo pipefail

export LANG=C
export LC_ALL=C
export TM_EXCLUSIONS_SKIP_INVENTORY=1
export TM_EXCLUSIONS_SKIP_DU=1
unset NO_COLOR TM_EXCLUSIONS_STATUS_JOBS TM_EXCLUSIONS_DEBUG_FIFO

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd)"
trap 'chmod -R u+rwx "$WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

S_HOME="$WORK/home"
S_BIN="$WORK/bin"
mkdir -p "$S_HOME" "$S_BIN"
export TM_LOG="$WORK/tmutil.log"
export SUDO_LOG="$WORK/sudo.log"
export EXCLUDED_LIST="$WORK/excluded.list"

cat > "$S_BIN/tmutil" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TM_LOG"
[ "$1" = isexcluded ] || exit 0
p="$2"
case "$p" in
    */broken*) exit 1 ;;
    */weird*) printf 'Something else: %s\n' "$p"; exit 0 ;;
esac
while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$p" in
        "$line"|"$line"/*) printf '[Excluded]    %s\n' "$p"; exit 0 ;;
    esac
done < "$EXCLUDED_LIST"
printf '[Included]    %s\n' "$p"
STUB
cat > "$S_BIN/sudo" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_LOG"
exit 1
STUB
chmod +x "$S_BIN/"*

# --- fixtures -------------------------------------------------------------
TREE="$WORK/tree"
mkdir -p "$TREE/Zed" "$TREE/alpha" "$TREE/.hidden" "$TREE/sp ace" "$TREE/tab	dir" \
    "$TREE/alpha/deep" "$TREE/emptydir" "$TREE/skipme"
: > "$TREE/file.txt"
: > "$TREE/.dotfile"
: > "$TREE/alpha/inner.txt"
: > "$TREE/weird.txt"
: > "$TREE/broken.txt"
printf '%s\n' "$TREE/skipme" "$TREE/alpha" > "$EXCLUDED_LIST"

# Pre-existing config and report must come out byte for byte identical.
mkdir -p "$S_HOME/.config/tm_exclusions"
printf 'path|~/keep-me|existing\n' > "$S_HOME/.config/tm_exclusions/custom.conf"
printf 'previous report\n' > "$S_HOME/.config/tm_exclusions/last_report.txt"
SUM_BEFORE="$(cksum "$S_HOME/.config/tm_exclusions/custom.conf" "$S_HOME/.config/tm_exclusions/last_report.txt")"

OUT="$WORK/out"
ERR="$WORK/err"
RC=0
run_status() {
    RC=0
    : > "$TM_LOG"
    rm -f "$SUDO_LOG"
    env HOME="$S_HOME" PATH="${TEST_SHIM_DIR}:$S_BIN:/usr/bin:/bin" \
        bash "$TM_EXCLUSIONS" "$@" > "$OUT" 2> "$ERR" || RC=$?
}
out_has() { grep -Fxq -- "$1" "$OUT"; }
out_lacks() { ! grep -Fq -- "$1" "$OUT"; }
err_has() { grep -Fq -- "$1" "$ERR"; }

echo "status of one path (--status, --children)"
echo "========================================"

echo ""
echo "--- A single file or directory ---"
run_status --status "$TREE/file.txt"
assert_eq 0 "$RC" "an included file exits 0"
assert_true "it is reported included" out_has "included  $TREE/file.txt"
run_status --status "$TREE/skipme"
assert_true "an excluded directory is reported excluded" out_has "excluded  $TREE/skipme"
run_status --status "$TREE/alpha/inner.txt"
assert_true "a file below an excluded parent is excluded (inherited)" \
    out_has "excluded  $TREE/alpha/inner.txt"
run_status --status "$TREE/alpha/"
assert_true "a trailing slash is part of the path handed to tmutil" out_has "excluded  $TREE/alpha/"
assert_true "tmutil received the slash" grep -Fxq "isexcluded $TREE/alpha/" "$TM_LOG"
run_status --status "$TREE/sp ace"
assert_true "spaces in the name survive" out_has "included  $TREE/sp ace"
run_status --status "/"
assert_eq 0 "$RC" "a path outside the home directory works (/)"
run_status --status "$TREE/file.txt" --lang fr
assert_true "--lang fr names the status in French" out_has "inclus  $TREE/file.txt"
(cd "$TREE" && RC=0 && env HOME="$S_HOME" PATH="${TEST_SHIM_DIR}:$S_BIN:/usr/bin:/bin" \
    bash "$TM_EXCLUSIONS" --status file.txt > "$OUT" 2> "$ERR") || true
assert_true "a relative path is shown as given" out_has "included  file.txt"
assert_true "a relative path reaches tmutil as an absolute one" \
    grep -Fxq "isexcluded $TREE/file.txt" "$TM_LOG"

echo ""
echo "--- --children: one level, hidden entries, order, odd names ---"
run_status --status "$TREE" --children
# broken.txt (failing tmutil) and weird.txt (unrecognized answer) must never
# read as included; the rest is listed regular names first, then dot names.
expected="included  $TREE
included  $TREE/Zed
excluded  $TREE/alpha
unknown  $TREE/broken.txt
included  $TREE/emptydir
included  $TREE/file.txt
excluded  $TREE/skipme
included  $TREE/sp ace
included  $TREE/tab	dir
unknown  $TREE/weird.txt
included  $TREE/.dotfile
included  $TREE/.hidden"
actual="$(cat "$OUT")"
assert_eq "$expected" "$actual" "entries are listed one level down in byte order, hidden last"
assert_true "a nested entry is not listed" out_lacks "$TREE/alpha/deep"
assert_true "a tab in a name survives" grep -Fq "$TREE/tab	dir" "$OUT"
assert_eq 1 "$RC" "unreadable and unrecognized answers make the listing exit non-zero"
run_status --status "$TREE/alpha" --children
assert_true "an inherited exclusion is shown on the children" \
    out_has "excluded  $TREE/alpha/inner.txt"
assert_true "children of an excluded directory include its subdirectory" \
    out_has "excluded  $TREE/alpha/deep"
mkdir -p "$TREE/onlyhidden"
: > "$TREE/onlyhidden/.secret"
run_status --status "$TREE/onlyhidden/" --children
assert_eq 0 "$RC" "a fully readable listing exits 0"
assert_true "hidden entries alone are listed" out_has "included  $TREE/onlyhidden/.secret"
assert_true "a trailing slash is not doubled in the entries" out_lacks "onlyhidden//"
run_status --status "$TREE/emptydir" --children
assert_eq 0 "$RC" "an empty directory exits 0"
assert_true "an empty directory gives an explicit result" out_has "Empty directory: no entries to check."

mkdir "$TREE/broken-empty"
run_status --status "$TREE/broken-empty" --children
assert_eq 1 "$RC" "an unreadable status fails even for an empty directory"
assert_true "the empty directory's status is unknown" out_has "unknown  $TREE/broken-empty"
assert_true "the empty listing is still explained" out_has "Empty directory: no entries to check."
assert_true "the status failure is summarized" err_has "Time Machine status unknown"

echo ""
echo "--- Diagnostics and failures ---"
run_status --status "$TREE/missing"
assert_eq 1 "$RC" "a missing target exits non-zero"
assert_true "a missing target is explained" err_has "Path not found: $TREE/missing"
assert_true "a missing target is not queried" test ! -s "$TM_LOG"
run_status --status "$TREE/file.txt" --children
assert_eq 1 "$RC" "--children on a file exits non-zero"
assert_true "--children on a file is explained" err_has "--children needs a directory: $TREE/file.txt"
run_status --status "$TREE/broken.txt"
assert_eq 1 "$RC" "an unreadable status exits non-zero"
assert_true "an unreadable status is shown as unknown" out_has "unknown  $TREE/broken.txt"
assert_true "an unreadable status is never shown as included" out_lacks "included  $TREE/broken.txt"
assert_true "the failure is explained" err_has "Time Machine status unknown"
run_status --status "$TREE/weird.txt"
assert_eq 1 "$RC" "an unrecognized answer exits non-zero"
assert_true "an unrecognized answer is unknown" out_has "unknown  $TREE/weird.txt"
run_status --status
assert_eq 1 "$RC" "--status without a path exits non-zero"
assert_true "the missing operand is reported" err_has "Missing required arguments."
run_status --children
assert_eq 1 "$RC" "--children alone exits non-zero"
assert_true "--children alone is explained" err_has "--children requires --status <path>."
run_status --status "$TREE/file.txt" --uninstall
assert_eq 1 "$RC" "--status with --uninstall is a conflict"
run_status --audit --status "$TREE/file.txt"
assert_eq 1 "$RC" "--status with --audit is a conflict"
if [[ "${EUID}" -ne 0 ]]; then
    mkdir -p "$TREE/locked"
    chmod 000 "$TREE/locked"
    run_status --status "$TREE/locked" --children
    assert_eq 1 "$RC" "an unlistable directory exits non-zero"
    assert_true "an unlistable directory is not shown as empty" out_lacks "Empty directory"
    assert_true "an unlistable directory is explained" err_has "Cannot list the directory"
    chmod 755 "$TREE/locked"
else
    test_skip "running as root" "unlistable directory"
fi

echo ""
echo "--- Read-only ---"
run_status --status "$TREE" --children
assert_eq 0 "$(grep -Ec 'addexclusion|removeexclusion' "$TM_LOG" || true)" "no exclusion mutation"
assert_true "tmutil was only asked for statuses" test "$(grep -vc '^isexcluded ' "$TM_LOG" || true)" -eq 0
assert_true "sudo was never called" test ! -s "$SUDO_LOG"
assert_eq "$SUM_BEFORE" "$(cksum "$S_HOME/.config/tm_exclusions/custom.conf" "$S_HOME/.config/tm_exclusions/last_report.txt")" \
    "the existing config and saved report are untouched"
EMPTY_HOME="$WORK/emptyhome"
mkdir -p "$EMPTY_HOME"
RC=0
env HOME="$EMPTY_HOME" PATH="${TEST_SHIM_DIR}:$S_BIN:/usr/bin:/bin" \
    bash "$TM_EXCLUSIONS" --status "$TREE/file.txt" > "$OUT" 2> "$ERR" || RC=$?
assert_true "no config directory is created" test ! -e "$EMPTY_HOME/.config"
for first in status init; do
    RC=0
    if [[ "$first" = status ]]; then
        set -- --status "$TREE/file.txt" --init
    else
        set -- --init --status "$TREE/file.txt"
    fi
    env HOME="$EMPTY_HOME" PATH="${TEST_SHIM_DIR}:$S_BIN:/usr/bin:/bin" \
        bash "$TM_EXCLUSIONS" "$@" > "$OUT" 2> "$ERR" || RC=$?
    assert_eq 1 "$RC" "--status and --init are incompatible ($first first)"
    assert_true "the conflict is explained ($first first)" err_has "Cannot combine --audit"
    assert_true "the conflict creates no config ($first first)" test ! -e "$EMPTY_HOME/.config"
done


echo ""
echo "--- Help ---"
run_status --help
assert_true "--help documents --status" grep -Fq -- "--status <path>" "$OUT"
assert_true "--help documents --children" grep -Fq -- "--children" "$OUT"
run_status --help --lang fr
assert_true "the French help documents --status" grep -Fq -- "--status <chemin>" "$OUT"

test_summary
