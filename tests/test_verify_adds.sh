#!/usr/bin/env bash
# test_verify_adds.sh — --verify-adds (issue #217)
#
# A zero exit from `tmutil addexclusion` records the command result, not the
# resulting status. --verify-adds reads the effective status again (a live
# `tmutil isexcluded`, never the prefetch cache) after each successful add.
#
# Verifies:
#   - an add followed by [Excluded] is counted once, with exactly one extra
#     read (plain route and sudo fixed-path fallback)
#   - [Included] (own diagnostic), an unreadable status and a malformed status
#     (a shared diagnostic) after a zero-exit add are errors with a nonzero
#     exit and never counted as newly excluded; other rules still run; no
#     second add, no removal
#   - already excluded paths and failed adds cost no extra read
#   - without the flag the query count is unchanged
#   - the flag is rejected with --dry-run, --report-only, --uninstall,
#     --export-brewfile (nothing written, no brew/tmutil call), --force
# Every scenario uses a throwaway HOME and stub tmutil/sudo binaries.
# Run: bash tests/test_verify_adds.sh   (Bash 3.2 and 5)
set -euo pipefail

export LANG=C
export LC_ALL=C
export TM_EXCLUSIONS_SKIP_INVENTORY=1
export TM_EXCLUSIONS_SKIP_DU=1
unset NO_COLOR TM_EXCLUSIONS_DEBUG_FIFO

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

if [[ "${EUID}" -eq 0 ]]; then
    test_skip root "the fixed-path fallback scenario needs user-writable routing outside \$HOME"
    exit 0
fi

echo "verify added exclusions tests"
echo "========================================"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
WORK="$(CDPATH='' cd -P "$WORK" && pwd)"

VA_HOME="$WORK/home"
VA_BIN="$WORK/bin"
VA_STATE="$WORK/state"
VA_OUT="$WORK/outside"
mkdir -p "$VA_HOME/.config/tm_exclusions" "$VA_BIN" "$VA_STATE" "$VA_OUT"
: > "$VA_HOME/.config/tm_exclusions/custom.conf"

# tmutil stub. Names drive the behaviour:
#   */already*    starts excluded
#   */noeffect*   add exits 0 but the path stays included
#   */unreadable* add works, then isexcluded fails
#   */garbled*    add works, then isexcluded prints something unparsable
#   */failadd*    add exits 1
#   */fallback*   plain add exits 1 (the sudo -p route then succeeds)
# State: excl (excluded paths), added (paths a write succeeded on), calls
# (every call, "isexcluded <p>", "add <p>", "sudo add -p <p>", "remove <p>").
cat > "$VA_BIN/tmutil" <<'STUB'
#!/bin/sh
printf '%s%s\n' "${VA_ROOT:+sudo }" "$*" >> "$VA_STATE/calls"
case "$1" in
    isexcluded)
        if grep -qxF -- "$2" "$VA_STATE/added" 2>/dev/null; then
            case "$2" in
                */unreadable*) printf 'tmutil: cannot check\n'; exit 1 ;;
                */garbled*) printf 'what? %s\n' "$2"; exit 0 ;;
            esac
        fi
        if grep -qxF -- "$2" "$VA_STATE/excl" 2>/dev/null; then
            printf '[Excluded] %s\n' "$2"
        else
            printf '[Included] %s\n' "$2"
        fi ;;
    addexclusion)
        if [ "$2" = -p ]; then
            [ "${VA_ROOT:-0}" = 1 ] || exit 1
            p="$3"
        else
            p="$2"
            case "$p" in */failadd*|*/fallback*) echo "tmutil: refused" >&2; exit 1 ;; esac
        fi
        case "$p" in */failadd*) echo "tmutil: refused" >&2; exit 1 ;; esac
        printf '%s\n' "$p" >> "$VA_STATE/added"
        case "$p" in */noeffect*) ;; *) printf '%s\n' "$p" >> "$VA_STATE/excl" ;; esac ;;
    removeexclusion)
        exit 0 ;;
esac
exit 0
STUB
cat > "$VA_BIN/sudo" <<'STUB'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$VA_STATE/sudo-calls"
case "$1" in
    -n|-v) exit 0 ;;
    tmutil) shift; VA_ROOT=1 exec tmutil "$@" ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$VA_BIN/"*
export VA_STATE VA_ROOT
VA_ROOT=""

VA_ENV=(env HOME="$VA_HOME" PATH="$VA_BIN:$PATH" VA_STATE="$VA_STATE"
    TM_EXCLUSIONS_DEFAULT_CONF="$VA_HOME/rules"
    TM_EXCLUSIONS_REPORT="$VA_HOME/report" TM_EXCLUSIONS_SKIP_DU=1
    TM_EXCLUSIONS_SKIP_INVENTORY=1 TM_EXCLUSIONS_PRIV_ROUTE=sudo)

# va_run <already-excluded-paths-file-content> args... (rules in $VA_HOME/rules)
va_run() {
    VA_RC=0
    printf '%s' "$1" > "$VA_STATE/excl"; shift
    : > "$VA_STATE/added"; : > "$VA_STATE/calls"; rm -f "$VA_STATE/sudo-calls"
    "${VA_ENV[@]}" bash "$TM_EXCLUSIONS" --lang en "$@" < /dev/null \
        > "$VA_HOME/out" 2> "$VA_HOME/err" || VA_RC=$?
}
# Number of recorded calls matching the fixed string $1.
va_calls() { grep -cxF -- "$1" "$VA_STATE/calls" || true; }
# shellcheck disable=SC2329 # invoked through assert_true
va_report_has() { grep -qF -- "$1" "$VA_HOME/report"; }

H="$VA_HOME"
mkdir -p "$H/good" "$H/already" "$H/noeffect" "$H/unreadable" "$H/garbled" \
    "$H/failadd" "$VA_OUT/fallback/noeffect"

# ---------------------------------------------------------------------------
# a. Plain add then [Excluded]: counted once, one extra live read
# ---------------------------------------------------------------------------
printf 'path|%s/good|good\n' "$H" > "$H/rules"
va_run ""
assert_eq 0 "$VA_RC" "baseline: plain apply without the flag exits 0"
assert_eq 1 "$(va_calls "isexcluded $H/good")" "baseline: one status query per path without the flag"
va_run "" --verify-adds
assert_eq 0 "$VA_RC" "verified plain add exits 0"
assert_eq 2 "$(va_calls "isexcluded $H/good")" "verified plain add: prefetch read plus one live read"
assert_eq 1 "$(va_calls "addexclusion $H/good")" "the add itself runs once"
assert_true "verified add is reported once as ADD" \
    test "$(grep -c "^ADD   $H/good " "$H/report")" -eq 1
assert_true "verified add is counted in Newly excluded" va_report_has "Newly excluded: 1"

# ---------------------------------------------------------------------------
# b. Fixed-path fallback (sudo tmutil addexclusion -p) then [Excluded]
# ---------------------------------------------------------------------------
printf 'path|%s/fallback|fallback\n' "$VA_OUT" > "$H/rules"
va_run "" --verify-adds
assert_eq 0 "$VA_RC" "verified sudo fixed-path fallback exits 0"
assert_eq 1 "$(va_calls "sudo addexclusion -p $VA_OUT/fallback")" "the fallback ran sudo tmutil addexclusion -p once"
assert_eq 2 "$(va_calls "isexcluded $VA_OUT/fallback")" "fallback: prefetch read plus one live read"
assert_true "fallback add is reported as ADD" grep -q "^ADD   $VA_OUT/fallback " "$H/report"

# ---------------------------------------------------------------------------
# c. Zero-exit add that does not take effect: distinct diagnostics
# ---------------------------------------------------------------------------
printf 'path|%s/noeffect|included after add\npath|%s/good|still processed\n' "$H" "$H" > "$H/rules"
va_run "" --verify-adds
assert_true "a path still included after a zero-exit add exits nonzero" test "$VA_RC" -ne 0
assert_true "the report names the still-included diagnostic" \
    va_report_has "ERROR Added but still included after verification: $H/noeffect"
assert_true "a still-included path is not reported as ADD" \
    not grep -q "^ADD   $H/noeffect" "$H/report"
assert_true "other rules keep processing and are counted" \
    grep -q "^ADD   $H/good " "$H/report"
assert_true "only the verified path counts as newly excluded" va_report_has "Newly excluded: 1"
assert_true "the run counts one error" va_report_has "Errors: 1"
assert_eq 1 "$(va_calls "addexclusion $H/noeffect")" "no second add after a failed verification"
assert_true "no removal after a failed verification" not grep -q 'removeexclusion' "$VA_STATE/calls"
assert_true "no sudo after a failed verification" not test -e "$VA_STATE/sudo-calls"

printf 'path|%s/unreadable|unreadable after add\n' "$H" > "$H/rules"
va_run "" --verify-adds
assert_true "an unreadable status after a zero-exit add exits nonzero" test "$VA_RC" -ne 0
assert_true "the report names the unreadable diagnostic" \
    va_report_has "ERROR Added but status unreadable after verification: $H/unreadable"
assert_true "an unreadable path is not reported as ADD" not grep -q "^ADD   " "$H/report"
assert_true "an unreadable path is not counted as newly excluded" va_report_has "Newly excluded: 0"

printf 'path|%s/garbled|malformed after add\n' "$H" > "$H/rules"
va_run "" --verify-adds
assert_true "a malformed status after a zero-exit add exits nonzero" test "$VA_RC" -ne 0
assert_true "a malformed status uses the unreadable diagnostic" \
    va_report_has "ERROR Added but status unreadable after verification: $H/garbled"
assert_true "a malformed path is not counted as newly excluded" va_report_has "Newly excluded: 0"

# The same through the sudo fixed-path route: the plain add fails, sudo -p
# succeeds but the path still reads as included.
printf 'path|%s/fallback/noeffect|fixed path not effective\n' "$VA_OUT" > "$H/rules"
va_run "" --verify-adds
assert_true "a fixed-path add still included afterwards exits nonzero" test "$VA_RC" -ne 0
assert_true "the fixed-path failure names the still-included diagnostic" \
    va_report_has "ERROR Added but still included after verification: $VA_OUT/fallback/noeffect"
assert_eq 1 "$(va_calls "sudo addexclusion -p $VA_OUT/fallback/noeffect")" \
    "no second privileged add after a failed verification"
assert_true "no removal after a failed fixed-path verification" not grep -q 'removeexclusion' "$VA_STATE/calls"

# ---------------------------------------------------------------------------
# d. No extra read for already excluded paths and failed writes
# ---------------------------------------------------------------------------
printf 'path|%s/already|already excluded\npath|%s/failadd|add fails\n' "$H" "$H" > "$H/rules"
va_run "$H/already
" --verify-adds
assert_true "a failed write still exits nonzero" test "$VA_RC" -ne 0
assert_eq 1 "$(va_calls "isexcluded $H/already")" "already excluded: only the prefetch read"
assert_eq 1 "$(va_calls "isexcluded $H/failadd")" "failed add: only the prefetch read"
assert_true "the failed add keeps its ordinary diagnostic" \
    va_report_has "ERROR Error excluding: $H/failadd"

# ---------------------------------------------------------------------------
# e. Flag rejected outside a plain apply run
# ---------------------------------------------------------------------------
printf 'path|%s/good|good\n' "$H" > "$H/rules"
for mode_flag in --dry-run --report-only --uninstall; do
    va_run "" --verify-adds "$mode_flag"
    assert_eq 1 "$VA_RC" "--verify-adds is rejected with $mode_flag"
    assert_true "$mode_flag rejection prints a diagnostic and runs nothing" \
        not test -s "$VA_STATE/calls"
done
# --export-brewfile must not silently skip the verification: reject before any
# write, leave a preexisting destination untouched and call neither brew nor tmutil.
cat > "$VA_BIN/brew" <<'STUB'
#!/bin/sh
printf 'brew %s\n' "$*" >> "$VA_STATE/calls"
for a in "$@"; do case "$a" in --file=*) printf 'dumped\n' > "${a#--file=}" ;; esac; done
exit 0
STUB
chmod +x "$VA_BIN/brew"
printf 'original\n' > "$H/Brewfile.keep"
for order in "--verify-adds --export-brewfile $H/Brewfile.keep" "--export-brewfile $H/Brewfile.keep --verify-adds" \
    "--verify-adds --export-brewfile=$H/Brewfile.keep"; do
    # shellcheck disable=SC2086 # intentional word splitting of the flag list
    va_run "" $order
    assert_eq 1 "$VA_RC" "rejected: $order"
    assert_eq "original" "$(cat "$H/Brewfile.keep")" "destination untouched: $order"
    assert_true "no brew or tmutil call: $order" not test -s "$VA_STATE/calls"
    assert_true "diagnostic names --export-brewfile: $order" grep -q -- '--export-brewfile' "$H/err"
done
# Config commands stop argument parsing, so the flag must be refused in both
# orders, before any config file is created or editor launched.
ED_MARK="$WORK/editor-ran"
cat > "$VA_BIN/fake-editor" <<EDSTUB
#!/bin/bash
: > "$ED_MARK"
EDSTUB
chmod +x "$VA_BIN/fake-editor"
for cmd in --list --edit --init; do
    for order in "--verify-adds $cmd" "$cmd --verify-adds"; do
        FRESH_HOME="$WORK/fresh-home"
        rm -rf "$FRESH_HOME" "$ED_MARK"
        mkdir -p "$FRESH_HOME"
        VA_RC=0
        # shellcheck disable=SC2086 # intentional word splitting of the flag list
        env HOME="$FRESH_HOME" PATH="$VA_BIN:$PATH" EDITOR="$VA_BIN/fake-editor" \
            bash "$TM_EXCLUSIONS" --lang en $order < /dev/null \
            > "$H/out" 2> "$H/err" || VA_RC=$?
        assert_eq 1 "$VA_RC" "rejected: $order"
        assert_true "no config created: $order" not test -e "$FRESH_HOME/.config"
        assert_true "editor not launched: $order" not test -e "$ED_MARK"
        assert_true "diagnostic names --verify-adds: $order" grep -q -- '--verify-adds' "$H/err"
    done
done
va_run "" --verify-adds --list
assert_eq 1 "$VA_RC" "--verify-adds is rejected with a config command"
va_run "" --help --verify-adds
assert_eq 0 "$VA_RC" "--help before --verify-adds still prints help"
va_run "" --verify-adds --help
assert_eq 0 "$VA_RC" "--help with --verify-adds still prints help"
assert_true "--help lists --verify-adds" grep -q -- '--verify-adds' "$H/out"
assert_true "--help states the apply-only live-status scope" \
    grep -qF -- '--verify-adds      Apply only: re-read the live status after each new exclusion (one extra lookup per write)' "$H/out"
va_run "" --lang fr --verify-adds --help
assert_true "French --help states the apply-only scope" \
    grep -qF -- 'Application seule : relire le statut effectif' "$H/out"

test_summary
