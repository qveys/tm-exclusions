#!/usr/bin/env bash
# shellcheck disable=SC2329,SC2016,SC2030,SC2031 # helpers run indirectly; bash -c bodies expand their own arguments
# test_clean_stale.sh — opt-in cleanup of stale fixed-path exclusions (#232)
#
# The fixed-path list is a stubbed plutil answer (a text file, one path per
# line); tmutil and sudo are stubs. A stubbed `sudo tmutil removeexclusion -p`
# deletes the line from that list, so the verification step reads a real change.
# The confirmation prompt needs a terminal: the interactive cases run the CLI
# under `script` (a pseudo terminal); without it those cases are skipped, loudly.
#
# Verifies:
#   - only entries confirmed missing, inside the root and shown in the preview
#     are removed; existing paths, paths outside the root, still-named paths
#     and unclear states are left alone
#   - --dry-run, a declined prompt, EOF and no terminal remove nothing and never
#     start sudo
#   - an unavailable fixed-path source is a clear error
#   - a target that reappears, or an entry that vanished, after the preview is
#     skipped; a refused or unverified removal fails the run and is reported
#   - tmutil/sudo are only called for `removeexclusion -p`; config untouched
# Run: bash tests/test_clean_stale.sh   (Bash 3.2 and 5)
set -euo pipefail

export LANG=C
export LC_ALL=C
export TM_EXCLUSIONS_SKIP_INVENTORY=1
export TM_EXCLUSIONS_SKIP_DU=1
unset NO_COLOR TM_EXCLUSIONS_STATUS_JOBS TM_EXCLUSIONS_DEBUG_FIFO TM_EXCLUSIONS_MDFIND

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd)"
trap 'chmod -R u+rwx "$WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

C_HOME="$WORK/home"
C_BIN="$WORK/bin"
mkdir -p "$C_HOME/.config/tm_exclusions" "$C_BIN"
export TM_LOG="$WORK/tmutil.log"
export SUDO_LOG="$WORK/sudo.log"
export PL_DATA="$WORK/skippaths.data"
export PL_VANISH="$WORK/vanish.flag"
export TM_EXCLUSIONS_TM_PLIST="$WORK/prefs.plist"
: > "$TM_EXCLUSIONS_TM_PLIST"
printf 'path|~/keep-me|existing\n' > "$C_HOME/.config/tm_exclusions/custom.conf"

cat > "$C_BIN/plutil" <<'STUB'
#!/bin/sh
[ "$1" = -extract ] || exit 2
key="$2"
case "${PL_MODE:-ok}" in
    deny) echo "$6: Operation not permitted" >&2; exit 1 ;;
esac
case "$key" in
    SkipPaths) wc -l < "$PL_DATA" | tr -d ' ' ;;
    SkipPaths.*)
        n="${key#SkipPaths.}"
        value="$(sed -n "$((n + 1))p" "$PL_DATA")"
        if [ "$4" = -n ]; then printf '%s' "$value"; else printf '%s\n' "$value"; fi
        ;;
esac
STUB
# tmutil removes a fixed-path entry from the list unless the path is "refused"
# (exit 1) or "silent" (exit 0 but the entry stays: an unverified removal).
# SUDO_AVAILABLE=0 makes sudo refuse every call.
cat > "$C_BIN/tmutil" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TM_LOG"
if [ "$1" = removeexclusion ] && [ "$2" = -p ]; then
    case "$3" in
        */refused*) exit 1 ;;
        */silent*) exit 0 ;;
    esac
    grep -vxF -- "$3" "$PL_DATA" > "$PL_DATA.new" || true
    if [ -f "$PL_VANISH" ]; then
        grep -vxFf "$PL_VANISH" "$PL_DATA.new" > "$PL_DATA.filtered" || true
        mv "$PL_DATA.filtered" "$PL_DATA.new"
        rm "$PL_VANISH"
    fi
    mv "$PL_DATA.new" "$PL_DATA"
    exit 0
fi
[ "$1" = isexcluded ] && printf '[Included] %s\n' "$2"
exit 0
STUB
cat > "$C_BIN/sudo" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_LOG"
[ "${SUDO_AVAILABLE:-1}" = 1 ] || exit 1
case "$1" in
    -n)
        # SUDO_NOPASS=0: no cached or passwordless credentials, `-n` refuses.
        [ "${SUDO_NOPASS:-1}" = 1 ] || exit 1
        shift
        [ "$1" = true ] && exit 0
        exec "$@"
        ;;
    -v) exit 0 ;;
    tmutil) shift; exec tmutil "$@" ;;
esac
exit 1
STUB
chmod +x "$C_BIN/"*

# --- fixtures -------------------------------------------------------------
ROOT_DIR="$WORK/ws"
OTHER="$WORK/elsewhere"
mkdir -p "$ROOT_DIR/live" "$ROOT_DIR/managed_parent" "$OTHER" "$ROOT_DIR/locked/inner"
GONE1="$ROOT_DIR/gone one"
GONE2="$ROOT_DIR/ünï \"q\" 'x'/sub"
GONE3="$ROOT_DIR/deep/er/gone"
OUTSIDE="$OTHER/gone"
LIVE="$ROOT_DIR/live"
NAMED="$ROOT_DIR/managed_parent/named"
REFUSED="$ROOT_DIR/refused"
SILENT="$ROOT_DIR/silent"
UNMOUNTED="/Volumes/tm-exclusions-test-volume-that-is-not-mounted/ws"
LOCKED="$ROOT_DIR/locked/inner/gone"

CONF="$WORK/clean.conf"
printf 'path|%s|a static rule still names it\n' "$NAMED" > "$CONF"

reset_list() {
    {
        printf '%s\n' "$GONE1" "$GONE2" "$GONE3" "$OUTSIDE" "$LIVE" "$NAMED" "$UNMOUNTED"
    } > "$PL_DATA"
}
reset_list

OUT="$WORK/out"
ERR="$WORK/err"
RC=0
SUM_BEFORE="$(cksum "$C_HOME/.config/tm_exclusions/custom.conf")"
out_has() { grep -Fq -- "$1" "$OUT"; }
err_has() { grep -Fq -- "$1" "$ERR"; }
in_list() { grep -Fxq -- "$1" "$PL_DATA"; }

# Foreground run, stdin not a terminal.
run_plain() {
    RC=0
    : > "$TM_LOG"; rm -f "$SUDO_LOG"
    env HOME="$C_HOME" PATH="${TEST_SHIM_DIR}:$C_BIN:/usr/bin:/bin" \
        TM_EXCLUSIONS_DEFAULT_CONF="$CONF" "$@" > "$OUT" 2> "$ERR" < /dev/null || RC=$?
}

# Run under a pseudo terminal with $1 typed as the answer. The function stays
# portable: util-linux `script -c`, or the BSD/macOS argument form.
HAVE_PTY=0
if command -v script >/dev/null 2>&1; then
    if script --version 2>&1 | grep -q util-linux; then HAVE_PTY=linux; else HAVE_PTY=bsd; fi
fi
run_tty() {
    local answer="$1"
    shift
    RC=0
    : > "$TM_LOG"; rm -f "$SUDO_LOG"
    local inner="$WORK/inner.sh"
    {
        printf '#!/bin/sh\n'
        printf 'HOME=%s PATH=%s TM_EXCLUSIONS_DEFAULT_CONF=%s PL_MODE=%s SUDO_AVAILABLE=%s SUDO_NOPASS=%s \\\n' \
            "'$C_HOME'" "'${TEST_SHIM_DIR}:$C_BIN:/usr/bin:/bin'" "'$CONF'" "'${PL_MODE:-ok}'" "'${SUDO_AVAILABLE:-1}'" "'${SUDO_NOPASS:-1}'"
        printf 'TM_EXCLUSIONS_TM_PLIST=%s PL_DATA=%s TM_LOG=%s SUDO_LOG=%s TM_EXCLUSIONS_PRIV_ROUTE=%s \\\n' \
            "'$TM_EXCLUSIONS_TM_PLIST'" "'$PL_DATA'" "'$TM_LOG'" "'$SUDO_LOG'" "'${TEST_PRIV_ROUTE:-sudo}'"
        printf 'exec %s %s' "$TEST_BASH" "'$TM_EXCLUSIONS'"
        local a
        for a in "$@"; do printf " '%s'" "$a"; done
        printf '\n'
    } > "$inner"
    chmod +x "$inner"
    case "$HAVE_PTY" in
        linux) printf '%s' "$answer" | script -qec "$inner" /dev/null > "$OUT" 2> "$ERR" || RC=$? ;;
        *) printf '%s' "$answer" | script -q /dev/null "$inner" > "$OUT" 2> "$ERR" || RC=$? ;;
    esac
    # A pseudo terminal turns LF into CRLF.
    tr -d '\r' < "$OUT" > "$OUT.clean" && mv "$OUT.clean" "$OUT"
}

echo "stale fixed-path cleanup (--clean-stale)"
echo "========================================"

echo ""
echo "--- Preview: dry-run lists the exact candidates and removes nothing ---"
run_plain bash "$TM_EXCLUSIONS" --clean-stale "$ROOT_DIR" --dry-run
assert_eq 0 "$RC" "--dry-run exits 0"
assert_true "a missing target inside the root is a candidate" out_has "  $GONE1"
assert_true "a candidate with quotes and non-ASCII is listed intact" out_has "  $GONE2"
assert_true "a deeper missing target is a candidate" out_has "  $GONE3"
assert_true "an existing path is not a candidate" bash -c '! grep -Fq -- "  $0" "$1"' "$LIVE" "$OUT"
assert_true "a path outside the root is not a candidate" bash -c '! grep -Fq -- "$0" "$1"' "$OUTSIDE" "$OUT"
assert_true "a path a current rule still names is skipped with its reason" \
    out_has "$NAMED  (still named by a current rule)"
assert_true "an unmounted-volume entry is not a candidate" bash -c '! grep -Fq -- "$0" "$1"' "$UNMOUNTED" "$OUT"
assert_true "the dry run says nothing was removed" out_has "Dry run: nothing was removed"
assert_true "dry-run makes no tmutil mutation" test "$(grep -Ec 'removeexclusion|addexclusion' "$TM_LOG" || true)" -eq 0
assert_true "dry-run never calls sudo" test ! -s "$SUDO_LOG"
assert_true "dry-run leaves the list untouched" in_list "$GONE1"

echo ""
echo "--- Relative roots resolve from the working directory ---"
PREV_DIR="$PWD"
cd -- "$ROOT_DIR"
run_plain bash "$TM_EXCLUSIONS" --clean-stale . --dry-run
assert_eq 0 "$RC" "the current directory works as the root"
assert_true "dot resolves to the current directory" out_has "Stale fixed-path exclusions under $ROOT_DIR"
assert_true "dot includes its own candidate" out_has "  $GONE1"
assert_true "dot omits an outside candidate" bash -c '! grep -Fq -- "$0" "$1"' "$OUTSIDE" "$OUT"
mkdir "$OTHER/ws"
cd -- "$WORK"
run_plain env CDPATH="$OTHER" bash "$TM_EXCLUSIONS" --clean-stale ws --dry-run
assert_eq 0 "$RC" "a relative subdirectory works as the root"
assert_true "the subdirectory includes its own candidate" out_has "  $GONE1"
assert_true "the subdirectory omits an outside candidate" bash -c '! grep -Fq -- "$0" "$1"' "$OUTSIDE" "$OUT"
cd -- "$PREV_DIR"
mkdir "$WORK/root-name"$'\n'
ln -s "$WORK/root-name"$'\n' "$WORK/root-link"
run_plain bash "$TM_EXCLUSIONS" --clean-stale "$WORK/root-link" --dry-run
assert_eq 1 "$RC" "a root resolving to a path ending with a newline is refused"

echo ""
echo "--- No terminal: refused, nothing removed, no sudo ---"
run_plain bash "$TM_EXCLUSIONS" --clean-stale "$ROOT_DIR"
assert_true "no terminal exits non-zero" test "$RC" -ne 0
assert_true "no terminal is explained" err_has "confirmation needs a foreground terminal"
assert_true "no terminal never calls sudo" test ! -s "$SUDO_LOG"
assert_true "no terminal removes nothing" in_list "$GONE1"

echo ""
echo "--- Source unavailable and bad root ---"
run_plain env PL_MODE=deny bash "$TM_EXCLUSIONS" --clean-stale "$ROOT_DIR" --dry-run
assert_true "a denied preferences read exits non-zero" test "$RC" -ne 0
assert_true "a denied read is a clear error" err_has "Fixed-path exclusions could not be listed"
assert_true "it says nothing was removed" err_has "Nothing was removed: the fixed-path exclusion list is unavailable."
assert_true "it does not claim there is nothing stale" bash -c '! grep -Fq "No stale" "$0"' "$OUT"
run_plain env TM_EXCLUSIONS_TM_PLIST="$WORK/nope.plist" bash "$TM_EXCLUSIONS" --clean-stale "$ROOT_DIR" --dry-run
assert_true "a missing preferences file exits non-zero" test "$RC" -ne 0
run_plain bash "$TM_EXCLUSIONS" --clean-stale "$WORK/not-a-dir" --dry-run
assert_true "a missing root exits non-zero" test "$RC" -ne 0
assert_true "a missing root is explained" err_has "--clean-stale needs an existing directory:"
run_plain bash "$TM_EXCLUSIONS" --clean-stale
assert_true "--clean-stale without a root exits non-zero" test "$RC" -ne 0
run_plain bash "$TM_EXCLUSIONS" --clean-stale "$ROOT_DIR" --uninstall
assert_true "--clean-stale with --uninstall is a conflict" test "$RC" -ne 0
run_plain bash "$TM_EXCLUSIONS" --clean-stale "$ROOT_DIR" --audit
assert_true "--clean-stale with --audit is a conflict" test "$RC" -ne 0

if [[ "$HAVE_PTY" = 0 ]]; then
    test_skip "no script(1) to provide a terminal" "interactive confirmation cases"
else
    echo ""
    echo "--- Declined, EOF and an empty answer: nothing removed, no sudo ---"
    for answer in "n
" "" "
"; do
        reset_list
        run_tty "$answer" --clean-stale "$ROOT_DIR"
        assert_true "a non-affirmative answer exits non-zero" test "$RC" -ne 0
        assert_true "it says nothing was removed" out_has "Not confirmed: nothing was removed."
        assert_true "it requested no sudo credentials" test ! -s "$SUDO_LOG"
        assert_true "it removed nothing" in_list "$GONE1"
    done

    echo ""
    echo "--- Confirmed: only the approved, still-missing entries are removed ---"
    reset_list
    run_tty "y
" --clean-stale "$ROOT_DIR"
    assert_eq 0 "$RC" "a confirmed cleanup exits 0"
    assert_true "the preview was shown before the prompt" out_has "Remove these fixed-path exclusions? [y/N]"
    assert_true "a missing target was removed" bash -c '! grep -Fxq -- "$0" "$1"' "$GONE1" "$PL_DATA"
    assert_true "the quote/non-ASCII target was removed" bash -c '! grep -Fxq -- "$0" "$1"' "$GONE2" "$PL_DATA"
    assert_true "the deeper target was removed" bash -c '! grep -Fxq -- "$0" "$1"' "$GONE3" "$PL_DATA"
    assert_true "the existing path stays" in_list "$LIVE"
    assert_true "the outside path stays" in_list "$OUTSIDE"
    assert_true "the still-named path stays" in_list "$NAMED"
    assert_true "the unmounted-volume path stays" in_list "$UNMOUNTED"
    assert_true "the report names the removed paths" out_has "Removed: 3"
    assert_eq 3 "$(grep -c '^removeexclusion -p ' "$TM_LOG")" "exactly three removals reached tmutil"
    assert_eq 0 "$(grep -c 'addexclusion' "$TM_LOG" || true)" "no exclusion was added"
    assert_true "every sudo call was a removeexclusion -p (plus the credential check)" \
        test "$(grep -Evc '^(-n true|-v|tmutil removeexclusion -p )' "$SUDO_LOG" || true)" -eq 0
    reset_list
    run_tty "o
" --clean-stale "$ROOT_DIR" --lang fr
    assert_eq 0 "$RC" "the French affirmative answer confirms"
    assert_true "the French output names the removed entries" out_has "Supprimées : 3"
    assert_true "the whole French summary is translated" \
        grep -Fxq 'Résultat : supprimées=3 ignorées=1 échecs=0' "$OUT"

    echo ""
    echo "--- A target that reappears after the preview is left alone ---"
    reset_list
    printf '%s\n' "$GONE1" > "$WORK/appear.flag"
    # The prompt is answered, then the target appears before removal: simulate
    # by creating it from a wrapper that runs once sudo starts.
    cat > "$C_BIN/sudo" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_LOG"
[ "${SUDO_AVAILABLE:-1}" = 1 ] || exit 1
if [ "$1" = -v ]; then
    if [ -f "$APPEAR_FLAG" ]; then
        while IFS= read -r p; do mkdir -p "$p"; done < "$APPEAR_FLAG"
    fi
    if [ -f "$SWAP_FLAG" ]; then
        { IFS= read -r from; IFS= read -r to; } < "$SWAP_FLAG"
        mv "$from" "$from.old"
        ln -s "$to" "$from"
    fi
fi
case "$1" in
    -n)
        # SUDO_NOPASS=0: no cached or passwordless credentials, `-n` refuses.
        [ "${SUDO_NOPASS:-1}" = 1 ] || exit 1
        shift
        [ "$1" = true ] && exit 0
        exec "$@"
        ;;
    -v) exit 0 ;;
    tmutil) shift; exec tmutil "$@" ;;
esac
exit 1
STUB
    chmod +x "$C_BIN/sudo"
    export APPEAR_FLAG="$WORK/appear.flag" SWAP_FLAG="$WORK/swap.flag"
    run_tty "y
" --clean-stale "$ROOT_DIR"
    assert_true "the reappeared target keeps its exclusion" in_list "$GONE1"
    assert_true "the reappeared target is reported with its reason" out_has "$GONE1  (target exists again)"
    assert_true "the other entries are still removed" bash -c '! grep -Fxq -- "$0" "$1"' "$GONE2" "$PL_DATA"
    rm -rf "$GONE1"
    rm -f "$APPEAR_FLAG"

    echo ""
    echo "--- A changed ancestor or cleanup root cannot redirect a removal ---"
    mkdir "$ROOT_DIR/inside"
    ESCAPED="$ROOT_DIR/inside/absent"
    printf '%s\n' "$ESCAPED" > "$PL_DATA"
    printf '%s\n' "$ROOT_DIR/inside" "$OTHER" > "$SWAP_FLAG"
    run_tty $'y\n' --clean-stale "$ROOT_DIR"
    assert_true "the escaped target was present in the preview" grep -Fxq "  $ESCAPED" "$OUT"
    assert_true "the changed ancestor is explained" out_has "$ESCAPED  (target now resolves outside the cleanup root)"
    assert_true "the escaped target keeps its exclusion" in_list "$ESCAPED"
    assert_true "no tmutil mutation was attempted" test ! -s "$TM_LOG"

    ln -s "$ROOT_DIR" "$WORK/root-alias"
    printf '%s\n' "$GONE1" > "$PL_DATA"
    printf '%s\n' "$WORK/root-alias" "$OTHER" > "$SWAP_FLAG"
    run_tty $'y\n' --clean-stale "$WORK/root-alias"
    assert_true "the changed root is explained" out_has "$GONE1  (cleanup root changed)"
    assert_true "the changed root causes no tmutil mutation" test ! -s "$TM_LOG"
    rm "$SWAP_FLAG"

    echo ""
    echo "--- An entry can vanish while an earlier removal runs ---"
    printf '%s\n' "$GONE1" "$GONE2" > "$PL_DATA"
    printf '%s\n' "$GONE2" > "$PL_VANISH"
    run_tty $'y\n' --clean-stale "$ROOT_DIR"
    assert_true "the second entry is skipped when it disappears" out_has "$GONE2  (no longer in the fixed-path list)"
    assert_eq "removeexclusion -p $GONE1" "$(cat "$TM_LOG")" "only the first removal reaches tmutil"
    unset APPEAR_FLAG SWAP_FLAG
    cat > "$C_BIN/sudo" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_LOG"
[ "${SUDO_AVAILABLE:-1}" = 1 ] || exit 1
case "$1" in
    -n)
        # SUDO_NOPASS=0: no cached or passwordless credentials, `-n` refuses.
        [ "${SUDO_NOPASS:-1}" = 1 ] || exit 1
        shift
        [ "$1" = true ] && exit 0
        exec "$@"
        ;;
    -v) exit 0 ;;
    tmutil) shift; exec tmutil "$@" ;;
esac
exit 1
STUB
    chmod +x "$C_BIN/sudo"

    echo ""
    echo "--- A refused or unverified removal fails the run and is reported ---"
    reset_list
    printf '%s\n%s\n' "$REFUSED" "$SILENT" >> "$PL_DATA"
    run_tty "y
" --clean-stale "$ROOT_DIR"
    assert_true "a failed removal exits non-zero" test "$RC" -ne 0
    assert_true "a refused removal is reported" out_has "$REFUSED  (tmutil refused the removal)"
    assert_true "an unverified removal is reported" out_has "$SILENT  (removal not confirmed in the fixed-path list)"
    assert_true "the other entries are still removed" bash -c '! grep -Fxq -- "$0" "$1"' "$GONE1" "$PL_DATA"
    assert_true "the per-path results are kept in the report" out_has "Failed: 2"
    assert_true "the failure summary counts removed, skipped and failed" \
        out_has "Result: removed=3 skipped=1 failed=2"

    echo ""
    echo "--- No administrator rights: nothing removed ---"
    reset_list
    SUDO_AVAILABLE=0 run_tty "y
" --clean-stale "$ROOT_DIR"
    assert_true "refused sudo exits non-zero" test "$RC" -ne 0
    assert_true "refused sudo is explained" out_has "administrator rights are unavailable"
    assert_true "refused sudo removes nothing" in_list "$GONE1"

    echo ""
    echo "--- TM_EXCLUSIONS_PRIV_ROUTE=none never prompts (sudo -n end to end) ---"
    reset_list
    SUDO_NOPASS=0 TEST_PRIV_ROUTE=none run_tty "y
" --clean-stale "$ROOT_DIR"
    assert_true "none without cached sudo exits non-zero" test "$RC" -ne 0
    assert_true "none without cached sudo is explained" out_has "administrator rights are unavailable"
    assert_true "none without cached sudo removes nothing" in_list "$GONE1"
    assert_eq "-n true" "$(cat "$SUDO_LOG")" "none only probed sudo -n true (no -v, no prompt)"
    reset_list
    SUDO_NOPASS=1 TEST_PRIV_ROUTE=none run_tty "y
" --clean-stale "$ROOT_DIR"
    assert_eq 0 "$RC" "none with passwordless sudo removes"
    assert_true "none with passwordless sudo removed the target" bash -c '! grep -Fxq -- "$0" "$1"' "$GONE1" "$PL_DATA"
    assert_eq 0 "$(grep -Ec '^(-v|tmutil )' "$SUDO_LOG" || true)" "none never ran sudo -v or a non -n sudo tmutil"
    assert_true "none ran every removal through sudo -n" \
        test "$(grep -c '^-n tmutil removeexclusion -p ' "$SUDO_LOG")" -eq 3

    echo ""
    echo "--- A forced admin-dialog cannot remove a fixed path: refused, no sudo ---"
    reset_list
    TEST_PRIV_ROUTE=admin-dialog run_tty "y
" --clean-stale "$ROOT_DIR"
    assert_true "admin-dialog exits non-zero" test "$RC" -ne 0
    assert_true "admin-dialog is explained" out_has "admin-dialog cannot do it"
    assert_true "admin-dialog never asked for confirmation" bash -c '! grep -Fq "[y/N]" "$0"' "$OUT"
    assert_true "admin-dialog never touched sudo" test ! -s "$SUDO_LOG"
    assert_true "admin-dialog removes nothing" in_list "$GONE1"
fi

echo ""
echo "--- Unclear state is skipped, never removed ---"
if [[ "${EUID}" -ne 0 ]]; then
    chmod 000 "$ROOT_DIR/locked"
    reset_list
    printf '%s\n' "$LOCKED" >> "$PL_DATA"
    run_plain bash "$TM_EXCLUSIONS" --clean-stale "$ROOT_DIR" --dry-run
    assert_true "an entry below an unsearchable directory is skipped with a reason" \
        out_has "$LOCKED  (state unclear: permissions or unavailable volume)"
    assert_true "it is not a candidate" bash -c '! grep -Fxq -- "  $1" "$0"' "$OUT" "$LOCKED"
    chmod 755 "$ROOT_DIR/locked"
else
    test_skip "running as root" "unsearchable ancestor"
fi
reset_list
printf '%s\n' "$UNMOUNTED" > "$PL_DATA"
run_plain bash "$TM_EXCLUSIONS" --clean-stale "/Volumes" --dry-run || true
assert_true "an unmounted volume is never a candidate" bash -c '! grep -Fq "Stale entries" "$0"' "$OUT"

echo ""
echo "--- An existing mount directory must have a mounted filesystem ---"
write_functions_file "$WORK/functions.sh"
mkdir "$WORK/empty-mount"
ln -s "$WORK/empty-mount" "$WORK/volume-alias"
assert_true "an empty, unmounted directory and its alias fail the mount check" \
    bash -c 'source "$1"; ! audit_volume_mounted "$2" && ! audit_volume_mounted "$3"' \
    _ "$WORK/functions.sh" "$WORK/empty-mount" "$WORK/volume-alias"
assert_true "a device boundary at the resolved mount point is accepted" \
    bash -c '
        source "$1"
        mount="$2"
        audit_stat() { if [[ "$2" = "$mount" ]]; then printf 42; else printf 7; fi; }
        audit_volume_mounted "$3"
    ' _ "$WORK/functions.sh" "$WORK/empty-mount" "$WORK/volume-alias"
assert_true "a physical alias to an unmounted volume makes the target unknown" \
    bash -c '
        source "$1"
        physical_line_dir() { printf /Volumes/Detached; }
        audit_volume_mounted() { return 1; }
        path_state "$2/missing"
        [[ "$PATH_STATE" = unknown ]]
    ' _ "$WORK/functions.sh" "$WORK/volume-alias"

echo ""
echo "--- Read-only elsewhere ---"
assert_eq "$SUM_BEFORE" "$(cksum "$C_HOME/.config/tm_exclusions/custom.conf")" "the existing config is untouched"
assert_true "no saved report was written" test ! -e "$C_HOME/.config/tm_exclusions/last_report.txt"
run_plain bash "$TM_EXCLUSIONS" --help
assert_true "--help documents --clean-stale" bash -c 'grep -Fq -- "--clean-stale <root>" "$0"' "$OUT"

test_summary
