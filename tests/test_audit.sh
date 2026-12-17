#!/usr/bin/env bash
# shellcheck disable=SC2329,SC2016,SC2030,SC2031 # helpers run indirectly; bash -c bodies expand their own arguments
# test_audit.sh — read-only exclusion audit (--audit, #207 and #208)
#
# The audit lists the exclusions that exist on the machine: sticky ones found
# through the Spotlight metadata index (attribute) and fixed-path ones read from
# the system Time Machine preferences. Every external source is stubbed: tmutil
# (status reads, call log), mdfind (the index), plutil (the preferences) and
# sudo (call log). No real Spotlight index, preferences file or exclusion is used.
#
# Verifies:
#   - the groups managed / unmanaged / conflict / stale, their counters, and the
#     kind label on every line (attribute, fixed-path, both)
#   - an index entry that the status reader calls included is not listed
#   - removal commands are copy-pasteable (spaces, quotes, tabs, non-ASCII)
#   - no add/removeexclusion and no sudo call
#   - unavailable or failing index: explicit message, non-zero, no empty list
#   - preferences read denied / missing / key absent: told apart, never "empty"
#   - an unmounted volume or unreadable ancestor is "unknown", never "stale"
#   - --quiet and --lang fr, mode conflicts, help text
# Run: bash tests/test_audit.sh   (Bash 3.2 and 5)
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
cleanup_work() {
    chmod -R u+rwx "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup_work EXIT

A_HOME="$WORK/home"
A_BIN="$WORK/bin"
SYS="$WORK/sys"
mkdir -p "$A_HOME" "$A_BIN" "$SYS"
export TM_LOG="$WORK/tmutil.log"
export SUDO_LOG="$WORK/sudo.log"
export MD_OUT="$WORK/index.out"
export PL_DATA="$WORK/skippaths.data"
export EXCLUDED_LIST="$WORK/excluded.list"
export TM_EXCLUSIONS_TM_PLIST="$WORK/prefs.plist"
: > "$TM_EXCLUSIONS_TM_PLIST"

# tmutil: logs every call; isexcluded answers from EXCLUDED_LIST (one path per
# line), "broken" paths fail. Any mutation is logged and would be caught.
cat > "$A_BIN/tmutil" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TM_LOG"
if [ "$1" = isexcluded ]; then
    case "$2" in
        */broken*) exit 1 ;;
    esac
    if grep -qxF -- "$2" "$EXCLUDED_LIST" 2>/dev/null; then
        printf '[Excluded] %s\n' "$2"
    else
        printf '[Included] %s\n' "$2"
    fi
fi
exit 0
STUB
# mdfind: the index answer comes from MD_OUT; MD_RC makes it fail.
cat > "$A_BIN/mdfind" <<'STUB'
#!/bin/sh
[ "$1" = -0 ] || exit 2
cat "$MD_OUT" 2>/dev/null
exit "${MD_RC:-0}"
STUB
cat > "$A_BIN/mdutil" <<'STUB'
#!/bin/sh
if [ "${MDUTIL_MODE:-enabled}" = disabled ]; then
    printf '/:\n\tIndexing disabled.\n'
else
    printf '/:\n\tIndexing enabled.\n'
fi
STUB
# plutil: -extract <key> raw -o - <file>; SkipPaths is the lines of PL_DATA.
cat > "$A_BIN/plutil" <<'STUB'
#!/bin/sh
[ "$1" = -extract ] || exit 2
key="$2"
case "${PL_MODE:-ok}" in
    deny) echo "$6: Operation not permitted" >&2; exit 1 ;;
    absent) echo "No value at that key path or invalid key path: $key" >&2; exit 1 ;;
    garbage) echo "unexpected" >&2; exit 1 ;;
esac
case "$key" in
    SkipPaths) wc -l < "$PL_DATA" | tr -d ' ' ;;
    SkipPaths.*)
        n="${key#SkipPaths.}"
        value="$(sed -n "$((n + 1))p" "$PL_DATA")"
        if [ "$4" = -n ]; then printf '%s' "$value"; else printf '%s\n' "$value"; fi
        if [ "${PL_MODE:-ok}" = trailing-newline ]; then printf '\n'; fi
        ;;
esac
STUB
cat > "$A_BIN/sudo" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_LOG"
exit 1
STUB
chmod +x "$A_BIN/"*

# --- fixtures -------------------------------------------------------------
STRAY="$A_HOME/stray dir/it's \"q\"	tab"
mkdir -p "$A_HOME/managed_dir" "$A_HOME/proj/node_modules" "$STRAY" \
    "$A_HOME/keepme/inner" "$A_HOME/pruned/node_modules" "$A_HOME/ghost"
mkdir -p "$SYS/managed" "$SYS/unmanaged" "$SYS/keepdir/sub"
STALE_PLAIN="$SYS/gone dir"
STALE_FANCY="$SYS/ünï \"cødé\" 'q'"
UNMOUNTED="/Volumes/tm-exclusions-test-volume-that-is-not-mounted/data"

CONF="$WORK/audit.conf"
cat > "$CONF" <<EOF
path|$A_HOME/managed_dir|static rule
pattern|node_modules|generated
prune|$A_HOME/pruned|skip zone
keep|$A_HOME/keepme|protected
path|$SYS/managed|system rule
keep|$SYS/keepdir|protected system
EOF

# Index answer: attribute exclusions, one stale entry that the status reader
# calls included, one vanished item, and a complete path with a newline.
{
    printf '%s\0' "$A_HOME/managed_dir"
    printf '%s\0' "$A_HOME/proj/node_modules"
    printf '%s\0' "$STRAY"
    printf '%s\0' "$A_HOME/keepme/inner"
    printf '%s\0' "$A_HOME/pruned/node_modules"
    printf '%s\0' "$A_HOME/ghost"
    printf '%s\0' "$A_HOME/vanished"
    printf '%s\0' "${A_HOME}/newline"$'\n'"tail"
} > "$MD_OUT"
{
    printf '%s\n' "$A_HOME/managed_dir"
    printf '%s\n' "$A_HOME/proj/node_modules"
    printf '%s\n' "$STRAY"
    printf '%s\n' "$A_HOME/keepme/inner"
    printf '%s\n' "$A_HOME/pruned/node_modules"
} > "$EXCLUDED_LIST"

# Fixed-path list: managed, unmanaged, under keep, two stale, one on an
# unmounted volume, and one also present as an attribute exclusion.
{
    printf '%s\n' "$SYS/managed"
    printf '%s\n' "$SYS/unmanaged"
    printf '%s\n' "$SYS/keepdir/sub"
    printf '%s\n' "$STALE_PLAIN"
    printf '%s\n' "$STALE_FANCY"
    printf '%s\n' "$UNMOUNTED"
    printf '%s\n' "$A_HOME/managed_dir"
} > "$PL_DATA"

OUT="$WORK/out"
ERR="$WORK/err"
RC=0
run_audit() {
    RC=0
    : > "$TM_LOG"
    rm -f "$SUDO_LOG"
    env HOME="$A_HOME" PATH="${TEST_SHIM_DIR}:$A_BIN:/usr/bin:/bin" \
        TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TM_EXCLUSIONS_REPORT="$WORK/report.txt" \
        bash "$TM_EXCLUSIONS" "$@" > "$OUT" 2> "$ERR" || RC=$?
}
out_has() { grep -Fq -- "$1" "$OUT"; }
err_has() { grep -Fq -- "$1" "$ERR"; }
out_lacks() { ! grep -Fq -- "$1" "$OUT"; }

echo "read-only exclusion audit (--audit)"
echo "========================================"

echo ""
echo "--- Groups, counters and kinds ---"
run_audit --audit
assert_eq 0 "$RC" "the audit exits 0"
assert_true "managed group counts the path rule, the pattern match and the fixed rule" \
    out_has "Managed (matched by a current rule): 3"
assert_true "unmanaged group counts the stray path, the pruned match, the fixed entry and the unmounted one" \
    out_has "Unmanaged (excluded, matched by no current rule): 4"
assert_true "conflict group counts the attribute and the fixed entry under keep" \
    out_has "Conflict (excluded although a keep rule protects it): 2"
assert_true "stale group counts the two missing fixed-path targets" \
    out_has "Stale (fixed-path exclusion whose target no longer exists): 2"
assert_true "total counts every listed path once" out_has "Confirmed exclusions: 11"
assert_true "an attribute entry is labeled" out_has "$A_HOME/proj/node_modules  [attribute]"
assert_true "a fixed-path entry is labeled" out_has "$SYS/unmanaged  [fixed-path]"
assert_true "a path present in both sources is listed once with both kinds" \
    out_has "$A_HOME/managed_dir  [attribute + fixed-path]"
assert_eq 1 "$(grep -Fc -- "$A_HOME/managed_dir" "$OUT")" "that path appears exactly once"
assert_true "an index entry the status reader reports included is not listed" out_lacks "$A_HOME/ghost"
assert_true "a vanished index entry is not listed" out_lacks "$A_HOME/vanished"
assert_true "unconfirmed index entries are counted" \
    out_has "Index entries not confirmed as excluded (stale index, not listed): 2"
assert_true "a whole path with a newline is counted and omitted" \
    err_has "Index entries skipped (not a single-line absolute path): 1"

echo ""
echo "--- Removal commands ---"
assert_true "an unmanaged attribute entry gets a tmutil removeexclusion command" \
    out_has "    tmutil removeexclusion '$A_HOME/pruned/node_modules'"
assert_true "an unmanaged fixed entry gets the sudo -p command" \
    out_has "    sudo tmutil removeexclusion -p '$SYS/unmanaged'"
assert_true "a stale entry gets the sudo -p command" \
    out_has "    sudo tmutil removeexclusion -p '$STALE_PLAIN'"
assert_true "a conflict entry gets its removal command" \
    out_has "    tmutil removeexclusion '$A_HOME/keepme/inner'"
assert_true "a managed entry gets no command" out_lacks "tmutil removeexclusion '$SYS/managed'"
# The command for the hostile name must round-trip through a shell.
cmd_line="$(grep -F '    tmutil removeexclusion ' "$OUT" | grep -F 'stray dir' | head -n 1)"
quoted="${cmd_line#    tmutil removeexclusion }"
round="$(eval "printf '%s' $quoted")"
assert_eq "$STRAY" "$round" "spaces, quotes and a tab survive the quoted command"
cmd_line="$(grep -F '    sudo tmutil removeexclusion -p ' "$OUT" | grep -F 'cødé' | head -n 1)"
quoted="${cmd_line#    sudo tmutil removeexclusion -p }"
round="$(eval "printf '%s' $quoted")"
assert_eq "$STALE_FANCY" "$round" "non-ASCII and both quote kinds survive the quoted command"

echo ""
echo "--- Read-only: no mutation, no sudo ---"
assert_eq 0 "$(grep -Ec 'addexclusion|removeexclusion' "$TM_LOG" || true)" \
    "no addexclusion or removeexclusion call"
assert_true "tmutil was only used to read statuses" grep -q '^isexcluded ' "$TM_LOG"
assert_true "sudo was never called" test ! -s "$SUDO_LOG"
assert_true "the saved run report was not written" test ! -e "$WORK/report.txt"
assert_true "no custom config was created" test ! -e "$A_HOME/.config/tm_exclusions/custom.conf"

echo ""
echo "--- Limits are stated ---"
assert_true "the output says the list is a lower bound" out_has "Lower bound:"
assert_true "the output reports the fixed-path result" \
    out_has "Fixed-path exclusions read from the system Time Machine preferences: 7"

echo ""
echo "--- Target state: unmounted volume and unreadable ancestor are unknown ---"
assert_true "an unmounted-volume entry is flagged unknown" \
    out_has "$UNMOUNTED  [fixed-path]  (target state unknown: permissions or unavailable volume)"
assert_true "an unmounted-volume entry is not called stale" \
    test "$(sed -n '/^Stale/,/^$/p' "$OUT" | grep -Fc -- "$UNMOUNTED")" -eq 0
if [[ "${EUID}" -ne 0 ]]; then
    mkdir -p "$SYS/locked/inner"
    chmod 000 "$SYS/locked"
    printf '%s\n' "$SYS/locked/inner/gone" >> "$PL_DATA"
    run_audit --audit
    assert_true "an entry below an unsearchable directory is unknown, never stale" \
        out_has "$SYS/locked/inner/gone  [fixed-path]  (target state unknown"
    chmod 755 "$SYS/locked"
    sed -i.bak '$d' "$PL_DATA"; rm -f "$PL_DATA.bak"
else
    test_skip "running as root" "unsearchable ancestor is unknown"
fi

echo ""
echo "--- Index unavailable or failing: explicit, non-zero, never an empty list ---"
RC=0
: > "$TM_LOG"
env HOME="$A_HOME" PATH="${TEST_SHIM_DIR}:$A_BIN:/usr/bin:/bin" TM_EXCLUSIONS_MDFIND=no-such-mdfind-command \
    TM_EXCLUSIONS_DEFAULT_CONF="$CONF" bash "$TM_EXCLUSIONS" --audit > "$OUT" 2> "$ERR" || RC=$?
assert_true "a missing index tool exits non-zero" test "$RC" -ne 0
assert_true "it says the audit cannot run" err_has "Audit cannot run: the Spotlight metadata index is unavailable"
assert_true "it prints no group and no reassuring list" out_lacks "Managed"
assert_true "it never claims there is nothing to find" out_lacks "none"
RC=0
env HOME="$A_HOME" PATH="${TEST_SHIM_DIR}:$A_BIN:/usr/bin:/bin" MDUTIL_MODE=disabled \
    TM_EXCLUSIONS_DEFAULT_CONF="$CONF" bash "$TM_EXCLUSIONS" --audit > "$OUT" 2> "$ERR" || RC=$?
assert_true "disabled indexing exits non-zero" test "$RC" -ne 0
assert_true "disabled indexing is reported as unavailable" err_has "index is unavailable"
RC=0
env HOME="$A_HOME" PATH="${TEST_SHIM_DIR}:$A_BIN:/usr/bin:/bin" MD_RC=1 \
    TM_EXCLUSIONS_DEFAULT_CONF="$CONF" bash "$TM_EXCLUSIONS" --audit > "$OUT" 2> "$ERR" || RC=$?
assert_true "a failing query exits non-zero" test "$RC" -ne 0
assert_true "a failing query is reported" err_has "the Spotlight index query failed"
assert_true "a failing query prints no list" out_lacks "Managed"

echo ""
echo "--- An unreadable status is not listed and is reported ---"
broken="$A_HOME/broken_item"
mkdir -p "$broken"
printf '%s\0' "$broken" >> "$MD_OUT"
run_audit --audit
assert_eq 0 "$RC" "an unreadable status does not fail the audit"
assert_true "the unreadable entry is not listed" out_lacks "$broken"
assert_true "its count is reported" err_has "could not be read (not listed): 1"

echo ""
echo "--- Fixed-path source: absent key, missing file, denied read ---"
run_audit --audit
env_run() {
    RC=0
    env HOME="$A_HOME" PATH="${TEST_SHIM_DIR}:$A_BIN:/usr/bin:/bin" "$@" \
        TM_EXCLUSIONS_DEFAULT_CONF="$CONF" bash "$TM_EXCLUSIONS" --audit > "$OUT" 2> "$ERR" || RC=$?
}
env_run PL_MODE=absent
assert_eq 0 "$RC" "an absent SkipPaths key still exits 0"
assert_true "an absent key is reported as zero fixed-path exclusions" \
    out_has "Fixed-path exclusions: none"
assert_true "an absent key is not an error" out_lacks "could not be listed"
env_run PL_MODE=deny
assert_eq 0 "$RC" "a denied preferences read keeps the attribute result"
assert_true "a denied read says the fixed-path exclusions could not be listed" \
    err_has "Fixed-path exclusions could not be listed: read access to the system Time Machine preferences was denied."
assert_true "a denied read comes with a hint" err_has "Hint: give your terminal Full Disk Access"
assert_true "a denied read says the audit is incomplete" err_has "The audit is incomplete"
assert_true "a denied read never prints a zero fixed-path claim" out_lacks "Fixed-path exclusions: none"
assert_true "the attribute groups are still printed" out_has "Unmanaged (excluded, matched by no current rule): 2"
env_run PL_MODE=garbage
assert_true "an unreadable preferences file is reported as such" \
    err_has "the system Time Machine preferences could not be read"
RC=0
env HOME="$A_HOME" PATH="${TEST_SHIM_DIR}:$A_BIN:/usr/bin:/bin" TM_EXCLUSIONS_TM_PLIST="$WORK/nope.plist" \
    TM_EXCLUSIONS_DEFAULT_CONF="$CONF" bash "$TM_EXCLUSIONS" --audit > "$OUT" 2> "$ERR" || RC=$?
assert_true "a missing preferences file is reported as missing" \
    err_has "the system Time Machine preferences file does not exist"
assert_true "a missing file is not an empty list" out_lacks "Fixed-path exclusions: none"

echo ""
echo "--- --quiet, --lang fr, conflicts and help ---"
run_audit --audit --quiet
assert_eq 0 "$RC" "--quiet exits 0"
assert_true "--quiet still lists what needs attention" out_has "$SYS/unmanaged"
assert_true "--quiet drops the title and the limits notice" out_lacks "Lower bound"
assert_true "--quiet drops the managed group" out_lacks "Managed ("
run_audit --audit --lang fr
assert_true "--lang fr translates the groups" out_has "Non gérées (exclues, couvertes par aucune règle actuelle)"
assert_true "--lang fr translates the limits notice" out_has "Borne basse"
assert_true "--lang fr translates the kind labels" out_has "[chemin fixe]"
run_audit --audit --uninstall
assert_true "--audit with --uninstall is a conflict" test "$RC" -ne 0
assert_true "the conflict is explained" err_has "Cannot combine --audit"
run_audit --report-only --audit
assert_true "--report-only with --audit is a conflict" test "$RC" -ne 0
run_audit --audit --force
assert_true "--force without --uninstall is still refused" test "$RC" -ne 0
run_audit --audit --add path "$SYS/new" "audit must not edit configuration"
assert_eq 1 "$RC" "--add after --audit is refused"
assert_true "the conflict is explicit" err_has "Cannot combine --audit"
run_audit --add path "$SYS/new" "audit must not edit configuration" --audit
assert_eq 1 "$RC" "--add before --audit is refused"
assert_true "neither order creates a custom config" test ! -e "$A_HOME/.config/tm_exclusions/custom.conf"
run_audit --help
assert_true "--help documents --audit" out_has "--audit"

echo ""
echo "--- An unrepresentable result cannot turn into a different exclusion ---"
PREFIX="$A_HOME/excluded-prefix"
mkdir -p "$PREFIX" "$PREFIX"$'\n'"suffix"
printf '%s\n' "$PREFIX" >> "$EXCLUDED_LIST"
printf '%s\0' "$PREFIX"$'\n'"suffix" > "$MD_OUT"
printf '%s\n' "$PREFIX" > "$PL_DATA"
: > "$TM_LOG"
env_run PL_MODE=trailing-newline
assert_eq 0 "$RC" "unrepresentable paths are counted without failing the audit"
assert_true "Spotlight reports one skipped record" err_has "Index entries skipped (not a single-line absolute path): 1"
assert_true "plutil reports one skipped value" err_has "Fixed-path entries skipped (not a single-line absolute path): 1"
assert_true "neither source creates a removal command for the prefix" out_lacks "$PREFIX"
assert_true "the prefix is never sent to the status reader" test ! -s "$TM_LOG"

echo ""
echo "--- Fixed-only exclusions require a path rule to be managed ---"
PATTERN_ONLY="$A_HOME/fixed-only/node_modules"
GLOB_PATH="$SYS/versions/v1/generated"
mkdir -p "$PATTERN_ONLY" "$GLOB_PATH"
printf 'path|%s/versions/*/generated|globbed path rule\n' "$SYS" >> "$CONF"
printf '%s\n' "$PATTERN_ONLY" "$GLOB_PATH" > "$PL_DATA"
: > "$MD_OUT"
run_audit --audit
assert_eq 0 "$RC" "the fixed-only audit exits 0"
assert_true "only the expanded path rule is managed" out_has "Managed (matched by a current rule): 1"
assert_true "a fixed-only entry matching a pattern is unmanaged" \
    out_has "    sudo tmutil removeexclusion -p '$PATTERN_ONLY'"
assert_true "the expanded path rule has no removal command" out_lacks "removeexclusion -p '$GLOB_PATH'"

test_summary
