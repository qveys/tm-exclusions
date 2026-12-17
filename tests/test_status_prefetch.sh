#!/usr/bin/env bash
# test_status_prefetch.sh — parallel tmutil status prefetch (perf)
#
# One `tmutil isexcluded` costs an XPC round trip (0.07-0.15 s, more while a
# backup runs) and a run checks about a thousand paths. Reading a status has no
# side effect, so the candidate list is read once with several tmutil processes
# and every decision then reads the recorded status.
#
# Verifies:
#   - each path is checked exactly once, and the recorded status is honoured
#     (Excluded stays "already excluded", Included stays "would add")
#   - TM_EXCLUSIONS_STATUS_JOBS>1 really runs tmutil concurrently (observed)
#   - TM_EXCLUSIONS_STATUS_JOBS=1 keeps the sequential behaviour
#   - a failed status read is an error, never a silent "included"
# Run: bash tests/test_status_prefetch.sh   (Bash 3.2 and 5)
set -euo pipefail

export LANG=C
export LC_ALL=C
export TM_EXCLUSIONS_SKIP_INVENTORY=1
export TM_EXCLUSIONS_SKIP_DU=1
unset NO_COLOR TM_EXCLUSIONS_STATUS_JOBS TM_EXCLUSIONS_DEBUG_FIFO

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

ROOT="${SCRIPT_DIR}"
TM_EXCLUSIONS="${ROOT}/tm_exclusions.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

B_HOME="$WORK/home"
B_BIN="$WORK/bin"
mkdir -p "$B_HOME" "$B_BIN"

# tmutil stub: "…/excluded…" reads as excluded, "…/broken…" fails, everything
# else reads as included. It records calls and the observed concurrency.
cat > "$B_BIN/tmutil" <<'STUB'
#!/bin/sh
if [ "$1" != isexcluded ]; then exit 0; fi
p="$2"
printf '%s\n' "$p" >> "$TM_CALLS"
: > "$TM_RUN_DIR/$$"
running=0
for f in "$TM_RUN_DIR"/*; do
    [ -e "$f" ] && running=$((running + 1))
done
printf '%s\n' "$running" >> "$TM_CONCURRENCY"
sleep 0.25
rm -f "$TM_RUN_DIR/$$"
case "$p" in
    */broken*) exit 1 ;;
    */excluded*) printf '[Excluded] %s\n' "$p" ;;
    *) printf '[Included] %s\n' "$p" ;;
esac
exit 0
STUB
chmod +x "$B_BIN/tmutil"

PATHS=""
i=1
while [ "$i" -le 6 ]; do
    mkdir -p "$B_HOME/p$i"
    PATHS="${PATHS}path|$B_HOME/p$i|prefetch test"$'\n'
    i=$((i + 1))
done
mkdir -p "$B_HOME/excluded"
PATHS="${PATHS}path|$B_HOME/excluded|already excluded"$'\n'
CONF="$WORK/status.conf"
printf '%s' "$PATHS" > "$CONF"

run_case() {
    local label="$1" jobs="$2" conf="$3"
    rm -rf "$WORK/tm_run" "$WORK/tm.calls" "$WORK/tm.concurrency"
    mkdir -p "$WORK/tm_run"
    local out="$WORK/out-$label" rc=0
    env HOME="$B_HOME" PATH="${TEST_SHIM_DIR}:$B_BIN:/usr/bin:/bin" \
        TM_EXCLUSIONS_DEFAULT_CONF="$conf" TM_EXCLUSIONS_REPORT="$WORK/report-$label.txt" \
        TM_EXCLUSIONS_STATUS_JOBS="$jobs" \
        TM_CALLS="$WORK/tm.calls" TM_RUN_DIR="$WORK/tm_run" TM_CONCURRENCY="$WORK/tm.concurrency" \
        bash "$TM_EXCLUSIONS" --dry-run > "$out" 2>&1 || rc=$?
    CASE_RC="$rc"
}

max_concurrency() {
    local f="$WORK/tm.concurrency"
    [[ -s "$f" ]] || { printf '0'; return 0; }
    sort -n "$f" | tail -1
}

tm_calls() {
    [[ -f "$WORK/tm.calls" ]] || { printf '0'; return 0; }
    wc -l < "$WORK/tm.calls" | tr -d ' '
}

echo "parallel Time Machine status prefetch"
echo "========================================"

echo ""
echo "--- Default: statuses read concurrently, decisions honoured ---"
run_case parallel 4 "$CONF"
assert_eq 0 "$CASE_RC" "the run still exits 0"
assert_eq 7 "$(tm_calls)" "each path is checked exactly once (7 paths)"
assert_true "an already excluded path is reported as such" \
    grep -q 'already excluded\|déjà exclu' "$WORK/report-parallel.txt"
assert_true "an included path is still reported as needing the exclusion" \
    grep -q 'WOULD ' "$WORK/report-parallel.txt"
if [[ "$(max_concurrency)" -ge 2 ]]; then
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "%b  PASS%b tmutil runs concurrently (max %s at once)\n" "$GREEN" "$NC" "$(max_concurrency)"
else
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf "%b  FAIL%b tmutil runs concurrently (max %s at once)\n" "$RED" "$NC" "$(max_concurrency)"
fi

echo ""
echo "--- TM_EXCLUSIONS_STATUS_JOBS=1: sequential ---"
run_case sequential 1 "$CONF"
assert_eq 0 "$CASE_RC" "the sequential run still exits 0"
assert_eq 7 "$(tm_calls)" "each path is still checked exactly once"
assert_eq 1 "$(max_concurrency)" "one tmutil at a time with jobs=1"

echo ""
echo "--- Unreadable status: reported as an error, not as 'included' ---"
BROKEN_CONF="$WORK/broken.conf"
mkdir -p "$B_HOME/broken"
printf 'path|%s/broken|broken status\n' "$B_HOME" > "$BROKEN_CONF"
run_case broken 4 "$BROKEN_CONF"
assert_true "an unreadable status fails the run (errors reported)" test "$CASE_RC" -ne 0
assert_true "the failure is named in the report" grep -q 'broken' "$WORK/report-broken.txt"
assert_eq 0 "$(grep -c 'WOULD ' "$WORK/report-broken.txt" || true)" \
    "an unreadable status never becomes 'would exclude'"

echo ""
echo "--- tm_is_excluded reads the cache byte for byte ---"
write_functions_file "$WORK/functions.sh"
CACHE_FILE="$WORK/cache.tsv"
printf '/tmp/fooa\t1\n/tmp/foo\\141\t2\n/tmp/foo\t1\t2\n/tmp/foo\t2\n/tmp/bar\t0\n/tmp/baz\t1\t0\n' > "$CACHE_FILE"
cache_rc() {
    bash -c '
        source "$1"
        STATUS_CACHE="$2"
        HAS_TMUTIL=0
        tm_is_excluded "$3" && echo 0 || echo $?
    ' _ "$WORK/functions.sh" "$CACHE_FILE" "$1"
}
assert_eq 2 "$(cache_rc '/tmp/foo\141')" "an awk escape in the name is not interpreted (unknown stays unknown)"
assert_eq 2 "$(cache_rc '/tmp/foo')" "a neighbour name holding a TAB never answers for /tmp/foo"
assert_eq 0 "$(cache_rc '/tmp/bar')" "a plain cached path still answers"
assert_eq 0 "$(cache_rc '/tmp/baz	1')" "a name with an embedded TAB matches its own line (status = last field)"
assert_eq 1 "$(cache_rc '/tmp/baz')" "its prefix alone is not a match (falls back: included)"
assert_eq 1 "$(cache_rc '/tmp/other')" "an uncached path falls back (no tmutil: included)"

test_summary
