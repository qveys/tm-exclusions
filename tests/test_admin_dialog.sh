#!/usr/bin/env bash
# test_admin_dialog.sh — the macOS administrator authorization window route.
#   a. With the admin-dialog route, privileged changes are queued and run in ONE
#      osascript call; paths with spaces and apostrophes travel as arguments.
#   b. Success -> excluded; tmutil rc != 0 -> error; window cancelled (-128) or
#      refused -> Blocked (privileges), never an error.
#   c. Uninstall removals go through the same single window.
#   e. sudoers refusing tmutil: the account chosen by the user authorizes through su.
#   d. Unchanged behaviour: the sudo route and non-interactive auto runs never
#      call osascript; the dry-run shows (admin) and never opens the window.
# Every scenario uses a throwaway HOME and stub osascript / dseditgroup /
# launchctl / tmutil / sudo binaries. The only real osascript run (macOS) has no
# `administrator privileges` clause: no window, no privilege.
set -euo pipefail

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

# `-w` is always true for root: no path would need the privileged route.
if [[ "${EUID}" -eq 0 ]]; then
    test_skip root "admin dialog tests need a non-writable path outside \$HOME"
    exit 0
fi

echo "admin dialog tests"
echo "========================================"

WORK="$(mktemp -d)"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
WORK="$(CDPATH='' cd -P "$WORK" && pwd)"

export HOME="$WORK/home"
BIN="$WORK/bin"
STATE="$WORK/state"
SYS="$WORK/sys"
mkdir -p "$HOME/.config/tm_exclusions" "$BIN" "$STATE" "$SYS"
export TEST_STATE="$STATE"
export TM_EXCLUSIONS_DEFAULT_CONF="$WORK/default.conf"
export TM_EXCLUSIONS_SKIP_INVENTORY=1 TM_EXCLUSIONS_SKIP_DU=1
export TM_EXCLUSIONS_REPORT="$WORK/report"
export LANG=C LC_ALL=C
unset TM_EXCLUSIONS_EXTRA_CONF TM_EXCLUSIONS_REPORT_DESKTOP TM_EXCLUSIONS_LOCALES_DIR
: > "$HOME/.config/tm_exclusions/custom.conf"

# Two system paths the user cannot write (mode 555): one with spaces and an
# apostrophe, one with a semicolon and double quotes.
P1="$SYS/Dev Cache/it's here"
P2="$SYS/odd; rm -rf x \"q\""
mkdir -p "$P1" "$P2"
chmod 555 "$P1" "$P2"
printf '%s\n' included > "$STATE/status"
cat > "$TM_EXCLUSIONS_DEFAULT_CONF" <<CONF
path|$P1|system cache one
path|$P2|system cache two
CONF

# tmutil: status read from $STATE/status; every call recorded. A direct call to
# `addexclusion -p` would mean a privileged change ran outside the window.
cat > "$BIN/tmutil" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TEST_STATE/tmutil_calls"
case "$1" in
    isexcluded)
        if [ "$(cat "$TEST_STATE/status")" = excluded ]; then
            printf '[Excluded] %s\n' "$2"
        else
            printf '[Included] %s\n' "$2"
        fi ;;
esac
exit 0
STUB
# osascript: records one line per invocation and each argument (NUL-safe enough
# for these tests); answers like the window would. TEST_OSA_MODE: ok | fail |
# cancel | refuse | inject | failsecond. `fail` answers rc 1 for every change.
cat > "$BIN/osascript" <<'STUB'
#!/bin/bash
printf 'call\n' >> "$TEST_STATE/osa_calls"
shift  # the "-" script marker
cat >/dev/null  # AppleScript on stdin
printf '%s\n' "$@" >> "$TEST_STATE/osa_args"
case "${TEST_OSA_MODE:-ok}" in
    cancel) echo "execution error: User canceled. (-128)" >&2; exit 1 ;;
    compile) echo "execution error: syntax error: Expected end of line. (-2741)" >&2; exit 1 ;;
    refuse) echo "execution error: The administrator user name or password was incorrect. (-60007)" >&2; exit 1 ;;
esac
shift  # the prompt text
tok="$1"; shift  # per-run token
# Like the real `do shell script`: CR separators, no final line break.
idx=0; res=""; cr="$(printf '\r')"
while [ $# -ge 2 ]; do
    if [ "${TEST_OSA_MODE:-ok}" = fail ]; then
        res="${res}tmutil: boom${cr}${cr}@@rc:$tok:$idx:1${cr}"
    elif [ "${TEST_OSA_MODE:-ok}" = failsecond ] && [ "$idx" = 1 ]; then
        res="${res}tmutil: bad${cr}${cr}@@rc:$tok:$idx:1${cr}"
    elif [ "${TEST_OSA_MODE:-ok}" = inject ]; then
        res="${res}tmutil: noise @@rc:0:0${cr}@@rc:$idx:0${cr}@@rc:7:$idx:0${cr}${cr}@@rc:$tok:$idx:1${cr}"
    else
        res="${res}${cr}@@rc:$tok:$idx:0${cr}"
        [ "$1" = remove ] && printf '%s\n' included > "$TEST_STATE/status"
    fi
    idx=$((idx + 1)); shift 2
done
printf '%s' "${res%?}"
exit 0
STUB
printf '#!/bin/sh\nexit 67\n' > "$BIN/dseditgroup"
printf '#!/bin/sh\nprintf "Aqua\\n"\n' > "$BIN/launchctl"
printf '#!/bin/sh\nexit 1\n' > "$BIN/sudo"
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"

OUT="$WORK/out"
export TEST_CALLS="$WORK/unused"
reset() { : > "$STATE/osa_calls"; : > "$STATE/osa_args"; : > "$STATE/tmutil_calls"; printf '%s\n' "${1:-included}" > "$STATE/status"; }
osa_count() { grep -c '^call$' "$STATE/osa_calls" || true; }
run_route() { # <route> <mode> <expected-exit> [args...]
    local route="$1" mode="$2" want="$3"
    shift 3
    reset "${TEST_STATUS_START:-included}"
    TEST_OSA_MODE="$mode" TM_EXCLUSIONS_PRIV_ROUTE="$route" run_cli "$want" "$OUT" "$@"
}

# a + b: success
run_route admin-dialog ok 0 --quiet
assert_eq 1 "$(osa_count)" "success: one osascript invocation for both changes"
assert_true "path with spaces and apostrophe passed verbatim as one argument" \
    grep -Fxq "$P1" "$STATE/osa_args"
assert_true "path with semicolon and quotes passed verbatim as one argument" \
    grep -Fxq "$P2" "$STATE/osa_args"
assert_eq 2 "$(grep -cx 'add' "$STATE/osa_args")" "both operations are add"
assert_true "no direct privileged tmutil call outside the window" \
    not grep -q 'addexclusion' "$STATE/tmutil_calls"
assert_true "report records both additions" \
    grep -q "^ADD   $P1" "$TM_EXCLUSIONS_REPORT"
assert_true "report shows no blocked entry" not grep -q '^BLOCKED' "$TM_EXCLUSIONS_REPORT"

# b: tmutil failure inside the window
run_route admin-dialog fail 1 --quiet
assert_eq 1 "$(osa_count)" "failure: still one osascript invocation"
assert_true "tmutil failure is an ERROR with its message" \
    grep -q "^ERROR Error excluding: $P1 (tmutil: boom)" "$TM_EXCLUSIONS_REPORT"
assert_true "tmutil failure is not reported as blocked" \
    not grep -q '^BLOCKED' "$TM_EXCLUSIONS_REPORT"

# b: an `@@rc:` look-alike inside tmutil output does not shift the statuses
run_route admin-dialog inject 1 --quiet
assert_eq 2 "$(grep -c '^ERROR' "$TM_EXCLUSIONS_REPORT")" "inject: both changes keep their own (failed) status"
assert_true "inject: look-alike stays in the message" \
    grep -q "tmutil: noise @@rc:0:0" "$TM_EXCLUSIONS_REPORT"

# Same path listed twice around another (A, B, A): queued once, reported once,
# and a failure on B stays on B.
cp "$TM_EXCLUSIONS_DEFAULT_CONF" "$WORK/default.conf.orig"
cat > "$TM_EXCLUSIONS_DEFAULT_CONF" <<CONF
path|$P1|system cache one
path|$P2|system cache two
path|$P1|system cache one again
CONF
run_route admin-dialog failsecond 1 --quiet
assert_eq 2 "$(grep -cx 'add' "$STATE/osa_args")" "A,B,A: two queued operations"
assert_eq 1 "$(grep -c "^ADD   $P1" "$TM_EXCLUSIONS_REPORT")" "A,B,A: A has exactly one ADD line"
assert_eq 0 "$(grep -c "^ADD   $P2" "$TM_EXCLUSIONS_REPORT")" "A,B,A: B is not reported as added"
assert_eq 1 "$(grep -c "^ERROR Error excluding: $P2 (tmutil: bad)" "$TM_EXCLUSIONS_REPORT")" "A,B,A: B's error stays on B"
assert_eq 1 "$(grep -c '^ERROR' "$TM_EXCLUSIONS_REPORT")" "A,B,A: only one error"
assert_true "A,B,A: A counted once" grep -q '^Newly excluded: 1$' "$TM_EXCLUSIONS_REPORT"
cp "$WORK/default.conf.orig" "$TM_EXCLUSIONS_DEFAULT_CONF"

# b: window cancelled (-128) and refused credentials
for mode in cancel refuse; do
    run_route admin-dialog "$mode" 1 --quiet
    assert_eq 1 "$(osa_count)" "$mode: one osascript invocation"
    assert_eq 2 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "$mode: both changes are Blocked"
    assert_true "$mode: no ERROR line" not grep -q '^ERROR' "$TM_EXCLUSIONS_REPORT"
done

# b2: a real osascript failure (script compile error) is an ERROR with its
# diagnostic, not a silent "cancelled or refused" Blocked.
run_route admin-dialog compile 1 --quiet
assert_eq 2 "$(grep -c '^ERROR' "$TM_EXCLUSIONS_REPORT")" "compile error: both changes are Errors"
assert_true "compile error: diagnostic is reported" grep -q 'syntax error' "$TM_EXCLUSIONS_REPORT"
assert_true "compile error: not counted as Blocked" not grep -q '^BLOCKED' "$TM_EXCLUSIONS_REPORT"

# c: uninstall removals in one window
TEST_STATUS_START=excluded run_route admin-dialog ok 0 --uninstall --quiet
assert_eq 1 "$(osa_count)" "uninstall: one osascript invocation"
assert_eq 2 "$(grep -cx 'remove' "$STATE/osa_args")" "uninstall: both operations are remove"
assert_true "uninstall report records both removals" \
    grep -q "^REMOVE $P2" "$TM_EXCLUSIONS_REPORT"

# d: dry run shows (admin) and never opens the window
run_route admin-dialog ok 0 --dry-run --verbose
assert_eq 0 "$(osa_count)" "dry-run: osascript never invoked"
assert_true "dry-run marks the planned change (admin)" \
    grep -q "(admin)" "$OUT"
assert_true "dry-run does not say (sudo)" not grep -q "(sudo)" "$OUT"

# d: sudo route and non-interactive auto never call osascript (unchanged)
run_route sudo ok 1 --quiet
assert_eq 0 "$(osa_count)" "sudo route: osascript never invoked"
assert_eq 2 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "sudo route without sudo: both Blocked, as before"
run_route auto ok 1 --quiet </dev/null
assert_eq 0 "$(osa_count)" "auto route without a terminal: osascript never invoked"
run_route none ok 1 --quiet
assert_eq 0 "$(osa_count)" "none route: osascript never invoked"

FUNCS="$WORK/functions.sh"
write_functions_file "$FUNCS"

# Duplicate (op, target) pairs are queued once.
(
    # shellcheck disable=SC1090
    source "$FUNCS"
    require_functions admin_queue_push
    ADMIN_Q_COUNT=0
    admin_queue_push add /x/a
    admin_queue_push add /x/a
    admin_queue_push remove /x/a
    admin_queue_push add /x/b
    echo "$ADMIN_Q_COUNT" > "$STATE/qcount"
) 2>/dev/null || true
assert_eq 3 "$(cat "$STATE/qcount" 2>/dev/null)" "duplicate (op, target) is queued once"

# The size journal gets each queued path's own size, not the last one measured.
SA="$SYS/size a"; SB="$SYS/size b"
mkdir -p "$SA" "$SB"
(
    # shellcheck disable=SC1090
    source "$FUNCS"
    require_functions admin_queue_push admin_queue_complete admin_dialog_flush excl_track_path
    # shellcheck disable=SC1091
    source "$ROOT/locales/en.sh"
    declare_i18n_en
    unset TM_EXCLUSIONS_SKIP_DU
    # shellcheck disable=SC2034  # read by the sourced functions
    SIZE_UNSAFE_NOW=0
    ADMIN_Q_COUNT=0
    # shellcheck disable=SC2034
    for pair in "$SA:100" "$SB:900"; do
        admin_queue_push add "${pair%:*}"
        PATH_SIZE_NP="${pair%:*}"; PATH_SIZE_KB="${pair##*:}"
        admin_queue_complete "${pair%:*}" ""
    done
    export TEST_OSA_MODE=cancel
    admin_dialog_flush
    cat "$BLKD_FILE" > "$STATE/blkd_journal"
) >/dev/null 2>&1 || true
assert_eq "100 900" "$(cut -f2 "$STATE/blkd_journal" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" "queued paths keep their own sizes in the journal"

# Real osascript, no dialog and no privilege: the AppleScript text itself.
# tmutil is replaced by echo and the privilege clause is dropped.
if [[ "$(uname -s)" = Darwin ]] && [[ -x /usr/bin/osascript ]]; then
    REAL_OUT="$(
        # shellcheck disable=SC1090
        source "$FUNCS"
        require_functions admin_dialog_script
        QP="$SYS/it's; \"q\" x"
        admin_dialog_script /bin/echo "" |
            /usr/bin/osascript - "prompt" TOK add "$QP" remove "$SYS/two words" 2>&1
    )" || true
    REAL_OUT="${REAL_OUT//$'\r'/$'\n'}"
    assert_true "real osascript: path with ' ; \" arrives intact" \
        grep -Fq "addexclusion -p $SYS/it's; \"q\" x" <<<"$REAL_OUT"
    assert_true "real osascript: second path with spaces arrives intact" \
        grep -Fq "removeexclusion -p $SYS/two words" <<<"$REAL_OUT"
    assert_true "real osascript: status markers are indexed on their own line" \
        grep -Fxq "@@rc:TOK:1:0" <<<"$REAL_OUT"
else
    test_skip osascript "real osascript test needs macOS"
fi

# Auto selection with a terminal (pty via script(1)) for a non-admin, non-sudoer.
# script(1) syntax differs: BSD takes the command as arguments, util-linux needs -c.
run_pty() {
    if [[ "$(uname -s)" = Darwin ]]; then
        script -q /dev/null "$@" </dev/null >/dev/null 2>&1
    else
        script -q -c "$(printf '%q ' "$@")" /dev/null </dev/null >/dev/null 2>&1
    fi
}
if ! command -v script >/dev/null 2>&1; then
    test_skip script "auto route on a terminal needs script(1)"
elif ! run_pty true; then
    test_skip script "auto route on a terminal: script(1) cannot create a pty here"
else
    reset included
    TM_EXCLUSIONS_PRIV_ROUTE=auto TEST_OSA_MODE=ok run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 1 "$(osa_count)" "auto on a terminal, non-admin, GUI session: window used"
    reset included
    printf '#!/bin/sh\nexit 0\n' > "$BIN/dseditgroup"
    TM_EXCLUSIONS_PRIV_ROUTE=auto TEST_OSA_MODE=ok run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 0 "$(osa_count)" "auto on a terminal, admin-group member: sudo route kept"

    # An admin-group member whose sudoers policy refuses tmutil: `sudo -v`
    # works, `sudo -n true` and `sudo tmutil …` do not.
    cat > "$BIN/sudo" <<'STUB'
#!/bin/sh
case "$1" in
    -v) exit 0 ;;
    -n) exit 1 ;;
esac
printf '%s\n' "$*" >> "$TEST_STATE/sudo_calls"
echo "Sorry, user tester is not allowed to execute '/usr/bin/tmutil $*' as root on host." >&2
exit 1
STUB
    chmod +x "$BIN/sudo"

    # su(1) stub (`su -l USER -c CMD`): records its arguments, prints a password
    # prompt on stdout as the real one does, then RUNS the fixed command line in
    # TEST_SU_SHELL (default /bin/sh; tcsh in its own scenario) with every
    # `sudo tmutil` replaced by fake_tmutil, so nothing privileged executes.
    cat > "$BIN/su" <<'STUB'
#!/bin/sh
printf '%s\n' "$2" >> "$TEST_STATE/su_calls"
printf '%s\n' "$1" >> "$TEST_STATE/su_flags"
printf '%s\n' "$4" >> "$TEST_STATE/su_cmds"
printf 'Password:'
[ "${TEST_SU_MODE:-ok}" = deny ] && { echo "su: Sorry" >&2; exit 1; }
cmd=$(printf '%s' "$4" | sed "s#/usr/bin/sudo /usr/bin/tmutil#$TEST_BIN/fake_tmutil#g")
exec "${TEST_SU_SHELL:-/bin/sh}" -c "$cmd"
STUB
    cat > "$BIN/fake_tmutil" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TEST_STATE/su_exec"
[ "${TEST_FAKE_EXIT:-0}" != 0 ] && { echo "tmutil: failed on purpose" >&2; exit "$TEST_FAKE_EXIT"; }
if [ "${TEST_FAKE_REFUSE:-0}" = 1 ]; then
    [ "${TEST_FAKE_WARN:-0}" = 1 ] && printf 'warning: %0300d ' 0 >&2
    echo "Sorry, user admin is not allowed to execute '/usr/bin/tmutil $*' as root on host." >&2
    exit 1
fi
STUB
    chmod +x "$BIN/su" "$BIN/fake_tmutil"
    export TEST_BIN="$BIN"
    ME="$(id -un)"
    ADMIN="root"  # a valid account other than the one sudoers refuses

    # Auto route: sudoers refuses, the account named by the user authorizes both
    # changes in ONE su call; the window is never used and sudo is tried once.
    reset included; : > "$STATE/sudo_calls"; : > "$STATE/su_calls"; : > "$STATE/su_cmds"; : > "$STATE/su_exec"; : > "$STATE/su_flags"
    TM_EXCLUSIONS_ADMIN_USER="$ADMIN" TM_EXCLUSIONS_PRIV_ROUTE=auto run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 1 "$(grep -c . "$STATE/sudo_calls")" "sudoers refusal: sudo tried once, not once per path"
    assert_eq 0 "$(osa_count)" "sudoers refusal: no macOS window"
    assert_eq 1 "$(grep -c . "$STATE/su_calls")" "sudoers refusal: one su call for every queued change"
    assert_eq "$ADMIN" "$(head -n1 "$STATE/su_calls")" "sudoers refusal: su targets the chosen account"
    assert_eq "-l" "$(head -n1 "$STATE/su_flags")" "sudoers refusal: su starts a clean login environment (-l)"
    assert_true "sudoers refusal: the su command line carries no path" \
        not grep -Fq "$SYS" "$STATE/su_cmds"
    assert_eq 2 "$(wc -l < "$STATE/su_exec" | tr -d ' ')" "sudoers refusal: both changes ran in the account's shell"
    assert_true "sudoers refusal: the account's shell receives the apostrophe path verbatim" \
        grep -Fxq "addexclusion -p $P1" "$STATE/su_exec"
    assert_true "sudoers refusal: the account's shell receives the quoted path verbatim" \
        grep -Fxq "addexclusion -p $P2" "$STATE/su_exec"
    assert_true "sudoers refusal: no error left in the report" not grep -q '^ERROR' "$TM_EXCLUSIONS_REPORT"
    assert_true "sudoers refusal: report records the additions" grep -q "^ADD   $P1" "$TM_EXCLUSIONS_REPORT"

    # su refused (wrong password): the queued changes are Blocked, not errors.
    reset included; : > "$STATE/su_calls"; : > "$STATE/su_cmds"
    TEST_SU_MODE=deny TM_EXCLUSIONS_ADMIN_USER="$ADMIN" TM_EXCLUSIONS_PRIV_ROUTE=auto run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 2 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "su refused: both changes are Blocked"
    assert_true "su refused: no ERROR line" not grep -q '^ERROR' "$TM_EXCLUSIONS_REPORT"

    # The account's login shell is tcsh (closes descriptors above 2, reads `!`):
    # the batch still runs and a path with `!` arrives intact.
    if [[ -x /bin/tcsh ]]; then
        P3="$SYS/bang! x"
        mkdir -p "$P3"; chmod 555 "$P3"
        cp "$TM_EXCLUSIONS_DEFAULT_CONF" "$WORK/default.conf.keep"
        printf 'path|%s|bang path\n' "$P3" > "$TM_EXCLUSIONS_DEFAULT_CONF"
        reset included; : > "$STATE/su_calls"; : > "$STATE/su_exec"
        TEST_SU_SHELL=/bin/tcsh TM_EXCLUSIONS_ADMIN_USER="$ADMIN" TM_EXCLUSIONS_PRIV_ROUTE=auto run_pty bash "$TM_EXCLUSIONS" --quiet || true
        assert_true "tcsh account: the batch runs and the path with ! arrives intact" \
            grep -Fxq "addexclusion -p $P3" "$STATE/su_exec"
        assert_true "tcsh account: no error in the report" not grep -q '^ERROR' "$TM_EXCLUSIONS_REPORT"
        cp "$WORK/default.conf.keep" "$TM_EXCLUSIONS_DEFAULT_CONF"
    else
        test_skip tcsh "no /bin/tcsh on this system"
    fi

    # The chosen account is refused by sudoers too: the first change is tried,
    # reports sudo's message, and the rest is not attempted (Blocked).
    reset included; : > "$STATE/su_calls"; : > "$STATE/su_exec"
    TEST_FAKE_REFUSE=1 TM_EXCLUSIONS_ADMIN_USER="$ADMIN" TM_EXCLUSIONS_PRIV_ROUTE=auto run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 1 "$(wc -l < "$STATE/su_exec" | tr -d ' ')" "chosen account refused: tmutil attempted once"
    assert_eq 1 "$(grep -c '^ERROR' "$TM_EXCLUSIONS_REPORT")" "chosen account refused: one error"
    assert_true "chosen account refused: the error carries sudo's message" \
        grep -q "^ERROR .*not allowed to execute" "$TM_EXCLUSIONS_REPORT"
    assert_eq 1 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "chosen account refused: the other change is Blocked"
    assert_eq 0 "$(find /private/tmp /tmp -maxdepth 1 -name 'tm_exc_admin.*' 2>/dev/null | wc -l | tr -d ' ')" "no temporary batch file is left behind"

    # A real exit status 126 from tmutil is an ERROR, not a skipped (Blocked) change.
    reset included; : > "$STATE/su_exec"
    TEST_FAKE_EXIT=126 TM_EXCLUSIONS_ADMIN_USER="$ADMIN" TM_EXCLUSIONS_PRIV_ROUTE=auto run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 2 "$(wc -l < "$STATE/su_exec" | tr -d ' ')" "exit 126: both changes were attempted"
    assert_eq 2 "$(grep -c '^ERROR' "$TM_EXCLUSIONS_REPORT")" "exit 126: both are errors"
    assert_true "exit 126: nothing is reported Blocked" not grep -q '^BLOCKED' "$TM_EXCLUSIONS_REPORT"

    # A refused removal keeps sudo's message even behind a long warning.
    reset excluded; : > "$STATE/su_exec"
    TEST_FAKE_REFUSE=1 TEST_FAKE_WARN=1 TM_EXCLUSIONS_ADMIN_USER="$ADMIN" TM_EXCLUSIONS_PRIV_ROUTE=auto run_pty bash "$TM_EXCLUSIONS" --uninstall --quiet || true
    assert_eq 1 "$(wc -l < "$STATE/su_exec" | tr -d ' ')" "refused removal: tmutil attempted once"
    assert_true "refused removal: sudo's message survives a long leading warning" \
        grep -q "^ERROR .*not allowed to execute" "$TM_EXCLUSIONS_REPORT"
    assert_eq 1 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "refused removal: the other change is Blocked"

    # The account sudoers just refused is not accepted again (no default either).
    reset included; : > "$STATE/su_calls"; : > "$STATE/su_cmds"
    TM_EXCLUSIONS_ADMIN_USER="$ME" TM_EXCLUSIONS_PRIV_ROUTE=auto run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 0 "$(grep -c . "$STATE/su_calls")" "refused identity: su never invoked"
    assert_eq 2 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "refused identity: both changes are Blocked"

    # An invalid account name never reaches su.
    reset included; : > "$STATE/su_calls"; : > "$STATE/su_cmds"
    TM_EXCLUSIONS_ADMIN_USER='x; touch /tmp/pwned' TM_EXCLUSIONS_PRIV_ROUTE=auto run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 0 "$(grep -c . "$STATE/su_calls")" "invalid account name: su never invoked"
    assert_eq 2 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "invalid account name: both changes are Blocked"

    # sudo -n passes (cached or NOPASSWD for other commands) yet refuses tmutil,
    # in a run without terminal: one error, the other path blocked, one sudo call.
    cp "$BIN/sudo" "$WORK/sudo.refusing"
    cat > "$BIN/sudo" <<'STUB'
#!/bin/sh
case "$1" in
    -v) exit 0 ;;
    -n) exit 0 ;;
esac
printf '%s\n' "$*" >> "$TEST_STATE/sudo_calls"
echo "Sorry, user tester is not allowed to execute '/usr/bin/tmutil $*' as root on host." >&2
exit 1
STUB
    chmod +x "$BIN/sudo"
    reset included; : > "$STATE/sudo_calls"; : > "$STATE/su_calls"
    TM_EXCLUSIONS_PRIV_ROUTE=auto TEST_OSA_MODE=ok run_cli 1 "$OUT" --quiet </dev/null
    assert_eq 1 "$(grep -c . "$STATE/sudo_calls")" "refusal with a passing sudo -n: sudo tried once"
    assert_eq 1 "$(grep -c '^ERROR' "$TM_EXCLUSIONS_REPORT")" "refusal with a passing sudo -n: one error"
    assert_eq 1 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "refusal with a passing sudo -n: the other path is blocked"
    cp "$WORK/sudo.refusing" "$BIN/sudo"

    # An explicit sudo route is never replaced: one error, the rest blocked.
    reset included; : > "$STATE/sudo_calls"; : > "$STATE/su_calls"
    TM_EXCLUSIONS_PRIV_ROUTE=sudo run_pty bash "$TM_EXCLUSIONS" --quiet || true
    assert_eq 0 "$(grep -c . "$STATE/su_calls")" "explicit sudo route: su never invoked"
    assert_eq 1 "$(grep -c '^ERROR' "$TM_EXCLUSIONS_REPORT")" "explicit sudo route: one error with sudo's message"
    assert_eq 1 "$(grep -c '^BLOCKED' "$TM_EXCLUSIONS_REPORT")" "explicit sudo route: the other path is blocked"
fi

test_summary
