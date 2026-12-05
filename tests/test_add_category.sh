#!/usr/bin/env bash
# test_add_category.sh — Tests for scripts/add-category.sh (category scaffolding)
# Works on a throwaway copy of config/, locales/, scripts/ and the smoke test;
# never the real tree. `make` is a stub: the real make check is never run here.
#
# Run: bash tests/test_add_category.sh

# Config targets are literal "$HOME/..." strings, never meant to expand;
# helpers such as unchanged are only called indirectly through assert_true.
# shellcheck disable=SC2016,SC2088,SC2317,SC2329 # invoked indirectly via assert_true

set -euo pipefail

ADD_TEST_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${ADD_TEST_DIR}/test_helpers.sh"

ADD="${ROOT}/scripts/add-category.sh"
WORK="$(mktemp -d)"
# A second private dir outside TMPDIR (and outside /var/folders on macOS), for the
# "repository next to its work copy" case. Both are our own mktemp -d.
SIB="$(mktemp -d /tmp/add-category-test.XXXXXX)"
trap 'chmod -R u+rwx "$SIB" 2>/dev/null || true; rm -rf "$WORK" "$SIB"' EXIT
# The tool falls back to $HOME when the repository is under TMPDIR: keep that inside WORK.
export HOME="${WORK}/home"
mkdir -p "$HOME"
# Pin TMPDIR to the directory that holds the test repository, whatever the caller's
# environment (unset on Linux runners, /var/folders on macOS): the repository is then
# always "under TMPDIR" here, and the sibling case below uses a repo outside it.
export TMPDIR="$WORK"

echo "add-category.sh tests"
echo "========================================"

if [[ ! -f "$ADD" ]]; then
    echo "scripts/add-category.sh is missing" >&2
    exit 1
fi

REPO="${WORK}/repo"
CONF="${REPO}/config/default.conf"
SMOKE="${REPO}/tests/smoke.bats-like.sh"
STUB="${WORK}/stub"
MAKE_LOG="${WORK}/make.log"

# `make` stub: records its arguments, exits with $STUB_MAKE_RC (default 0).
mkdir -p "$STUB"
cat > "${STUB}/make" <<EOF
#!/bin/sh
echo "\$*" >> "${MAKE_LOG}"
exit "\${STUB_MAKE_RC:-0}"
EOF
chmod +x "${STUB}/make"

# Fresh copy of the pieces the tool reads or edits under $WORK/repo.
fresh_repo() {
    rm -rf "$REPO" "$MAKE_LOG"
    mkdir -p "${REPO}/tests"
    cp -R "${ROOT}/config" "${ROOT}/locales" "${ROOT}/scripts" "$REPO/"
    cp "${ROOT}/tests/smoke.bats-like.sh" "${REPO}/tests/"
}

# Run the tool on the copy with --skip-tests; sets RC and OUT. stdin is not a terminal.
run_add() {
    RC=0
    OUT="$(bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests "$@" 2>&1 </dev/null)" || RC=$?
}

# Same, but without --skip-tests and with the make stub first in PATH.
run_add_full() {
    RC=0
    OUT="$(PATH="${STUB}:$PATH" bash "${REPO}/scripts/add-category.sh" --root "$REPO" "$@" 2>&1 </dev/null)" || RC=$?
}

# Interactive run fed from $1 (stdin content), with the test tty hook.
run_add_stdin() {
    local input="$1"
    shift
    RC=0
    OUT="$(printf '%s' "$input" | ADD_CATEGORY_ASSUME_TTY=1 bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests "$@" 2>&1)" || RC=$?
}

snapshot() {
    rm -rf "${WORK}/before"
    mkdir -p "${WORK}/before"
    cp "$CONF" "${WORK}/before/default.conf"
    cp "$SMOKE" "${WORK}/before/smoke"
    cp -R "${REPO}/locales" "${WORK}/before/locales"
}
unchanged() {
    cmp -s "${WORK}/before/default.conf" "$CONF" &&
        cmp -s "${WORK}/before/smoke" "$SMOKE" &&
        diff -r "${WORK}/before/locales" "${REPO}/locales" >/dev/null
}
make_calls() { if [[ -f "$MAKE_LOG" ]]; then wc -l < "$MAKE_LOG" | tr -d ' '; else echo 0; fi; }
labels() { { grep -E '^#@' "$CONF" || true; } | sort -u | wc -l | tr -d ' '; }
expected_count() { sed -n 's/^EXPECTED_CATEGORY_COUNT=\([0-9][0-9]*\) .*/\1/p' "$SMOKE"; }
no_leftovers() {
    [[ ! -e "${REPO}/.add-category.lock" ]] &&
        [[ ! -e "${REPO}/.add-category.lock.guard" ]] &&
        [[ -z "$(find "$REPO" -name '*.new.*' 2>/dev/null)" ]] &&
        [[ -z "$(find "$WORK" -maxdepth 1 -name 'repo.add-category.*' 2>/dev/null)" ]] &&
        [[ -z "$(find "$HOME" -mindepth 1 -maxdepth 1 -name '.add-category.*' 2>/dev/null)" ]]
}
label_set() { { grep -E '^#@' "$CONF" || true; } | sort -u; }
# Mode and inode of a file, e.g. "-rwxr-xr-x 12345".
# shellcheck disable=SC2012
mode_inode() { printf '%s %s' "$(ls -l "$1" | cut -c1-10)" "$(ls -i "$1" | awk '{print $1}')"; }

echo ""
echo "--- Valid addition ---"
fresh_repo; snapshot
base_count="$(expected_count)"
run_add --name "Café Tools" \
    --add path '$HOME/.cafe/cache' 'Café cache' \
    --add pattern '.cafe-build' 'Café build output' \
    --add prune '$HOME/.cafe/vm' 'Café VM — handled elsewhere'
assert_eq 0 "$RC" "valid addition exits 0"
assert_eq 3 "$(grep -c '^#@Café Tools$' "$CONF")" "marker written in static, dynamic and prune sections"
assert_file_contains "$CONF" 'path|$HOME/.cafe/cache|Café cache' "path rule written"
assert_file_contains "$CONF" 'pattern|.cafe-build|Café build output' "pattern rule written"
assert_file_contains "$CONF" 'prune|$HOME/.cafe/vm|Café VM — handled elsewhere' "prune rule written"
assert_exit_code 0 "check-conf passes on the result" bash "${REPO}/scripts/check-conf.sh" "$CONF"
assert_exit_code 0 "check-i18n passes on the copy" bash "${REPO}/scripts/check-i18n.sh" "${REPO}/locales/en.sh" "${REPO}/locales/fr.sh"
assert_true "locales untouched" diff -r "${WORK}/before/locales" "${REPO}/locales"
assert_true "no lock or temp file left behind" no_leftovers
static_line="$(grep -n '^path|\$HOME/\.cafe/cache|' "$CONF" | cut -d: -f1)"
dyn_banner="$(grep -n '^# ── DYNAMIC SCAN PATTERNS' "$CONF" | cut -d: -f1)"
pat_line="$(grep -n '^pattern|\.cafe-build|' "$CONF" | cut -d: -f1)"
assert_true "path rule sits in the static section" test "$static_line" -lt "$dyn_banner"
assert_true "pattern rule sits in the dynamic section" test "$pat_line" -gt "$dyn_banner"

echo ""
echo "--- Category count stays green (point 1) ---"
assert_eq "$((base_count + 1))" "$(expected_count)" "EXPECTED_CATEGORY_COUNT bumped by one"
assert_eq "$(labels)" "$(expected_count)" "constant equals the distinct '#@' labels of the config"
assert_eq 1 "$(grep -c '^EXPECTED_CATEGORY_COUNT=[0-9]* # add-category: expected category count$' "$SMOKE")" "one marker line in the smoke test"
assert_file_contains "$SMOKE" '"${LABEL_COUNT}" -eq "${EXPECTED_CATEGORY_COUNT}"' "the smoke guard still compares the real label count"
assert_eq 1 "$(diff "${WORK}/before/smoke" "$SMOKE" | grep -c '^>')" "only the constant line changed in the smoke test"
assert_file_lacks_regex "${ROOT}/README.md" '[0-9]+ categories' "README quotes no category count"
assert_file_lacks_regex "${ROOT}/docs/ARCHITECTURE.md" '(Exactly|under) [0-9]+ (distinct|category)' "ARCHITECTURE quotes no category count"
# Two categories in a row: the constant keeps following.
run_add --name "Second" --add path '$HOME/.second/cache' 'Second cache'
assert_eq 0 "$RC" "second addition exits 0"
assert_eq "$((base_count + 2))" "$(expected_count)" "constant bumped again"
assert_eq "$(labels)" "$(expected_count)" "constant still equals the label count"

echo ""
echo "--- Validation runs on a copy before anything is replaced (point 1) ---"
fresh_repo; snapshot
run_add_full --name "Checked" --add path '$HOME/.checked/cache' 'Checked cache'
assert_eq 0 "$RC" "full run with a passing make exits 0"
assert_eq 1 "$(make_calls)" "make was invoked once"
assert_true "make check requested (lint + tests)" grep -Fq -- ' check' "$MAKE_LOG"
assert_true "make ran on a temporary copy, not on the real tree" not grep -Fq -- "-C ${REPO} " "$MAKE_LOG"
assert_file_contains "$CONF" '#@Checked' "files replaced after a passing make"
fresh_repo; snapshot
RC=0
OUT="$(STUB_MAKE_RC=1 PATH="${STUB}:$PATH" bash "${REPO}/scripts/add-category.sh" --root "$REPO" \
    --name "Failing" --add path '$HOME/.failing/cache' 'x' 2>&1 </dev/null)" || RC=$?
assert_eq 1 "$RC" "failing make gives exit 1"
assert_true "failing make: real files unchanged" unchanged
assert_true "failing make: no lock or temp file left" no_leftovers
fresh_repo
run_add_full --dry-run --name "Planned" --add path '$HOME/.planned/cache' 'x'
assert_eq 0 "$RC" "dry run exits 0"
assert_true "dry run does not run make" not test -e "$MAKE_LOG"
run_add --name "Quick" --add path '$HOME/.quick/cache' 'x'
assert_true "--skip-tests does not run make" not test -e "$MAKE_LOG"

echo ""
echo "--- Concurrent runs never lose an update (point 2) ---"
fresh_repo; snapshot
mkdir "${REPO}/.add-category.lock"
run_add --name "Locked" --add path '$HOME/.locked/cache' 'x'
assert_eq 1 "$RC" "held lock refused with exit 1"
assert_true "message names the lock" grep -Fq 'add-category.lock' <<<"$OUT"
assert_true "held lock: nothing modified" unchanged
assert_true "the other run's lock is left alone" test -d "${REPO}/.add-category.lock"
rmdir "${REPO}/.add-category.lock"
# One round of two simultaneous runs. Outputs are printed when an assertion fails.
concurrent_round() {
    local failed_before="$TESTS_FAILED" ra=0 rb=0 ok=0 present pa pb
    fresh_repo; base_count="$(expected_count)"
    label_set > "${WORK}/labels.before"
    bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests --name "Alpha" --add path '$HOME/.alpha/cache' 'a' >"${WORK}/a.out" 2>&1 </dev/null &
    pa=$!
    bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests --name "Beta" --add path '$HOME/.beta/cache' 'b' >"${WORK}/b.out" 2>&1 </dev/null &
    pb=$!
    wait "$pa" || ra=$?
    wait "$pb" || rb=$?
    [[ "$ra" -eq 0 ]] && ok=$((ok + 1))
    [[ "$rb" -eq 0 ]] && ok=$((ok + 1))
    label_set > "${WORK}/labels.after"
    present="$(comm -13 "${WORK}/labels.before" "${WORK}/labels.after" | wc -l | tr -d ' ')"
    assert_true "at least one concurrent run succeeded" test "$ok" -ge 1
    assert_true "a run that failed did so with exit 1" test "$ra" -le 1 -a "$rb" -le 1
    assert_eq "$ok" "$present" "categories added == successful runs (set before/after, no silent loss)"
    assert_eq "$((base_count + ok))" "$(expected_count)" "constant matches the number of categories added"
    assert_eq "$(labels)" "$(expected_count)" "constant equals the label count after concurrent runs"
    assert_true "no lock left after concurrent runs" no_leftovers
    if [[ "$TESTS_FAILED" -gt "$failed_before" ]]; then
        printf '    ra=%s rb=%s ok=%s present=%s\n--- run Alpha output ---\n' "$ra" "$rb" "$ok" "$present"
        cat "${WORK}/a.out"
        printf -- '--- run Beta output ---\n'
        cat "${WORK}/b.out"
        printf -- '--- labels added ---\n'
        comm -13 "${WORK}/labels.before" "${WORK}/labels.after"
    fi
}
for _round in 1 2 3 4 5; do concurrent_round; done

# Deterministic interleaving (no timing): an `awk` shim makes the run that has
# STUB_HOLD set stop in the middle of its work, after it took the lock and read the
# files, until $WORK/go exists.
mkdir -p "${WORK}/holdstub"
cat > "${WORK}/holdstub/awk" <<'STUBEOF'
#!/bin/sh
if [ -n "${B_STATIC+x}" ] && [ -n "${STUB_HOLD:-}" ]; then
    : > "$STUB_READY"
    n=0
    while [ ! -e "$STUB_GO" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
fi
exec /usr/bin/awk "$@"
STUBEOF
chmod +x "${WORK}/holdstub/awk"
wait_for_file() { # file: up to 30 s
    local n=0
    while [[ ! -e "$1" && "$n" -lt 300 ]]; do sleep 0.1; n=$((n + 1)); done
    [[ -e "$1" ]]
}
start_held_run() { # name: Alpha-style run stopped mid-work; sets HELD_PID
    rm -f "${WORK}/ready" "${WORK}/go"
    PATH="${WORK}/holdstub:$PATH" STUB_HOLD=1 STUB_READY="${WORK}/ready" STUB_GO="${WORK}/go" \
        bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests --name "$1" --add path "\$HOME/.${1}/cache" 'held' >"${WORK}/held.out" 2>&1 </dev/null &
    HELD_PID=$!
}

# (a) the lock refuses a second run while the first is mid-work.
fresh_repo; base_count="$(expected_count)"
start_held_run Held
assert_true "held run reached its mid-work point" wait_for_file "${WORK}/ready"
run_add --name "Other" --add path '$HOME/.other/cache' 'x'
assert_eq 1 "$RC" "second run while the first holds the lock: exit 1"
assert_true "second run names the lock" grep -Fq 'add-category.lock' <<<"$OUT"
: > "${WORK}/go"
held_rc=0
wait "$HELD_PID" || held_rc=$?
assert_eq 0 "$held_rc" "the held run completes after the second was refused"
assert_true "only the held run's category was added" test "$(grep -c '^#@Held$' "$CONF")" -eq 1
assert_eq "$((base_count + 1))" "$(expected_count)" "constant bumped once"
assert_true "no leftover after the held run" no_leftovers

# (b) even if the lock is lost (removed behind the first run's back), the first run
# refuses to overwrite the second run's update instead of losing it silently.
fresh_repo; base_count="$(expected_count)"
start_held_run Stale
assert_true "stale run reached its mid-work point" wait_for_file "${WORK}/ready"
rmdir "${REPO}/.add-category.lock"
run_add --name "Winner" --add path '$HOME/.winner/cache' 'x'
assert_eq 0 "$RC" "second run (lock lost by the first) completes"
: > "${WORK}/go"
held_rc=0
wait "$HELD_PID" || held_rc=$?
assert_eq 1 "$held_rc" "the stale run refuses to install over the other update (exit 1)"
assert_true "stale run says the files changed" grep -Fq 'changed while this run was working' "${WORK}/held.out"
assert_true "the other run's category is kept" test "$(grep -c '^#@Winner$' "$CONF")" -eq 1
assert_true "the stale run's category was not written" test "$(grep -c '^#@Stale$' "$CONF")" -eq 0
assert_eq "$((base_count + 1))" "$(expected_count)" "constant bumped once (by the winner)"
assert_eq "$(labels)" "$(expected_count)" "constant equals the label count"
assert_true "no leftover after the stale run" no_leftovers

# Lock must not depend on the host `mkdir` being exclusive: a `mkdir` shim that
# behaves like uutils coreutils (stat, then mkdir, EEXIST treated as success, with a
# pause in between to force the interleaving) is put first in PATH, and both runs are
# stopped mid-work. Exactly one run may reach that point.
mkdir -p "${WORK}/mkdirstub"
cat > "${WORK}/mkdirstub/mkdir" <<'STUBEOF'
#!/bin/sh
for last; do :; done
if [ ! -e "$last" ]; then
    sleep 0.3
    /bin/mkdir "$@" 2>/dev/null
    exit 0
fi
exec /bin/mkdir "$@"
STUBEOF
chmod +x "${WORK}/mkdirstub/mkdir"
start_race_run() { # name ready-file out-file -> sets RACE_PID
    PATH="${WORK}/mkdirstub:${WORK}/holdstub:$PATH" STUB_HOLD=1 STUB_READY="$2" STUB_GO="${WORK}/go" \
        bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests --name "$1" --add path "\$HOME/.$1/cache" 'race' >"$3" 2>&1 </dev/null &
    RACE_PID=$!
}
fresh_repo; base_count="$(expected_count)"
rm -f "${WORK}/readyA" "${WORK}/readyB" "${WORK}/go"
start_race_run RaceA "${WORK}/readyA" "${WORK}/raceA.out"; pidA=$RACE_PID
start_race_run RaceB "${WORK}/readyB" "${WORK}/raceB.out"; pidB=$RACE_PID
both_settled() { # a ready file exists, then give the other run time to reach it or exit
    local n=0
    while [[ ! -e "${WORK}/readyA" && ! -e "${WORK}/readyB" && "$n" -lt 300 ]]; do sleep 0.1; n=$((n + 1)); done
    n=0
    while [[ "$n" -lt 40 ]]; do
        if [[ -e "${WORK}/readyA" && -e "${WORK}/readyB" ]]; then return 0; fi
        if ! kill -0 "$pidA" 2>/dev/null || ! kill -0 "$pidB" 2>/dev/null; then return 0; fi
        sleep 0.1; n=$((n + 1))
    done
}
both_settled
ready_count=0
[[ -e "${WORK}/readyA" ]] && ready_count=$((ready_count + 1))
[[ -e "${WORK}/readyB" ]] && ready_count=$((ready_count + 1))
: > "${WORK}/go"
ra=0; rb=0
wait "$pidA" || ra=$?
wait "$pidB" || rb=$?
assert_eq 1 "$ready_count" "non-exclusive mkdir: only one of two concurrent runs gets the lock"
assert_true "non-exclusive mkdir: exactly one run exits 0 and the other 1" test "$((ra + rb))" -eq 1
assert_eq "$((base_count + 1))" "$(expected_count)" "non-exclusive mkdir: constant bumped once"
assert_eq "$(labels)" "$(expected_count)" "non-exclusive mkdir: constant equals the label count"
assert_true "non-exclusive mkdir: exactly one race category present" test "$(grep -c '^#@Race[AB]$' "$CONF")" -eq 1
assert_true "non-exclusive mkdir: no lock, guard or work dir left" no_leftovers
if [[ "$ready_count" -ne 1 ]]; then
    printf -- '--- RaceA output (exit %s) ---\n' "$ra"; cat "${WORK}/raceA.out"
    printf -- '--- RaceB output (exit %s) ---\n' "$rb"; cat "${WORK}/raceB.out"
fi

# A stale guard file blocks a run (exit 1) and is left alone.
fresh_repo; snapshot
: > "${REPO}/.add-category.lock.guard"
run_add --name "Guarded" --add path '$HOME/.guarded/cache' 'x'
assert_eq 1 "$RC" "stale guard file: run refused with exit 1"
assert_true "stale guard: message names the lock" grep -Fq 'add-category.lock' <<<"$OUT"
assert_true "stale guard: nothing modified" unchanged
assert_true "stale guard file is left alone" test -e "${REPO}/.add-category.lock.guard"
rm -f "${REPO}/.add-category.lock.guard"

# A `.snapshot` file or directory at the repository root does not get in the way.
fresh_repo
: > "${REPO}/.snapshot"
run_add --name "FileSnap" --add path '$HOME/.filesnap/cache' 'x'
assert_eq 0 "$RC" "a .snapshot file at the repo root: exit 0"
assert_file_contains "$CONF" '#@FileSnap' "a .snapshot file at the repo root: category written"
fresh_repo
mkdir -p "${REPO}/.snapshot"
echo keep > "${REPO}/.snapshot/default.conf"
run_add --dry-run --name "DirSnap" --add path '$HOME/.dirsnap/cache' 'x'
assert_eq 0 "$RC" "a .snapshot directory at the repo root: dry run exit 0"
run_add --name "DirSnap" --add path '$HOME/.dirsnap/cache' 'x'
assert_eq 0 "$RC" "a .snapshot directory at the repo root: exit 0"
assert_file_contains "$CONF" '#@DirSnap' "a .snapshot directory at the repo root: category written"
assert_eq keep "$(cat "${REPO}/.snapshot/default.conf")" "the repo's own .snapshot content is untouched"
assert_true "snapshot cases: no leftover" no_leftovers

echo ""
echo "--- Duplicates refused ---"
fresh_repo; snapshot
run_add --name "Python" --add path '$HOME/.brand-new' 'x'
assert_eq 1 "$RC" "existing category refused (exit 1)"
assert_true "existing category: nothing modified" unchanged
run_add --name "Fresh" --add path '$HOME/.npm/_cacache' 'dup'
assert_eq 1 "$RC" "existing active rule refused (exit 1)"
run_add --name "Fresh" --add path '$HOME/.bun' 'dup of an opt-in rule'
assert_eq 1 "$RC" "existing opt-in (commented) rule refused"
run_add --name "Fresh" --add path '$HOME/.a' 'x' --add path '$HOME/.a' 'y'
assert_eq 1 "$RC" "same rule given twice refused"
assert_true "duplicates: nothing modified" unchanged

echo ""
echo "--- ~ and trailing slash are normalized before comparing (point 3) ---"
run_add --name "Fresh" --add path '~/.npm/_cacache' 'dup written with ~'
assert_eq 1 "$RC" "~/x duplicate of an existing \$HOME/x rule refused"
run_add --name "Fresh" --add path '$HOME/.npm/_cacache/' 'dup with trailing slash'
assert_eq 1 "$RC" "trailing-slash duplicate refused"
run_add --name "Fresh" --add path '~/.npm/_cacache/' 'both'
assert_eq 1 "$RC" "~ and trailing slash together refused"
run_add --name "Fresh" --add path '~/.same' 'x' --add path '$HOME/.same/' 'y'
assert_eq 1 "$RC" "both spellings given in one call refused"
assert_true "normalization refusals: nothing modified" unchanged
run_add --name "Tilde" --add path '~/.tilde/cache/' 'tilde input' --add keep '~' 'home'
assert_eq 0 "$RC" "~ target accepted"
assert_file_contains "$CONF" 'path|$HOME/.tilde/cache|tilde input' "written in the catalog form \$HOME/x, no trailing slash"
assert_file_contains "$CONF" 'keep|$HOME|home' "bare ~ written as \$HOME"
assert_file_lacks_regex "$CONF" '^(path|keep|prune)\|~' "no ~ target written to the catalog"

echo ""
echo "--- Unrecognized structure fails loudly (point 4) ---"
fresh_repo
sed 's/^# ── DYNAMIC SCAN PATTERNS/## ── DYNAMIC SCAN PATTERNS/' "$CONF" > "${CONF}.t" && mv "${CONF}.t" "$CONF"
snapshot
run_add --name "Anchor" --add path '$HOME/.anchor/cache' 'x'
assert_eq 1 "$RC" "extra # before the dynamic banner: nonzero exit"
assert_true "message explains the structure problem" grep -Fq 'unrecognized structure' <<<"$OUT"
assert_true "extra #: nothing modified" unchanged
fresh_repo
grep -v '^# ── SCAN PRUNE ZONES' "$CONF" > "${CONF}.t" && mv "${CONF}.t" "$CONF"
snapshot
run_add --name "Anchor" --add pattern '.anchor' 'x'
assert_eq 1 "$RC" "missing prune banner: nonzero exit"
assert_true "missing banner: nothing modified" unchanged
fresh_repo
grep -v '^EXPECTED_CATEGORY_COUNT=' "$SMOKE" > "${SMOKE}.t" && mv "${SMOKE}.t" "$SMOKE"
snapshot
run_add --name "Anchor" --add path '$HOME/.anchor/cache' 'x'
assert_eq 1 "$RC" "missing smoke constant: nonzero exit"
assert_true "missing constant: nothing modified" unchanged
assert_true "structure failures leave no lock" no_leftovers

echo ""
echo "--- End of input and newlines (point 5) ---"
fresh_repo; snapshot
run_add_stdin $'Interactive\npath\n$HOME/.inter/cache\nInter cache\n\n'
assert_eq 0 "$RC" "interactive run with a complete answer exits 0"
assert_file_contains "$CONF" 'path|$HOME/.inter/cache|Inter cache' "interactive rule written"
fresh_repo; snapshot
run_add_stdin $'Eof One\npath\n$HOME/.eof/cache\nEof cache\n'
assert_eq 1 "$RC" "EOF at the type prompt after a full rule aborts with exit 1"
assert_true "EOF at the type prompt: nothing written" unchanged
run_add_stdin $'Eof Two\npath\n$HOME/.eof/cache\n'
assert_eq 1 "$RC" "EOF at the reason prompt aborts"
run_add_stdin ''
assert_eq 1 "$RC" "EOF at the name prompt aborts"
assert_true "EOF anywhere: nothing written" unchanged
run_add --name $'\nNewline' --add path '$HOME/.nl/cache' 'x'
assert_eq 1 "$RC" "newline around the name refused (not trimmed)"
run_add --name $'Name\n' --add path '$HOME/.nl/cache' 'x'
assert_eq 1 "$RC" "trailing newline in the name refused"
run_add --name "Nl" --add path $'$HOME/.nl\n/cache' 'x'
assert_eq 1 "$RC" "newline in a target refused"
assert_true "newlines: nothing modified" unchanged

echo ""
echo "--- Invalid fields refused, nothing written ---"
run_add --name "Bad" --add path 'a|b' 'x'
assert_eq 1 "$RC" "'|' in target refused"
run_add --name "Bad|Name" --add path '$HOME/.x' 'x'
assert_eq 1 "$RC" "'|' in category name refused"
run_add --name "Bad" --add path '$HOME/.x' 'two
lines'
assert_eq 1 "$RC" "newline in reason refused"
run_add --name "Bad" --add path '' 'x'
assert_eq 1 "$RC" "empty target refused"
run_add --name "Bad" --add path '$HOME/.x' ''
assert_eq 1 "$RC" "empty reason refused"
run_add --name "  " --add path '$HOME/.x' 'x'
assert_eq 1 "$RC" "blank category name refused"
run_add --name "Bad" --add bogus '$HOME/.x' 'x'
assert_eq 1 "$RC" "unknown type refused"
assert_true "invalid fields: nothing modified" unchanged
run_add --add path '$HOME/.x' 'x'
assert_eq 2 "$RC" "missing name (non-interactive) is a usage error"
run_add --name "Bad"
assert_eq 2 "$RC" "missing rules (non-interactive) is a usage error"
run_add --bogus
assert_eq 2 "$RC" "unknown flag is a usage error"
assert_true "usage errors: nothing modified" unchanged
HELP="$(bash "$ADD" --help | tr -s '[:space:]' ' ')"
assert_true "--help says category names are not localized" grep -Fq 'names are not localized' <<<"$HELP"

echo ""
echo "--- Dry run ---"
fresh_repo; snapshot
run_add --dry-run --name "Planned" --add path '$HOME/.planned/cache' 'Planned cache'
assert_eq 0 "$RC" "dry run exits 0"
assert_true "dry run prints the planned diff" grep -Fq '+path|$HOME/.planned/cache|Planned cache' <<<"$OUT"
assert_true "dry run writes nothing" unchanged
assert_true "dry run leaves no lock or temp file" no_leftovers

echo ""
echo "--- Failed validation restores state ---"
fresh_repo; snapshot
# A target using a variable other than $HOME passes the field checks but is
# rejected by check-conf.sh: the real files must stay untouched.
run_add --name "Rejected" --add path '$USER/.x' 'bad variable'
assert_eq 1 "$RC" "check-conf failure gives a nonzero exit"
assert_true "check-conf failure: files unchanged" unchanged
assert_true "check-conf failure leaves no lock or temp file" no_leftovers
# Broken locale parity is propagated and also leaves the config alone.
fresh_repo
printf '    MSG_ONLY_EN="x"\n' >> "${REPO}/locales/en.sh"
snapshot
run_add --name "Parity" --add path '$HOME/.parity' 'x'
assert_eq 1 "$RC" "locale parity failure gives a nonzero exit"
assert_true "parity failure: files unchanged" unchanged

echo ""
echo "--- Name with spaces and accents ---"
fresh_repo
run_add --name "  Données Édition  " --add path '$HOME/Library/Données Édition/cache' 'Cache — régénérable'
assert_eq 0 "$RC" "spaces and accents accepted"
assert_file_contains "$CONF" '#@Données Édition' "name trimmed and written verbatim"
assert_file_contains "$CONF" 'path|$HOME/Library/Données Édition/cache|Cache — régénérable' "accented rule written"

echo ""
echo "--- Install is all or nothing, modes preserved (review points 1, 2) ---"
# `cp` stub: the first copy whose destination is $STUB_CP_DEST writes garbage
# there, then fails (mode fail) or sends SIGTERM to the tool (mode term).
cat > "${STUB}/cp" <<'STUBEOF'
#!/bin/sh
for last; do :; done
if [ -n "${STUB_CP_TERM_RESTORE:-}" ] && [ "$last" = "$STUB_CP_CONF" ] && [ "$1" = -p ] && [ ! -e "$STUB_CP_MARK2" ]; then
    : > "$STUB_CP_MARK2"
    kill -TERM "$PPID"
fi
if [ -n "${STUB_CP_DEST:-}" ] && [ "$last" = "$STUB_CP_DEST" ] && [ ! -e "$STUB_CP_MARK" ]; then
    : > "$STUB_CP_MARK"
    echo garbage > "$last"
    if [ "${STUB_CP_MODE:-fail}" = term ]; then kill -TERM "$PPID"; exit 0; fi
    exit 1
fi
exec /bin/cp "$@"
STUBEOF
chmod +x "${STUB}/cp"
run_add_cp_stub() { # mode, extra args...
    local mode="$1"
    shift
    RC=0
    rm -f "${WORK}/cp.mark"
    rm -f "${WORK}/cp.mark2"
    OUT="$(PATH="${STUB}:$PATH" STUB_CP_DEST="$SMOKE" STUB_CP_MARK="${WORK}/cp.mark" STUB_CP_MODE="$mode" \
        STUB_CP_CONF="$CONF" STUB_CP_MARK2="${WORK}/cp.mark2" STUB_CP_TERM_RESTORE="${STUB_RESTORE_TERM:-}" \
        bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests "$@" 2>&1 </dev/null)" || RC=$?
}
fresh_repo; snapshot
run_add_cp_stub fail --name "Half" --add path '$HOME/.half/cache' 'x'
assert_eq 1 "$RC" "failing second install exits 1"
assert_true "second install failed: config AND smoke test identical to the original" unchanged
assert_true "second install failed: no leftover (lock, .new, work dir)" no_leftovers
fresh_repo; snapshot
run_add_cp_stub term --name "Killed" --add path '$HOME/.killed/cache' 'x'
assert_eq 143 "$RC" "SIGTERM during the install exits 143"
assert_true "SIGTERM during the install: files identical to the original" unchanged
assert_true "SIGTERM during the install: no leftover" no_leftovers
fresh_repo; snapshot
RC=0
STUB_RESTORE_TERM=1 run_add_cp_stub fail --name "Twice" --add path '$HOME/.twice/cache' 'x'
assert_eq 1 "$RC" "install failure followed by a SIGTERM during the restore still exits 1"
assert_true "second signal during the restore: both files back to the original" unchanged
assert_true "second signal during the restore: no leftover" no_leftovers
fresh_repo
chmod 755 "$SMOKE"; chmod 640 "$CONF"
modes_before="$(mode_inode "$CONF") $(mode_inode "$SMOKE")"
run_add --name "Modes" --add path '$HOME/.modes/cache' 'x'
assert_eq 0 "$RC" "addition on files with distinct modes exits 0"
assert_eq "$modes_before" "$(mode_inode "$CONF") $(mode_inode "$SMOKE")" "mode and inode of default.conf and smoke test preserved"
assert_true "smoke test is still executable" test -x "$SMOKE"

echo ""
echo "--- Working copy location (review points 2, 3) ---"
# Repository under TMPDIR (the default in this test): work copy goes under $HOME.
fresh_repo
RC=0
OUT="$(PATH="${STUB}:$PATH" bash "${REPO}/scripts/add-category.sh" --root "$REPO" \
    --name "UnderTmp" --add path '$HOME/.undertmp/cache' 'x' 2>&1 </dev/null)" || RC=$?
assert_eq 0 "$RC" "repository under TMPDIR: exit 0"
assert_eq 1 "$(make_calls)" "make ran once"
assert_true "repository under TMPDIR: make ran under \$HOME, not next to the repo" grep -Fq -- "-C ${HOME}/.add-category." "$MAKE_LOG"
assert_true "repository under TMPDIR: work dir cleaned up" no_leftovers
# Repository outside TMPDIR: work copy is its sibling.
rm -rf "${SIB}/sib"
mkdir -p "${SIB}/sib/tests"
cp -R "${ROOT}/config" "${ROOT}/locales" "${ROOT}/scripts" "${SIB}/sib/"
cp "${ROOT}/tests/smoke.bats-like.sh" "${SIB}/sib/tests/"
rm -f "$MAKE_LOG"
RC=0
OUT="$(TMPDIR="${WORK}" PATH="${STUB}:$PATH" bash "${SIB}/sib/scripts/add-category.sh" --root "${SIB}/sib" \
    --name "Sibling" --add path '$HOME/.sibling/cache' 'x' 2>&1 </dev/null)" || RC=$?
assert_eq 0 "$RC" "repository outside TMPDIR: exit 0"
assert_true "repository outside TMPDIR: make ran in a sibling of the root" grep -Fq -- "-C ${SIB}/sib.add-category." "$MAKE_LOG"
assert_true "sibling work dir cleaned up" test -z "$(find "$SIB" -maxdepth 1 -name 'sib.add-category.*')"
if [[ "$(id -u)" -ne 0 ]]; then
    mkdir -p "${SIB}/ro"
    mv "${SIB}/sib" "${SIB}/ro/repo"
    chmod 555 "${SIB}/ro"
    rm -f "$MAKE_LOG"
    RC=0
    OUT="$(TMPDIR="${WORK}" PATH="${STUB}:$PATH" bash "${SIB}/ro/repo/scripts/add-category.sh" --root "${SIB}/ro/repo" \
        --name "Fallback" --add path '$HOME/.fallback/cache' 'x' 2>&1 </dev/null)" || RC=$?
    chmod 755 "${SIB}/ro"
    assert_eq 0 "$RC" "unwritable parent: exit 0"
    assert_true "unwritable parent: falls back to a work dir under \$HOME" grep -Fq -- "-C ${HOME}/.add-category." "$MAKE_LOG"
fi

echo ""
echo "--- Symbolic links are refused (review point 4) ---"
fresh_repo
mv "$CONF" "${WORK}/real-default.conf"
ln -s "${WORK}/real-default.conf" "$CONF"
cp "${WORK}/real-default.conf" "${WORK}/real-default.before"
RC=0
OUT="$(bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests --name "Link" --add path '$HOME/.link/cache' 'x' 2>&1 </dev/null)" || RC=$?
assert_eq 1 "$RC" "config is a symbolic link: exit 1"
assert_true "message mentions symbolic links" grep -Fq 'symbolic link' <<<"$OUT"
assert_true "the link target is untouched" cmp -s "${WORK}/real-default.conf" "${WORK}/real-default.before"
assert_true "the link itself is still a link" test -L "$CONF"
fresh_repo
mv "$SMOKE" "${WORK}/real-smoke.sh"
ln -s "${WORK}/real-smoke.sh" "$SMOKE"
cp "${WORK}/real-smoke.sh" "${WORK}/real-smoke.before"
RC=0
OUT="$(bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests --name "Link" --add path '$HOME/.link/cache' 'x' 2>&1 </dev/null)" || RC=$?
assert_eq 1 "$RC" "smoke test is a symbolic link: exit 1"
assert_true "smoke link target untouched" cmp -s "${WORK}/real-smoke.sh" "${WORK}/real-smoke.before"
assert_true "symlink refusals leave no lock or work dir" no_leftovers

echo ""
echo "--- Duplicates compare normalized forms on both sides (review point 5) ---"
fresh_repo
printf 'path|$HOME/.ex1/|existing with trailing slash\npath|~/.ex2|existing with tilde\n' >> "$CONF"
snapshot
run_add --name "Norm" --add path '~/.ex1' 'new with tilde'
assert_eq 1 "$RC" "existing \$HOME/x/ vs new ~/x refused"
run_add --name "Norm" --add path '$HOME/.ex2/' 'new with trailing slash'
assert_eq 1 "$RC" "existing ~/x vs new \$HOME/x/ refused"
assert_true "normalized duplicates: nothing modified" unchanged

echo ""
echo "--- End of input at any prompt aborts (review point 6) ---"
fresh_repo; snapshot
run_add_stdin 'NoNewline' --add path '$HOME/.eof/cache' 'x'
assert_eq 1 "$RC" "name without newline then EOF (--add given): exit 1"
assert_true "partial name + EOF: nothing written" unchanged
run_add_stdin 'Name\n'
assert_eq 1 "$RC" "literal partial input then EOF at the name prompt: exit 1"
run_add_stdin $'Named\npath\n$HOME/.eof/cache\npartial reason'
assert_eq 1 "$RC" "partial reason then EOF: exit 1"
run_add_stdin $'Named\npath\n$HOME/.eof/cache\nreason\npat'
assert_eq 1 "$RC" "partial type then EOF: exit 1"
assert_true "partial input anywhere: nothing written" unchanged

echo ""
echo "--- Added lines are verified (review point 7) ---"
printf 'one\ntwo\n' > "${WORK}/verify.txt"
assert_exit_code 0 "verify_added_lines: all lines present" \
    bash -c 'source "$1"; shift; verify_added_lines "$@"' _ "$ADD" "${WORK}/verify.txt" one two
assert_exit_code 1 "verify_added_lines: one missing line fails" \
    bash -c 'source "$1"; shift; verify_added_lines "$@"' _ "$ADD" "${WORK}/verify.txt" one three
assert_exit_code 1 "verify_added_lines: a substring is not a line" \
    bash -c 'source "$1"; shift; verify_added_lines "$@"' _ "$ADD" "${WORK}/verify.txt" on
# Fault injection lives here, not in the tool: an `awk` shim (first in PATH) drops
# one line from the output of the generation pass (the one run with B_STATIC set).
mkdir -p "${WORK}/dropstub"
cat > "${WORK}/dropstub/awk" <<'STUBEOF'
#!/bin/sh
if [ -n "${B_STATIC+x}" ] && [ -n "${STUB_DROP:-}" ]; then
    /usr/bin/awk "$@" | grep -vFx -- "$STUB_DROP"
    exit 0
fi
exec /usr/bin/awk "$@"
STUBEOF
chmod +x "${WORK}/dropstub/awk"
assert_eq 0 "$(grep -c 'TEST_DROP' "$ADD")" "no fault-injection hook in the production script"
fresh_repo; snapshot
RC=0
OUT="$(PATH="${WORK}/dropstub:$PATH" STUB_DROP='path|$HOME/.lost/cache|x' bash "${REPO}/scripts/add-category.sh" --root "$REPO" --skip-tests \
    --name "Lost" --add path '$HOME/.lost/cache' 'x' 2>&1 </dev/null)" || RC=$?
assert_eq 1 "$RC" "a rule lost during generation: exit 1"
assert_true "lost rule: message says a line is missing" grep -Fq 'line is missing' <<<"$OUT"
assert_true "lost rule: no file modified" unchanged
assert_true "lost rule: no leftover" no_leftovers

if [[ "$TESTS_RUN" -eq 0 ]]; then
    echo "no assertion ran" >&2
    exit 1
fi
test_summary
