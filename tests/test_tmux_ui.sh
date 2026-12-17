#!/usr/bin/env bash
# test_tmux_ui.sh — optional two-pane tmux interface (#14)
#
# Verifies the observable contract without mutating Time Machine and, except for
# one opt-in isolated check on a dedicated -L socket, without touching a real
# tmux server:
#   - --tmux is documented (--help) and only activates on an interactive TTY
#   - two distinct destinations (progress/state vs the debug log stream)
#   - automatic fallback when tmux is missing or its launch fails
#   - --quiet and redirected stdout keep their current behavior even with --tmux
#   - arguments and exit status are preserved and the scan runs exactly once
#   - only the resources this run created are cleaned up
# Run: bash tests/test_tmux_ui.sh   (use /bin/bash 3.2 and Bash 5 both)
set -euo pipefail

export LANG=C
export LC_ALL=C
export TM_EXCLUSIONS_SKIP_INVENTORY=1
unset NO_COLOR TM_EXCLUSIONS_SKIP_DU TM_EXCLUSIONS_DEBUG_FIFO TM_EXCLUSIONS_TMUX_CHILD

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

B_HOME="$WORK/home"
B_BIN="$WORK/bin"
mkdir -p "$B_HOME/cache" "$B_BIN"

# tmutil stub: logs each subcommand so "the scan runs exactly once" is provable.
TMUTIL_CALLS="$WORK/tmutil.calls"
cat > "$B_BIN/tmutil" <<STUB
#!/bin/sh
printf '%s\n' "\$1" >> "$TMUTIL_CALLS"
if [ "\$1" = isexcluded ]; then printf '[Included] %s\n' "\$2"; fi
exit 0
STUB
cat > "$B_BIN/sudo" <<'STUB'
#!/bin/sh
case "$1" in -n|-v) exit 0 ;; tmutil) shift; exec tmutil "$@" ;; *) exit 1 ;; esac
STUB
cat > "$B_BIN/brew" <<'STUB'
#!/bin/sh
exit 0
STUB
chmod +x "$B_BIN/tmutil" "$B_BIN/sudo" "$B_BIN/brew"

# Minimal config: a single static path under the fake HOME, no system paths.
CONF="$WORK/min.conf"
printf 'path|%s/cache|tmux test path\n' "$B_HOME" > "$CONF"

isexcluded_count() { grep -c '^isexcluded$' "$TMUTIL_CALLS" 2>/dev/null || true; }

# ---------------------------------------------------------------------------
# PTY helper: run a command with stdout attached to a pseudo-terminal, capture
# the combined output into <out>, and return the command's status. python3 is
# portable and adds no header noise; the PTY-dependent tests are SKIPped when it
# is unavailable.
# ---------------------------------------------------------------------------
HAVE_PTY=0
PTY_RUNNER="$WORK/pty_runner.py"
if command -v python3 >/dev/null 2>&1; then
    HAVE_PTY=1
    cat > "$PTY_RUNNER" <<'PYEOF'
import os, pty, sys, errno, select, signal, time
argv = sys.argv[1:]
delay = float(os.environ.get("PTY_SIGNAL_AFTER") or 0)
signame = os.environ.get("PTY_SIGNAL") or "TERM"
ready_file = os.environ.get("PTY_SIGNAL_READY")
pid, fd = pty.fork()
if pid == 0:
    size = os.environ.get("PTY_SIZE")
    if size:
        import fcntl, struct, termios
        rows, cols = (int(v) for v in size.split("x"))
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    try:
        os.execvp(argv[0], argv)
    except OSError:
        os._exit(127)
    os._exit(127)

# Drain the master pty to stdout until end-of-stream. On Linux, reading the
# master after the slave side closes raises EIO instead of returning b""; that
# is the normal end, not an error, and must not lose the child's exit status.
# With PTY_SIGNAL_AFTER=<seconds>, the child receives PTY_SIGNAL once, then the
# drain continues: used to prove a signal reaches the CLI's cleanup.
sent = False
deadline = time.monotonic() + delay
missed_ready = False
while True:
    ready_to_signal = ready_file and os.path.exists(ready_file)
    if delay and not sent and (ready_to_signal or time.monotonic() >= deadline):
        missed_ready = ready_file and not ready_to_signal
        try:
            os.kill(pid, getattr(signal, "SIG" + signame))
        except OSError:
            pass
        sent = True
    if delay and not sent:
        ready, _, _ = select.select([fd], [], [], 0.05)
        if not ready:
            continue
    try:
        data = os.read(fd, 65536)
    except OSError as exc:
        if exc.errno == errno.EIO:
            break
        raise
    if not data:
        break
    sys.stdout.buffer.write(data)

_, status = os.waitpid(pid, 0)
if missed_ready:
    sys.exit("timed out waiting for the attached client")
if os.WIFEXITED(status):
    sys.exit(os.WEXITSTATUS(status))
sys.exit(128 + (os.WTERMSIG(status) if os.WIFSIGNALED(status) else 1))
PYEOF
fi
# run_pty <out> <cmd> [args...]: returns the command's exit status.
run_pty() {
    local out="$1"
    shift
    python3 "$PTY_RUNNER" "$@" > "$out" 2>&1
}

# Stub tmux: parses "-S <socket> <subcommand> ..." and records the subcommand,
# its arguments and the pane environment it would have received. It emulates the
# top pane (runs the re-exec wrapper), the bottom pane (nothing to read) and
# attach-session (blocks until kill-session on this socket). On
# TMUX_FAIL_NEW_SESSION=1 it fails new-session like an unavailable tmux; on
# TMUX_FAIL_SPLIT=1 it fails the log pane after the run has started.
STUB_TMUX_DIR="$WORK/tmux-stub"
mkdir -p "$STUB_TMUX_DIR"
cat > "$STUB_TMUX_DIR/tmux" <<'STUB'
#!/bin/sh
[ "$1" = -S ] || exit 1
closed="$2.closed"
socket="$2"
shift 2
sub="$1"
if [ "$sub" = start-server ]; then
    case "$*" in
        *"set-option -gw remain-on-exit on ; new-session "*)
            shift 7
            sub="$1"
            export retain_pane=1
            ;;
    esac
fi
printf 'SUB=%s ARGS=%s LOG=%s DEBUG_LOG=%s SOCK=%s\n' \
    "$sub" "$*" "${TM_EXCLUSIONS_TMUX_LOG:-}" "${TM_EXCLUSIONS_DEBUG_FIFO:-}" "${TM_EXCLUSIONS_TMUX_SOCK:-}" >> "$TMUX_CALLS"
if [ "${TMUX_FAIL_NEW_SESSION:-0}" = 1 ] && [ "$sub" = new-session ]; then exit 1; fi
if [ "${TMUX_FAIL_SPLIT:-0}" = 1 ] && [ "$sub" = split-window ]; then exit 1; fi
case "$sub" in
    display-message)
        # Top-pane supervisor: alive (default) or dead with a status.
        if [ -n "${TMUX_FAIL_PANE_READ_ONCE:-}" ] && [ ! -e "$socket.failed" ]; then
            case "$*" in
                *pane_dead*) : > "$socket.failed"; exit 1 ;;
            esac
        fi
        case "$*" in
            *'pane_dead}|#{pane_dead_status}|#{pane_dead_signal}'*)
                if [ -n "${TMUX_PANE_DIES:-}" ]; then
                    printf '1|%s|%s\n' "${TMUX_PANE_STATUS:-}" "${TMUX_PANE_SIGNAL:-}"
                else
                    printf '0||\n'
                fi
                ;;
            *pane_dead_status*) printf '%s\n' "${TMUX_PANE_STATUS:-}" ;;
            *) if [ -n "${TMUX_PANE_DIES:-}" ]; then printf '1\n'; else printf '0\n'; fi ;;
        esac
        exit 0
        ;;
    set-option) exit 0 ;;
esac
case "$sub" in
    has-session)
        [ ! -e "$closed" ]
        exit $?
        ;;
    kill-session)
        : > "$closed"
        ;;
    new-session)
        # In this scenario the pane dies before the wrapper runs its traps.
        case "$*" in *'#{pane_id}'*) printf '%%0\n' ;; esac
        if [ -n "${TMUX_PANE_SIGNAL:-}" ] && [ -z "${retain_pane:-}" ]; then
            : > "$closed"
        fi
        [ -z "${TMUX_PANE_DIES:-}" ] || exit 0
        if [ -n "${TMUX_KEEP_WRAPPER:-}" ]; then cp "$TM_EXCLUSIONS_TMUX_WRAPPER" "$TMUX_KEEP_WRAPPER" 2>/dev/null; fi
        # stdin from /dev/null so the wrapper's "press Enter" read never blocks
        # this stub (the real tmux pane provides a TTY instead).
        # Keep pane output on the test TTY, separate from new-session -P.
        "${TM_EXCLUSIONS_TMUX_WRAPPER}" < /dev/null >&2 &
        ;;
    attach-session)
        # Regression guard (not modelled by this stub otherwise): the real
        # client needs a read-write terminal on stdin. A read-only reopen
        # ("<") attaches it and it never draws, so the interface stays blank
        # while the scan runs unseen.
        if command -v python3 >/dev/null 2>&1; then
            if ! python3 -c 'import fcntl, os, sys
sys.exit(0 if (fcntl.fcntl(0, fcntl.F_GETFL) & os.O_ACCMODE) == os.O_RDWR else 1)' 2>/dev/null; then
                printf 'read-only stdin\n' >> "$TMUX_STDIN_BAD"
            fi
        fi
        i=0
        # The pane environment belongs to new-session. The separate client
        # sees session closure through its socket, just like real tmux.
        while [ ! -e "$closed" ] && [ "$i" -lt 400 ]; do
            sleep 0.05 2>/dev/null || sleep 1
            i=$((i + 1))
        done
        if [ ! -e "$closed" ]; then
            printf '%s\n' "$closed" >> "$TMUX_STUB_TIMEOUTS"
            exit 1
        fi
        if [ -n "${TMUX_SLOW_ATTACH:-}" ]; then
            # Model a stuck attached client after the pane exits. At this point
            # the inner CLI has cleaned its own work dir. Ctrl-C during a live
            # scan is exercised separately with real tmux.
            # Publish the PID atomically before the runner can send TERM.
            printf '%s\n' "$$" > "$PTY_SIGNAL_READY.tmp" &&
                mv "$PTY_SIGNAL_READY.tmp" "$PTY_SIGNAL_READY" || exit 1
            exec sleep "$TMUX_SLOW_ATTACH"
        fi
        ;;
esac
exit 0
STUB
chmod +x "$STUB_TMUX_DIR/tmux"

# Exported so the stub tmux (spawned by tmux_launch) always finds the log path,
# even in the help/redirect/--quiet scenarios that pass no explicit TMUX_CALLS.
export TMUX_CALLS="$WORK/tmux.calls" TMUX_STUB_TIMEOUTS="$WORK/attach-timeouts"
export TMUX_STDIN_BAD="$WORK/tmux-stdin-bad"

echo "tm-exclusions optional tmux interface tests (#14)"
echo "========================================"

# --- Help documents --tmux (en/fr), and a help/config command never launches it
echo ""
echo "--- Help documents --tmux ---"
assert_output_contains "--tmux" "--help lists --tmux (en)" \
    env HOME="$B_HOME" PATH="$B_BIN:$PATH" bash "$TM_EXCLUSIONS" --help
assert_output_contains "--tmux" "--help lists --tmux (fr)" \
    env HOME="$B_HOME" PATH="$B_BIN:$PATH" bash "$TM_EXCLUSIONS" --lang fr --help

: > "$TMUX_CALLS"
assert_exit_code 0 "--tmux --help exits 0 without launching tmux" \
    env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" bash "$TM_EXCLUSIONS" --tmux --help
assert_true "a help command never launches the tmux interface" test ! -s "$TMUX_CALLS"

# --- Redirected stdout: no tmux, current behavior, exit code preserved ---
echo ""
echo "--- Non-interactive stdout: no tmux ---"
: > "$TMUTIL_CALLS"
: > "$TMUX_CALLS"
assert_exit_code 0 "--tmux with redirected stdout still exits 0" \
    env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
        bash "$TM_EXCLUSIONS" --tmux --dry-run
assert_true "redirected stdout: tmux was never invoked" test ! -s "$TMUX_CALLS"
assert_eq 1 "$(isexcluded_count)" "redirected stdout: the scan still ran once"

# --- --quiet: no tmux, current behavior ---
echo ""
echo "--- --quiet keeps its behavior even with --tmux ---"
: > "$TMUX_CALLS"
assert_exit_code 0 "--tmux --quiet --dry-run exits 0" \
    env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
        bash "$TM_EXCLUSIONS" --tmux --quiet --dry-run
assert_true "--quiet: tmux was never invoked" test ! -s "$TMUX_CALLS"

if [ "$HAVE_PTY" -eq 0 ]; then
    echo "  SKIP interactive tmux tests: python3 (pty) unavailable"
else
    # --- tmux missing: warning to stderr, normal run, exit code preserved ---
    echo ""
    echo "--- tmux missing on an interactive TTY: fallback ---"
    : > "$TMUTIL_CALLS"
    rc=0
    run_pty "$WORK/out-no-tmux" \
        env HOME="$B_HOME" PATH="${TEST_SHIM_DIR}:$B_BIN:/usr/bin:/bin" TERM=xterm TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
            TM_EXCLUSIONS_TMUX_BIN="/nonexistent/tmux" \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_eq 0 "$rc" "tmux missing: the run still exits 0"
    assert_file_contains "$WORK/out-no-tmux" "tmux not found" \
        "tmux missing: the fallback is announced on stderr"
    assert_eq 1 "$(isexcluded_count)" "tmux missing: the scan still ran once"

    # --- tmux launch failure: fallback, no double scan ---
    echo ""
    echo "--- tmux launch failure: fallback ---"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    run_pty "$WORK/out-fail" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" TMUX_FAIL_NEW_SESSION=1 \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_eq 0 "$rc" "tmux new-session failure: the run still exits 0"
    assert_file_contains "$WORK/out-fail" "Could not start the tmux interface" \
        "tmux new-session failure: the fallback is announced"
    assert_eq 1 "$(isexcluded_count)" "tmux new-session failure: the scan ran exactly once (no double scan)"

    # --- after the tmux cleanup, the fallback run keeps its stderr ---
    # tmux_cleanup must not leave the shell's stderr (or any inherited fd)
    # redirected: the fallback scan that follows still reports its own errors.
    echo ""
    echo "--- fallback after cleanup keeps stderr ---"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    # The report warning is emitted after tmux_cleanup ran (fallback path): if
    # cleanup left the shell's stderr redirected, it would silently disappear.
    printf 'path|%s/cache|x\nsetting|report_path|/nonexistent-dir-xyz/r.txt\n' "$B_HOME" \
        > "$WORK/unwritable-report.conf"
    rc=0
    run_pty "$WORK/out-fail-err" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$WORK/unwritable-report.conf" TMUX_CALLS="$TMUX_CALLS" \
            TMUX_FAIL_NEW_SESSION=1 \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_file_contains "$WORK/out-fail-err" "Could not save report to" \
        "fallback after cleanup: stderr still works after tmux_cleanup"

    # --- log pane failure after the run started: no fallback, no second scan ---
    echo ""
    echo "--- log pane failure: single pane, no fallback ---"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    run_pty "$WORK/out-split-fail" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" TMUX_FAIL_SPLIT=1 \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_eq 0 "$rc" "log pane failure: the run still exits 0"
    assert_file_contains "$WORK/out-split-fail" "single tmux pane" \
        "log pane failure: the missing pane is reported"
    assert_eq 1 "$(isexcluded_count)" "log pane failure: the scan ran exactly once (no second scan)"
    assert_true "log pane failure: the client was still attached to the running session" \
        grep -q '^SUB=attach-session' "$TMUX_CALLS"

    # --- the top pane dies before it reports (signal before its traps) ---
    # The session must be closed by the supervisor and its exit status
    # published, instead of the parent waiting on the surviving log pane.
    echo ""
    echo "--- top pane dies without reporting ---"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    run_pty "$WORK/out-pane-dead" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" \
            TMUX_PANE_DIES=1 TMUX_PANE_STATUS=130 \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_eq 130 "$rc" "top pane died: the published pane status is returned"
    assert_true "top pane died: the session is closed by the supervisor" \
        grep -q '^SUB=kill-session' "$TMUX_CALLS"

    for signal_case in int:130 term:143 hup:129; do
        rc=0
        run_pty "$WORK/out-pane-signal" \
            env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
                TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_PANE_DIES=1 \
                TMUX_PANE_SIGNAL="${signal_case%:*}" TMUX_FAIL_PANE_READ_ONCE=1 \
                bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
        assert_eq "${signal_case#*:}" "$rc" "early ${signal_case%:*}: status survives launch and a transient read failure"
    done

    # --- no log pane at all with a run larger than any pipe buffer ---
    # The log target is a regular file, so neither a missing pane nor a closed
    # one can block the inner run; the PTY watchdog turns a regression (a FIFO
    # without a reader) into exit 143 instead of a dead test.
    echo ""
    echo "--- no log pane: a large run never blocks ---"
    BIG_CONF="$WORK/big.conf"
    : > "$BIG_CONF"
    bi=0
    while [ "$bi" -lt 400 ]; do
        printf 'path|%s/home/missing%d|many log lines for the FIFO\n' "$B_HOME" "$bi" >> "$BIG_CONF"
        bi=$((bi + 1))
    done
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    export PTY_SIGNAL_AFTER=25 PTY_SIGNAL=TERM
    run_pty "$WORK/out-big-fail" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$BIG_CONF" TMUX_CALLS="$TMUX_CALLS" TMUX_FAIL_SPLIT=1 \
            bash "$TM_EXCLUSIONS" --tmux --dry-run --verbose || rc=$?
    unset PTY_SIGNAL_AFTER PTY_SIGNAL
    assert_eq 0 "$rc" "no log pane: a verbose run of 400 paths still finishes"

    # --- TMPDIR too long for the platform socket path: normal single-pane run ---
    echo ""
    echo "--- TMPDIR too long for a unix socket: normal run ---"
    # 104 ASCII characters: over the limit even when $WORK is short (/tmp on Linux).
    LONG_TMP="$WORK/$(i=0; while [ "$i" -lt 104 ]; do printf 'd'; i=$((i + 1)); done)"
    mkdir -p "$LONG_TMP"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    run_pty "$WORK/out-long-tmp" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm TMPDIR="$LONG_TMP" \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_eq 0 "$rc" "long TMPDIR: the run still exits 0"
    assert_true "long TMPDIR: no tmux interface is attempted" test ! -s "$TMUX_CALLS"
    assert_eq 1 "$(isexcluded_count)" "long TMPDIR: the scan ran exactly once"

    # --- Interactive two panes (stub): wiring, single scan, exit code, cleanup ---
    echo ""
    echo "--- Interactive two panes (stub tmux) ---"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rm -f "$TMUX_STDIN_BAD"
    rc=0
    PTY_SIZE=41x132 run_pty "$WORK/out-two-panes" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_eq 0 "$rc" "interactive --tmux --dry-run exits 0 (child status preserved)"
    assert_true "the client is attached with a read-write terminal (read-only stdin draws nothing)" \
        test ! -s "$TMUX_STDIN_BAD"
    assert_true "top pane: new-session runs the re-exec wrapper" grep -q '^SUB=new-session' "$TMUX_CALLS"
    assert_true "bottom pane: split-window follows the debug log" grep -q '^SUB=split-window' "$TMUX_CALLS"
    assert_true "the log pane is stacked below the progress pane (split-window -v)" \
        grep -q '^SUB=split-window ARGS=split-window -d -t tm-exclusions -v ' "$TMUX_CALLS"
    assert_true "the session is created at the terminal size, not tmux's 80x24 default" \
        grep -q '^SUB=new-session ARGS=new-session -d -x 132 -y 41 ' "$TMUX_CALLS"
    # shellcheck disable=SC2016  # the \$ is a literal dollar in the recorded pane command
    assert_true "the two destinations differ: top runs the wrapper, bottom follows the log" \
        grep -q 'SUB=new-session ARGS=.*exec "\$TM_EXCLUSIONS_TMUX_WRAPPER"' "$TMUX_CALLS"
    # shellcheck disable=SC2016  # the \$ is a literal dollar in the recorded pane command
    assert_true "the bottom pane follows the run's debug log" \
        grep -q 'SUB=split-window ARGS=.*tail -n +1 -f' "$TMUX_CALLS"
    # shellcheck disable=SC2016  # the \$ is a literal dollar in the recorded pane command
    assert_true "the log pane follows the file the inner run appends to" \
        grep -q 'SUB=split-window ARGS=.*"\$TM_EXCLUSIONS_TMUX_LOG"' "$TMUX_CALLS"
    assert_true "the log pane never takes the keyboard (split-window -d)" \
        grep -q 'SUB=split-window ARGS=.*-d.*' "$TMUX_CALLS"
    assert_true "the dedicated server uses a private socket path (-S inside the work dir)" \
        grep -q 'SOCK=/.*tm_exc_work\.[A-Za-z0-9]*/s' "$TMUX_CALLS"
    assert_true "the child writes its log lines to the run's log file" \
        grep -q 'DEBUG_LOG=/.*debug\.log' "$TMUX_CALLS"
    assert_eq 1 "$(isexcluded_count)" "interactive two panes: the scan ran exactly once (no double scan)"
    assert_eq 0 "$(grep -c '^addexclusion$' "$TMUTIL_CALLS" || true)" \
        "interactive two panes: --dry-run preserved (no mutation)"
    assert_true "cleanup kills the session" grep -q '^SUB=kill-session' "$TMUX_CALLS"
    assert_true "cleanup kills the dedicated server" grep -q '^SUB=kill-server' "$TMUX_CALLS"
    assert_file_contains "$WORK/out-two-panes" "Summary" \
        "the progress/state pane still shows the interactive summary"

    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    run_pty "$WORK/out-tmux-apply" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" \
            bash "$TM_EXCLUSIONS" --tmux || rc=$?
    assert_eq 0 "$rc" "interactive --tmux apply does not contend with its own wrapper"
    assert_true "apply uses the tmux child" grep -q '^SUB=new-session' "$TMUX_CALLS"
    assert_eq 1 "$(grep -c '^addexclusion$' "$TMUTIL_CALLS" || true)" \
        "tmux apply mutates once"
    assert_true "tmux apply releases the mutation lock" \
        test ! -e "$B_HOME/.config/tm_exclusions/mutation.lock"

    # --- the wrapper writes its status once, at session close ---
    echo ""
    echo "--- Wrapper: a single status write ---"
    : > "$TMUX_CALLS"
    rm -f "$WORK/wrapper.copy"
    rc=0
    run_pty "$WORK/out-wrapper" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" \
            TMUX_KEEP_WRAPPER="$WORK/wrapper.copy" \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_eq 0 "$rc" "wrapper: the run still exits 0"
    assert_true "wrapper: the generated script was captured" test -s "$WORK/wrapper.copy"
    # shellcheck disable=SC2016  # the \$ is a literal dollar in the generated wrapper
    assert_eq 1 "$(grep -c '> "$TM_EXCLUSIONS_TMUX_RC.tmp"' "$WORK/wrapper.copy" || true)" \
        "wrapper: the status is written exactly once, through a temporary file"
    # No pipe into grep -q: pipefail turns its early exit into a SIGPIPE error.
    awk '/^finish\(\) \{$/ { getline; print; exit }' "$WORK/wrapper.copy" > "$WORK/finish-first.txt"
    assert_file_contains "$WORK/finish-first.txt" 'trap "" INT TERM HUP' \
        "wrapper: signals are ignored before anything else in finish"
    # shellcheck disable=SC2016  # the \$ is a literal dollar in the generated wrapper
    assert_true "wrapper: an already published status is never replaced" \
        grep -q '\[ -s "\$TM_EXCLUSIONS_TMUX_RC" \] && return 0' "$WORK/wrapper.copy"

    # --- Log pane style: same spacing and colours as the top pane ---
    echo ""
    echo "--- Log pane: styled like the top pane ---"
    STYLED_LOG="$WORK/styled.log"
    PLAIN_LOG="$WORK/plain.log"
    : > "$STYLED_LOG"
    : > "$PLAIN_LOG"
    run_pty "$WORK/out-styled" \
        env HOME="$B_HOME" PATH="$B_BIN:$PATH" TERM=xterm TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
            TM_EXCLUSIONS_TMUX_CHILD=1 TM_EXCLUSIONS_DEBUG_FIFO="$STYLED_LOG" \
            bash "$TM_EXCLUSIONS" --dry-run || true
    assert_true "log pane: category headers keep the heading colour" \
        grep -q "$(printf '\033')\\[1;35m══ " "$STYLED_LOG"
    # Check an action line itself, not only the category header.
    awk -v esc="$(printf '\033')" '
        found { if ($0 == "") ok = 1; exit }
        index($0, "Would exclude") { if (index($0, "  " esc "[1;36m") == 1) found = 1; else exit }
        END { exit ok ? 0 : 1 }' "$STYLED_LOG" > /dev/null && action_ok=1 || action_ok=0
    assert_eq 1 "$action_ok" \
        "log pane: an action line keeps the top pane indent, colour and trailing blank line"
    assert_true "log pane: trace tokens are coloured (WOULD)" \
        grep -q "$(printf '\033')\\[38;5;31mWOULD  $(printf '\033')\\[0m " "$STYLED_LOG"
    assert_true "log pane: trace timestamps are dimmed" \
        grep -q "^$(printf '\033')\\[2m\\[ *[0-9]*s\\]" "$STYLED_LOG"
    assert_true "log pane: section titles keep the heading colour" \
        grep -q "$(printf '\033')\\[1;35m  ━━ " "$STYLED_LOG"
    # Every token the script emits has a colour of its own (never dim, never shared).
    TOKENS_FUNCS="$WORK/tokens-funcs.sh"
    TOKENS_LOG="$WORK/tokens.log"
    write_functions_file "$TOKENS_FUNCS"
    tokens="$(grep -o 'trace_event [A-Z_]*' "$TM_EXCLUSIONS" | sort -u | awk '{print $2}' | tr '\n' ' ')"
    # shellcheck disable=SC2016  # expanded by the inner bash
    bash -c 'set -eu; source "$1"; exec 5>"$2"; DEBUG_LOG_FD=1; DEBUG_LOG_STYLED=1
        for t in $3; do trace_event "$t" detail; done' _ "$TOKENS_FUNCS" "$TOKENS_LOG" "$tokens"
    # One line per token: "<256-colour index> <dim 0|1> <contrast on black> <contrast on white>".
    cat > "$WORK/token-colours.awk" <<'AWK'
function lin(v) { v = v / 255; return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ^ 2.4 }
function level(x) { return x == 0 ? 0 : 55 + 40 * x }
{
    i = index($0, "] " esc "[")
    if (!i) { print "none 0 0 0"; next }
    c = substr($0, i + 4); sub(/m.*/, "", c)
    n = split(c, a, ";"); idx = "none"; dim = 0
    for (k = 1; k <= n; k++) {
        if (a[k] == "38" && a[k + 1] == "5") { idx = a[k + 2]; k += 2 }
        else if (a[k] == "2") dim = 1
    }
    if (idx >= 16 && idx <= 231) {
        q = idx - 16
        L = 0.2126 * lin(level(int(q / 36))) + 0.7152 * lin(level(int(q / 6) % 6)) + 0.0722 * lin(level(q % 6))
    } else if (idx >= 232 && idx <= 255) {
        L = lin(8 + 10 * (idx - 232))
    } else { print idx, dim, 0, 0; next }
    printf "%s %d %.2f %.2f\n", idx, dim, (L + 0.05) / 0.05, 1.05 / (L + 0.05)
}
AWK
    awk -v esc="$(printf '\033')" -f "$WORK/token-colours.awk" "$TOKENS_LOG" > "$WORK/token-colours.txt"
    assert_eq "$(printf '%s' "$tokens" | wc -w | tr -d ' ')" \
        "$(awk '$1 != "none" { print $1 }' "$WORK/token-colours.txt" | sort -u | grep -c .)" \
        "log pane: every trace token has a distinct 256-colour index"
    assert_eq 0 "$(awk '$2 == 1' "$WORK/token-colours.txt" | grep -c . || true)" \
        "log pane: no trace token is dim"
    assert_eq 0 "$(awk '$3 < 3 || $4 < 3' "$WORK/token-colours.txt" | grep -c . || true)" \
        "log pane: every token colour has at least 3:1 contrast on black and on white"

    WARN_CONF="$WORK/warn.conf"
    WARN_LOG="$WORK/warn.log"
    printf 'keep|not-an-absolute-path|invalid keep\n' > "$WARN_CONF"
    : > "$WARN_LOG"
    run_pty "$WORK/out-warn" \
        env HOME="$B_HOME" PATH="$B_BIN:$PATH" TERM=xterm TM_EXCLUSIONS_DEFAULT_CONF="$WARN_CONF" \
            TM_EXCLUSIONS_TMUX_CHILD=1 TM_EXCLUSIONS_DEBUG_FIFO="$WARN_LOG" \
            bash "$TM_EXCLUSIONS" --dry-run || true
    assert_true "log pane: warnings appear in yellow, like the top pane" \
        grep -q "^$(printf '\033')\\[33m  ⚠ Invalid keep rule" "$WARN_LOG"
    run_pty "$WORK/out-plain" \
        env HOME="$B_HOME" PATH="$B_BIN:$PATH" TERM=xterm TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
            TM_EXCLUSIONS_DEBUG_FIFO="$PLAIN_LOG" \
            bash "$TM_EXCLUSIONS" --dry-run || true
    assert_true "a debug log outside --tmux was written" test -s "$PLAIN_LOG"
    assert_true "a debug log outside --tmux has the plain action line" \
        grep -q '^  /.* → \[DRY-RUN\] Would exclude: 1$' "$PLAIN_LOG"
    assert_true "a debug log outside --tmux stays plain" \
        test "$(grep -c "$(printf '\033')" "$PLAIN_LOG" || true)" -eq 0

    # --- Exit status propagation: a failing child exits non-zero ---
    echo ""
    echo "--- Exit status propagation through tmux ---"
    BAD_CONF="$WORK/bad.conf"
    printf 'keep|not-an-absolute-path|invalid keep\n' > "$BAD_CONF"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    run_pty "$WORK/out-bad" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$BAD_CONF" TMUX_CALLS="$TMUX_CALLS" \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    assert_eq 1 "$rc" "a failing inner run exits 1 through the tmux wrapper"
    assert_true "the wrapper still cleaned up after the failing run" grep -q '^SUB=kill-server' "$TMUX_CALLS"

    # --- Paths with spaces and special characters are safe (#14) ---
    echo ""
    echo "--- Script path with spaces: %q quoting end to end ---"
    SPACED="$WORK/sp ace d/copy"
    mkdir -p "$SPACED/locales"
    cp "$TM_EXCLUSIONS" "$SPACED/tm_exclusions.sh"
    cp "$ROOT/locales/en.sh" "$ROOT/locales/fr.sh" "$SPACED/locales/"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    run_pty "$WORK/out-spaced" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" \
            bash "$SPACED/tm_exclusions.sh" --tmux --dry-run || rc=$?
    assert_eq 0 "$rc" "script in a spaced path: --tmux --dry-run exits 0"
    assert_eq 1 "$(isexcluded_count)" "script in a spaced path: the scan ran exactly once"
    assert_true "script in a spaced path: the wrapper ran the child" grep -q '^SUB=new-session' "$TMUX_CALLS"

    # --- SIGTERM while attached: cleanup runs, nothing is left behind ---
    echo ""
    echo "--- SIGTERM while attached: cleanup ---"
    # Short TMPDIR: the private tmux socket path must stay under macOS's
    # 104-byte unix-socket limit, or the interface falls back by design.
    TERM_TMP="$WORK/t"
    mkdir -p "$TERM_TMP"
    : > "$TMUTIL_CALLS"
    : > "$TMUX_CALLS"
    rc=0
    export PTY_SIGNAL_READY="$WORK/attached.pid" PTY_SIGNAL_AFTER=10 PTY_SIGNAL=TERM
    run_pty "$WORK/out-term" \
        env HOME="$B_HOME" PATH="$STUB_TMUX_DIR:$B_BIN:$PATH" TERM=xterm TMPDIR="$TERM_TMP" \
            TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TMUX_CALLS="$TMUX_CALLS" TMUX_SLOW_ATTACH=30 \
            bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
    unset PTY_SIGNAL_READY PTY_SIGNAL_AFTER PTY_SIGNAL
    assert_eq 143 "$rc" "SIGTERM while attached: the CLI exits 143 instead of waiting for the client"
    assert_eq 0 "$(find "$TERM_TMP" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" \
        "SIGTERM while attached: the private work directory is gone"
    assert_true "SIGTERM while attached: the attached client was stopped" \
        grep -q '^SUB=attach-session' "$TMUX_CALLS"
    client_pid="$(cat "$WORK/attached.pid")"
    # The kernel may still expose a terminated client until it is reaped.
    client_checks=0
    while kill -0 "$client_pid" 2>/dev/null && [ "$client_checks" -lt 40 ]; do
        sleep 0.05
        client_checks=$((client_checks + 1))
    done
    assert_true "SIGTERM while attached: the client PID has exited" not kill -0 "$client_pid" 2>/dev/null
    assert_true "stub tmux clients observed session closure within the deadline" test ! -s "$TMUX_STUB_TIMEOUTS"
    assert_true "SIGTERM while attached: the dedicated server was killed" \
        grep -q '^SUB=kill-server' "$TMUX_CALLS"

    # --- Real tmux: Ctrl-C in the top pane closes the session (no hang) ---
    echo ""
    echo "--- Real tmux: Ctrl-C in the top pane ---"
    if command -v tmux >/dev/null 2>&1; then
        CT_TMP="$WORK/c"
        mkdir -p "$CT_TMP"
        # A slow tmutil keeps the scan running while the interrupt is sent, so
        # the test always exercises the mid-scan path (a finished run keeps its
        # own status, which is a different, also valid outcome).
        CT_BIN="$WORK/ctbin"
        mkdir -p "$CT_BIN"
        cp "$B_BIN/tmutil" "$B_BIN/sudo" "$B_BIN/brew" "$CT_BIN/"
        cat > "$CT_BIN/tmutil" <<'CTSTUB'
#!/bin/sh
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
: > "$CT_READY"
# Hold the foreground operation until the interrupt, even on a busy runner.
# Removing the marker releases it if the outer test hits its deadline.
while [ -e "$CT_READY" ]; do sleep 0.1; done
printf '[Included] %s\n' "$2"
exit 0
CTSTUB
        chmod +x "$CT_BIN/tmutil"
        : > "$TMUTIL_CALLS"
        run_pty "$WORK/out-ctrlc" \
            env HOME="$B_HOME" PATH="${TEST_SHIM_DIR}:$CT_BIN:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" TERM=xterm \
                CT_READY="$WORK/ct.ready" TMPDIR="$CT_TMP" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
                bash "$TM_EXCLUSIONS" --tmux --dry-run &
        ct_runner=$!
        ct_sock=""
        ct_i=0
        while [ "$ct_i" -lt 100 ] && [ -z "$ct_sock" ]; do
            ct_sock="$(find "$CT_TMP" -maxdepth 2 -type s -name s 2>/dev/null | head -1)"
            [ -n "$ct_sock" ] || sleep 0.1 2>/dev/null || sleep 1
            ct_i=$((ct_i + 1))
        done
        assert_true "real tmux Ctrl-C: the private socket appears" test -n "$ct_sock"
        ct_i=0
        while [ ! -e "$WORK/ct.ready" ] && [ "$ct_i" -lt 100 ]; do
            sleep 0.1
            ct_i=$((ct_i + 1))
        done
        assert_true "real tmux Ctrl-C: tmutil is running before interrupt" test -e "$WORK/ct.ready"
        # Top pane = the first pane of the window (the wrapper); address it by
        # its pane id, since the window index is not guaranteed.
        ct_pane="$(tmux -S "$ct_sock" list-panes -F '#{pane_id}' 2>/dev/null | head -1)"
        assert_true "real tmux Ctrl-C: the top pane exists" test -n "$ct_pane"
        tmux -S "$ct_sock" send-keys -t "$ct_pane" C-c 2>/dev/null || true
        ct_waited=0
        while kill -0 "$ct_runner" 2>/dev/null && [ "$ct_waited" -lt 100 ]; do
            sleep 0.2 2>/dev/null || sleep 1
            ct_waited=$((ct_waited + 1))
        done
        ct_hang=0
        if kill -0 "$ct_runner" 2>/dev/null; then
            ct_hang=1
            rm -f "$WORK/ct.ready"
            kill -TERM "$ct_runner" 2>/dev/null || true
        fi
        rc=0
        wait "$ct_runner" 2>/dev/null || rc=$?
        assert_eq 0 "$ct_hang" "real tmux Ctrl-C: the CLI does not hang on a closed pane status"
        assert_eq 130 "$rc" "real tmux Ctrl-C: the run exits 130"
        assert_eq 0 "$(find "$CT_TMP" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" \
            "real tmux Ctrl-C: no socket or work directory left behind"
    else
        echo "  SKIP real tmux Ctrl-C: tmux not installed"
    fi

    # --- Real tmux: a lost client stops the run and leaves nothing behind ---
    echo ""
    echo "--- Real tmux: lost client mid-run ---"
    if command -v tmux >/dev/null 2>&1; then
        CL_TMP="$WORK/lost"
        mkdir -p "$CL_TMP"
        # Same slow tmutil as the Ctrl-C scenario: the scan must still be
        # running when the client disappears.
        CL_BIN="$WORK/clbin"
        mkdir -p "$CL_BIN"
        cp "$B_BIN/tmutil" "$B_BIN/sudo" "$B_BIN/brew" "$CL_BIN/"
        cat > "$CL_BIN/tmutil" <<'CLSTUB'
#!/bin/sh
# A child that ignores HUP models the real scanner: kill-session only HUPs the
# pane, so the inner run would never get to run its cleanup. Only TERM (sent to
# the pane's process group before the session goes away) stops it.
trap 'exit 130' INT
trap 'exit 143' TERM
trap '' HUP
: > "$CL_READY"
while [ -e "$CL_READY" ]; do sleep 0.1; done
printf '[Included] %s\n' "$2"
exit 0
CLSTUB
        chmod +x "$CL_BIN/tmutil"
        : > "$TMUTIL_CALLS"
        run_pty "$WORK/out-lost-client" \
            env HOME="$B_HOME" PATH="${TEST_SHIM_DIR}:$CL_BIN:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" TERM=xterm \
                CL_READY="$WORK/cl.ready" TMPDIR="$CL_TMP" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
                bash "$TM_EXCLUSIONS" --tmux --dry-run &
        cl_runner=$!
        cl_sock=""
        cl_i=0
        while [ "$cl_i" -lt 100 ] && [ -z "$cl_sock" ]; do
            cl_sock="$(find "$CL_TMP" -maxdepth 2 -type s -name s 2>/dev/null | head -1)"
            [ -n "$cl_sock" ] || sleep 0.1 2>/dev/null || sleep 1
            cl_i=$((cl_i + 1))
        done
        assert_true "real tmux lost client: the private socket appears" test -n "$cl_sock"
        cl_i=0
        while [ ! -e "$WORK/cl.ready" ] && [ "$cl_i" -lt 100 ]; do
            sleep 0.1
            cl_i=$((cl_i + 1))
        done
        assert_true "real tmux lost client: the scan is running before the kill" test -e "$WORK/cl.ready"
        # The socket and cl.ready can exist before attach-session runs (the pane
        # starts first). Poll for the client instead of racing it.
        cl_client=""
        cl_i=0
        while [ -z "$cl_client" ] && [ "$cl_i" -lt 100 ]; do
            cl_client="$(tmux -S "$cl_sock" list-clients -F '#{client_pid}' 2>/dev/null | head -1)" || cl_client=""
            [ -n "$cl_client" ] || sleep 0.1 2>/dev/null || sleep 1
            cl_i=$((cl_i + 1))
        done
        assert_true "real tmux lost client: a client is attached" test -n "$cl_client"
        kill "$cl_client" 2>/dev/null || true
        cl_waited=0
        while kill -0 "$cl_runner" 2>/dev/null && [ "$cl_waited" -lt 150 ]; do
            sleep 0.2 2>/dev/null || sleep 1
            cl_waited=$((cl_waited + 1))
        done
        if kill -0 "$cl_runner" 2>/dev/null; then
            rm -f "$WORK/cl.ready"
            kill -TERM "$cl_runner" 2>/dev/null || true
        fi
        rc=0
        wait "$cl_runner" 2>/dev/null || rc=$?
        assert_eq 1 "$rc" "real tmux lost client: the run stops with status 1"
        assert_file_contains "$WORK/out-lost-client" "Lost the tmux client" \
            "real tmux lost client: the attach loss is reported"
        # The inner pane's private work directory is the one that used to leak.
        assert_eq 0 "$(find "$CL_TMP" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" \
            "real tmux lost client: no socket or work directory left behind"
    else
        echo "  SKIP real tmux lost client: tmux not installed"
    fi

    # --- Real tmux: a detach at the closing prompt returns the scan status ---
    echo ""
    echo "--- Real tmux: detach at the closing prompt ---"
    if command -v tmux >/dev/null 2>&1; then
        DT_TMP="$WORK/d"
        mkdir -p "$DT_TMP"
        : > "$TMUTIL_CALLS"
        run_pty "$WORK/out-detach" \
            env HOME="$B_HOME" PATH="${TEST_SHIM_DIR}:$B_BIN:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" TERM=xterm \
                TMPDIR="$DT_TMP" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
                bash "$TM_EXCLUSIONS" --tmux --dry-run &
        dt_runner=$!
        dt_sock=""
        dt_i=0
        while [ "$dt_i" -lt 100 ] && [ -z "$dt_sock" ]; do
            dt_sock="$(find "$DT_TMP" -maxdepth 2 -type s -name s 2>/dev/null | head -1)"
            [ -n "$dt_sock" ] || sleep 0.1 2>/dev/null || sleep 1
            dt_i=$((dt_i + 1))
        done
        assert_true "real tmux detach: the private socket appears" test -n "$dt_sock"
        dt_pane="$(tmux -S "$dt_sock" list-panes -F '#{pane_id}' 2>/dev/null | head -1)"
        # Wait for the closing prompt: the status is published there, so a
        # detach must return it instead of making the parent re-attach.
        dt_i=0
        : > "$WORK/pane.txt"
        while [ "$dt_i" -lt 150 ]; do
            tmux -S "$dt_sock" capture-pane -p -t "$dt_pane" > "$WORK/pane.txt" 2>/dev/null || true
            grep -q "press Enter" "$WORK/pane.txt" 2>/dev/null && break
            sleep 0.2 2>/dev/null || sleep 1
            dt_i=$((dt_i + 1))
        done
        assert_true "real tmux detach: the closing prompt is shown" \
            grep -q "press Enter" "$WORK/pane.txt"
        tmux -S "$dt_sock" detach-client -s tm-exclusions 2>/dev/null || true
        dt_waited=0
        while kill -0 "$dt_runner" 2>/dev/null && [ "$dt_waited" -lt 100 ]; do
            sleep 0.2 2>/dev/null || sleep 1
            dt_waited=$((dt_waited + 1))
        done
        dt_hang=0
        if kill -0 "$dt_runner" 2>/dev/null; then
            dt_hang=1
            kill -TERM "$dt_runner" 2>/dev/null || true
        fi
        rc=0
        wait "$dt_runner" 2>/dev/null || rc=$?
        assert_eq 0 "$dt_hang" "real tmux detach: the CLI does not wait for a second client"
        assert_eq 0 "$rc" "real tmux detach: the published scan status is returned"
        assert_eq 0 "$(find "$DT_TMP" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" \
            "real tmux detach: no socket or work directory left behind"
    else
        echo "  SKIP real tmux detach: tmux not installed"
    fi

    # --- Real tmux (opt-in, isolated socket): two panes and full cleanup ---
    echo ""
    echo "--- Real tmux on a dedicated socket (skipped when tmux absent) ---"
    if command -v tmux >/dev/null 2>&1; then
        REAL_TMP="$WORK/r"
        mkdir -p "$REAL_TMP"
        : > "$TMUTIL_CALLS"
        rc=0
        run_pty "$WORK/out-real-tmux" \
            env HOME="$B_HOME" PATH="${TEST_SHIM_DIR}:$B_BIN:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" TERM=xterm \
                TMPDIR="$REAL_TMP" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" TM_EXCLUSIONS_TMUX_NO_HOLD=1 \
                bash "$TM_EXCLUSIONS" --tmux --dry-run || rc=$?
        assert_eq 0 "$rc" "real tmux: --tmux --dry-run exits 0"
        assert_eq 1 "$(isexcluded_count)" "real tmux: the scan ran exactly once"
        # A client attached with a read-only terminal draws nothing: the run
        # then succeeds silently and the terminal stays blank.
        assert_file_contains "$WORK/out-real-tmux" "tm-exclusions" \
            "real tmux: the interface is actually drawn in the terminal"
        assert_eq 0 "$(find "$REAL_TMP" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" \
            "real tmux: no socket or work directory left behind"
    else
        echo "  SKIP real tmux: tmux not installed"
    fi
fi

test_summary
