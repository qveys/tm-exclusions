#!/usr/bin/env bash
# test_trace.sh — real-time trace of the debug log (--tmux bottom pane, --trace)
#
# Verifies the observable contract:
#   - --trace is documented (--help, en/fr)
#   - the debug sink receives one line per decision, as it happens (not batched)
#   - --trace adds every directory the scan visits, and honours the path-based
#     prune layers (prune zones, known static exclusions)
#   - without --trace no traversal line appears; without a debug sink an
#     explicit --trace falls back to stderr
#   - the trace never reaches stdout or the saved report
#   - --trace costs exactly one extra find pass
# Run: bash tests/test_trace.sh
set -euo pipefail

export LANG=C
export LC_ALL=C
export TM_EXCLUSIONS_SKIP_DU=1 TM_EXCLUSIONS_SKIP_INVENTORY=1
unset NO_COLOR TM_EXCLUSIONS_DEBUG_FIFO TMUX_MODE TRACE TM_EXCLUSIONS_TMUX_CHILD

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

T_HOME="$WORK/home"
T_BIN="$WORK/bin"
mkdir -p "$T_HOME/Work/present/child" "$T_HOME/Work/already" \
    "$T_HOME/Work/proj/node_modules/pkg/lib" "$T_HOME/Work/proj/sub/app" \
    "$T_HOME/Work/zone/deep/node_modules" "$T_HOME/Work/plain/only" \
    "$T_HOME/Work/Pics.photoslibrary/Originals/deep" "$T_BIN"

TMUTIL_CALLS="$WORK/tmutil.calls"
FIND_CALLS="$WORK/find.calls"
: > "$TMUTIL_CALLS"
: > "$FIND_CALLS"

# tmutil stub: "already" is excluded, everything else is included; every
# mutation is recorded so the TMUTIL trace line can be matched exactly.
cat > "$T_BIN/tmutil" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >> "$TMUTIL_CALLS"
if [ "\$1" = isexcluded ]; then
    case "\$2" in
        */already) printf '[Excluded] %s\n' "\$2" ;;
        *) printf '[Included] %s\n' "\$2" ;;
    esac
fi
exit 0
STUB
# find stub: count invocations, then defer to the real binary.
cat > "$T_BIN/find" <<STUB
#!/bin/sh
printf 'x\n' >> "$FIND_CALLS"
exec /usr/bin/find "\$@"
STUB
chmod +x "$T_BIN"/*

CONF="$WORK/default.conf"
cat > "$CONF" <<CONF
path|\$HOME/Work/present|static present
path|\$HOME/Work/already|static already excluded
path|\$HOME/Work/missing|static absent
pattern|node_modules|node modules
prune|\$HOME/Work/zone|prune zone
CONF

# run_trace <name> <args...>: isolated run over the fixture tree. Writes the
# debug log, stdout and stderr under $WORK/<name>.*
run_trace() {
    local name="$1"
    shift
    HOME="$T_HOME" PATH="$T_BIN:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
        TM_EXCLUSIONS_REPORT="$WORK/$name.report" \
        TM_EXCLUSIONS_DEBUG_FIFO="$WORK/$name.log" \
        bash "$TM_EXCLUSIONS" "$@" > "$WORK/$name.out" 2> "$WORK/$name.err" || true
}

find_calls() { grep -c '^x$' "$FIND_CALLS" 2>/dev/null || true; }

echo "tm-exclusions trace tests (--trace, debug log, tmux bottom pane)"
echo "========================================"

# --- Help documents --trace (en/fr) ---
echo ""
echo "--- Help documents --trace ---"
assert_output_contains "--trace" "--help lists --trace (en)" \
    env HOME="$T_HOME" PATH="$T_BIN:$PATH" "$TEST_BASH" "$TM_EXCLUSIONS" --help
assert_output_contains "--trace" "--help lists --trace (fr)" \
    env HOME="$T_HOME" PATH="$T_BIN:$PATH" "$TEST_BASH" "$TM_EXCLUSIONS" --lang fr --help

# --- Decisions reach the debug sink in real time ---
echo ""
echo "--- Decisions on the debug sink ---"
: > "$FIND_CALLS"
run_trace decisions --dry-run
assert_eq 1 "$(find_calls)" "one work traversal without --trace"
assert_file_contains "$WORK/decisions.log" "STAGE   static paths" \
    "the trace announces the static stage"
assert_file_contains "$WORK/decisions.log" "WOULD   $T_HOME/Work/present" \
    "a present static path is traced with its decision"
assert_file_contains "$WORK/decisions.log" "SKIP    $T_HOME/Work/missing" \
    "an absent path is traced as a skip"
assert_file_contains "$WORK/decisions.log" "OK      $T_HOME/Work/already" \
    "an already excluded path is traced as OK"
assert_file_contains "$WORK/decisions.log" "MATCH   $T_HOME/Work/proj/node_modules" \
    "a discovered match is traced"
assert_file_contains "$WORK/decisions.log" "WOULD   $T_HOME/Work/proj/node_modules" \
    "the match decision is traced"
assert_file_contains "$WORK/decisions.log" "SCAN    end checked=" \
    "the scan end summary is traced"
assert_true "the scan end summary includes the blocked count" \
    grep -Eq 'SCAN    end checked=.* blocked=0$' "$WORK/decisions.log"
assert_file_lacks_regex "$WORK/decisions.log" '^\[ *[0-9]+s\] WALK ' \
    "no traversal line without --trace"
assert_file_lacks_regex "$WORK/decisions.out" '^\[ *[0-9]+s\]' \
    "a trace line never reaches stdout"
assert_file_lacks_regex "$WORK/decisions.report" '^\[ *[0-9]+s\]' \
    "a trace line never reaches the saved report"

# --- --trace lists every visited directory, and honours path-based pruning ---
echo ""
echo "--- --trace: traversal trace ---"
: > "$FIND_CALLS"
run_trace walk --dry-run --trace
assert_eq 2 "$(find_calls)" "--trace adds exactly one traversal pass"
assert_file_contains "$WORK/walk.log" "WALK    $T_HOME/Work/plain/only" \
    "a directory without any match is traced"
assert_file_contains "$WORK/walk.log" "WALK    $T_HOME/Work/zone" \
    "a prune zone is listed where the walk stopped"
assert_file_lacks_regex "$WORK/walk.log" "WALK .*/Work/zone/deep" \
    "the walk never descends into a prune zone"
assert_file_lacks_regex "$WORK/walk.log" "WALK .*/Work/present/" \
    "the walk stops at a known static exclusion"
assert_file_contains "$WORK/walk.log" "WALK    $T_HOME/Work/present" \
    "the static exclusion boundary itself is listed before stopping"
assert_file_lacks_regex "$WORK/walk.log" "WALK .*/Work/Pics[.]photoslibrary" \
    "photo libraries are pruned like the work scan (never listed)"
assert_file_contains "$WORK/walk.log" "WALK    $T_HOME/Work/proj/node_modules" \
    "a pattern match is listed where the walk stopped"
assert_file_lacks_regex "$WORK/walk.log" "WALK .*/Work/proj/node_modules/" \
    "the walk never descends into a match the work scan prunes (node_modules/<package>)"
assert_file_contains "$WORK/walk.log" "PRUNE   $T_HOME/Work/zone" \
    "the prune decision is traced once"

# --- TM_EXCLUSIONS_NO_SCAN_PRUNE=1: the walk honours the escape hatch ---
echo ""
echo "--- --trace with the full traversal (TM_EXCLUSIONS_NO_SCAN_PRUNE=1) ---"
TMP_SAVE="$WORK/noprune.log"
HOME="$T_HOME" PATH="$T_BIN:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
    TM_EXCLUSIONS_REPORT="$WORK/noprune.report" TM_EXCLUSIONS_DEBUG_FIFO="$TMP_SAVE" \
    TM_EXCLUSIONS_NO_SCAN_PRUNE=1 bash "$TM_EXCLUSIONS" --dry-run --trace \
    > "$WORK/noprune.out" 2> "$WORK/noprune.err" || true
assert_file_contains "$TMP_SAVE" "WALK    $T_HOME/Work/zone/deep/node_modules" \
    "the unpruned walk visits the zone's subtree"
assert_file_contains "$TMP_SAVE" "WALK    $T_HOME/Work/present" \
    "the unpruned walk visits a known static exclusion"
assert_file_contains "$TMP_SAVE" "WALK    $T_HOME/Work/proj/node_modules/pkg" \
    "the unpruned walk visits the children of a match"
assert_file_lacks_regex "$TMP_SAVE" "WALK .*/Work/Pics[.]photoslibrary" \
    "photo libraries stay pruned even with TM_EXCLUSIONS_NO_SCAN_PRUNE=1"

# --- --trace without a debug sink: stderr, and never stdout ---
echo ""
echo "--- --trace without a sink: stderr ---"
HOME="$T_HOME" PATH="$T_BIN:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
    TM_EXCLUSIONS_REPORT="$WORK/nosink.report" \
    bash "$TM_EXCLUSIONS" --dry-run --trace > "$WORK/nosink.out" 2> "$WORK/nosink.err" || true
assert_file_contains "$WORK/nosink.err" "WALK    $T_HOME/Work/plain/only" \
    "an explicit --trace without a sink writes the walk to stderr"
assert_file_contains "$WORK/nosink.err" "SCAN    end checked=" \
    "the decisions go to stderr too"
assert_file_lacks_regex "$WORK/nosink.out" '^\[ *[0-9]+s\]' \
    "stdout still holds no trace line"

# --- A closed stderr never changes the exit status ---
echo ""
echo "--- --trace with stderr closed ---"
rc=0
HOME="$T_HOME" PATH="$T_BIN:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
    TM_EXCLUSIONS_REPORT="$WORK/closed.report" \
    bash "$TM_EXCLUSIONS" --dry-run --trace > "$WORK/closed.out" 2>&- || rc=$?
assert_eq 0 "$rc" "--trace keeps the exit status when stderr is closed"
assert_true "--trace with a closed stderr still writes the report" \
    test -s "$WORK/closed.report"
assert_file_contains "$WORK/closed.report" "$T_HOME/Work/proj/node_modules" \
    "the report still includes the match with stderr closed"
assert_file_lacks_regex "$WORK/closed.report" '^\[ *[0-9]+s\]' \
    "the report contains no trace lines with stderr closed"
rc=0
HOME="$T_HOME" PATH="$T_BIN:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$CONF" \
    TM_EXCLUSIONS_REPORT="$WORK/closed-plain.report" \
    bash "$TM_EXCLUSIONS" --dry-run > "$WORK/closed-plain.out" 2>&- || rc=$?
assert_eq 0 "$rc" "a closed stderr never changes the exit status, with or without --trace"

# --- Real time: the log grows while the scan is still blocked in tmutil ---
echo ""
echo "--- Real time: the log grows mid-run ---"
RT_BIN="$WORK/rtbin"
mkdir -p "$RT_BIN"
cp "$T_BIN/find" "$RT_BIN/find"
cat > "$RT_BIN/tmutil" <<'RTSTUB'
#!/bin/sh
if [ "$1" = isexcluded ]; then
    # The parent waits for this marker to prove the log grows mid-run; the
    # release marker is persistent, so a child starting after the release
    # never blocks (a deleted marker could be recreated and never removed).
    : > "$RT_READY"
    while [ ! -e "$RT_RELEASE" ]; do sleep 0.05; done
    printf '[Included] %s\n' "$2"
fi
exit 0
RTSTUB
chmod +x "$RT_BIN"/*
RT_CONF="$WORK/rt.conf"
printf 'pattern|node_modules|node modules\n' > "$RT_CONF"
: > "$WORK/rt.log"
HOME="$T_HOME" PATH="$RT_BIN:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$RT_CONF" \
    TM_EXCLUSIONS_REPORT="$WORK/rt.report" TM_EXCLUSIONS_DEBUG_FIFO="$WORK/rt.log" \
    RT_READY="$WORK/rt.ready" RT_RELEASE="$WORK/rt.release" \
    bash "$TM_EXCLUSIONS" --dry-run --trace > "$WORK/rt.out" 2> "$WORK/rt.err" &
rt_pid=$!
rt_i=0
while [ ! -e "$WORK/rt.ready" ] && [ "$rt_i" -lt 150 ]; do
    sleep 0.05 2>/dev/null || sleep 1
    rt_i=$((rt_i + 1))
done
assert_true "real time: the scan is blocked inside tmutil" test -e "$WORK/rt.ready"
assert_file_contains "$WORK/rt.log" "SCAN    start root=" \
    "real time: the start line exists before the first decision"
assert_file_contains "$WORK/rt.log" "WALK    $T_HOME/Work/proj/node_modules" \
    "real time: the walk already streamed while tmutil still runs"
assert_file_lacks_regex "$WORK/rt.log" '^\[ *[0-9]+s\] SCAN    end ' \
    "real time: the end summary is written only after the scan"
: > "$WORK/rt.release"
rt_rc=0
wait "$rt_pid" || rt_rc=$?
assert_eq 0 "$rt_rc" "real time: the released run exits 0"
assert_file_contains "$WORK/rt.log" "SCAN    end checked=" \
    "real time: the end summary appears once the run completes"

test_summary
