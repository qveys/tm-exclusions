#!/usr/bin/env bash
# test_shim_security.sh — Tests for scripts/test-shim.sh (test `bash` shim setup)
#
# Run: bash tests/test_shim_security.sh

set -euo pipefail

SHIM_TEST_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "$source_dir" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${SHIM_TEST_DIR}/test_helpers.sh"

SHIM="${ROOT}/scripts/test-shim.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "test-shim.sh tests"
echo "========================================"

echo ""
echo "--- Refusals (isolated TMPDIR) ---"
# A world-writable pre-existing dir must be refused, not reused.
T1="$(mktemp -d)"
D1="$T1/tm-exclusions-test-shim-$(id -u)"
mkdir -p "$D1"
chmod 777 "$D1"
assert_exit_code 1 "mode 777 dir is refused" \
    env TMPDIR="$T1" TEST_SHIM_DIR="" "$TEST_BASH" "$SHIM"
# A symlink planted in its place must be refused, not followed.
rm -rf "$D1"
ln -s /tmp "$D1"
assert_exit_code 1 "symlink in place of the dir is refused" \
    env TMPDIR="$T1" TEST_SHIM_DIR="" "$TEST_BASH" "$SHIM"
rm -rf "$T1"

echo ""
echo "--- Happy path (isolated TMPDIR) ---"
T2="$(mktemp -d)"
D2="$T2/tm-exclusions-test-shim-$(id -u)"
out="$(env TMPDIR="$T2" TEST_SHIM_DIR="" "$TEST_BASH" "$SHIM")"
assert_eq "$D2" "$out" "clean setup prints the per-user dir"
assert_true "shim bash points at the pinned interpreter" \
    test "$(readlink "$D2/bash")" = "$TEST_BASH"
case "$(uname -s)" in
    Darwin*) mode="$(stat -f '%Lp' "$D2")" ;;
    *) mode="$(stat -c '%a' "$D2")" ;;
esac
assert_eq "700" "$mode" "shim dir is mode 700"
assert_exit_code 0 "shim bash runs" "$D2/bash" -c 'exit 0'
# Running it again over a good shim must succeed (macOS mv refuses a rename
# between two links to the same file with "are identical").
assert_exit_code 0 "a second setup reuses the existing shim" \
    env TEST_SHIM_DIR="$D2" "$TEST_BASH" "$SHIM"
assert_eq "$D2" "$(env TEST_SHIM_DIR="$D2" "$TEST_BASH" "$SHIM")" \
    "a repeated setup prints the same dir"
# A shim aimed at another interpreter is repointed, not accepted.
ln -sfn /bin/sh "$D2/bash"
assert_exit_code 0 "setup repoints a shim aimed at another interpreter" \
    env TEST_SHIM_DIR="$D2" "$TEST_BASH" "$SHIM"
assert_true "the repointed shim resolves to the pinned interpreter" \
    test "$D2/bash" -ef "$TEST_BASH"
# A hard link or regular file at the shim path is never kept as the shim, even
# when it is the pinned interpreter's own file. BSD mv (macOS) refuses the
# rename ("identical") and the script must fail; GNU mv replaces it with the
# expected symbolic link and the script succeeds. Either way no hard link may
# be left in place as an accepted shim.
cp "$TEST_BASH" "$T2/pinned-bash"
mkdir -m 700 "$T2/hard-shim"
ln "$T2/pinned-bash" "$T2/hard-shim/bash"
hard_rc=0
env TEST_SHIM_DIR="$T2/hard-shim" TEST_BASH="$T2/pinned-bash" "$TEST_BASH" "$SHIM" >/dev/null 2>&1 || hard_rc=$?
if [[ "$hard_rc" -eq 0 ]]; then
    assert_true "a hard link at the shim path is replaced by a symbolic link to the pinned interpreter" \
        test -L "$T2/hard-shim/bash" -a "$T2/hard-shim/bash" -ef "$T2/pinned-bash"
else
    assert_eq "1" "$hard_rc" "a hard link at the shim path is refused"
fi
# The pinned interpreter must be a regular executable file, not a directory
# (not even the shim path itself).
mkdir -m 700 "$T2/dir-shim" "$T2/dir-shim/bash"
assert_exit_code 1 "a directory as TEST_BASH is refused" \
    env TEST_SHIM_DIR="$T2/dir-shim" TEST_BASH="$T2/dir-shim/bash" "$TEST_BASH" "$SHIM"

mkdir "$T2/elsewhere"
rm "$D2/bash"
ln -s "$T2/elsewhere" "$D2/bash"
assert_exit_code 0 "setup replaces a bash symlink to a directory" \
    env TEST_SHIM_DIR="$D2" "$TEST_BASH" "$SHIM"
assert_eq "$TEST_BASH" "$(readlink "$D2/bash")" "replacement stays in the shim dir"
assert_true "directory symlink target was left empty" \
    test -z "$(ls -A "$T2/elsewhere")"
rm -rf "$T2"

echo ""
echo "--- Concurrent setup ---"
shared_shim="$WORK/shared-shim"
ln -s "$TEST_BASH" "$WORK/alternate-bash"
env TEST_SHIM_DIR="$shared_shim" "$TEST_BASH" "$SHIM" >/dev/null

refresh_shim() {
    local interpreter="$1" iteration
    for ((iteration = 0; iteration < 50; iteration++)); do
        env TEST_SHIM_DIR="$shared_shim" TEST_BASH="$interpreter" \
            "$TEST_BASH" "$SHIM" >/dev/null || return "$?"
    done
}

run_shim() {
    local iteration
    for ((iteration = 0; iteration < 200; iteration++)); do
        "$shared_shim/bash" -c 'exit 0' || return "$?"
    done
}

refresh_shim "$TEST_BASH" &
first_writer=$!
refresh_shim "$WORK/alternate-bash" &
second_writer=$!
shim_exit=0
run_shim || shim_exit=$?
assert_eq "0" "$shim_exit" "shim stays executable during concurrent setup"
assert_exit_code 0 "first concurrent setup loop succeeds" wait "$first_writer"
assert_exit_code 0 "second concurrent setup loop succeeds" wait "$second_writer"

echo ""
echo "--- Makefile export ---"
# Run a recipe under a goal that enables the test shim.
cat > "$WORK/export.mk" <<'EOF'
.PHONY: test-bash-export
test-bash-export:
	@test -n "$$TEST_BASH" && test "$$(readlink "$$TEST_SHIM_DIR/bash")" = "$$TEST_BASH"
EOF
assert_exit_code 0 "Make exports its selected interpreter to recipes" \
    env -u TEST_BASH -u MAKEFLAGS TEST_SHIM_DIR="$WORK/make-shim" \
    make -C "$ROOT" -f Makefile -f "$WORK/export.mk" check-conf test-bash-export

# A TEST_SHIM_DIR given on the make command line must go through the same
# verification: it must not bypass the abort (`override` in the Makefile).
mkdir -m 777 "$WORK/loose-shim"
chmod 777 "$WORK/loose-shim"
assert_exit_code 2 "make refuses an unsafe TEST_SHIM_DIR given on the command line" \
    env -u TEST_BASH -u MAKEFLAGS \
    make -C "$ROOT" check-conf TEST_SHIM_DIR="$WORK/loose-shim"

echo ""
echo "--- Shim precedence ---"
ln -s "$TEST_BASH" "$WORK/bash"
# shellcheck disable=SC2016 # expanded by the child bash
assert_exit_code 0 "helper moves an existing shim entry ahead of another bash" \
    env PATH="$WORK:$PATH" "$TEST_BASH" -c '
        source "$1"
        [[ "$(command -v bash)" = "$TEST_SHIM_DIR/bash" ]]
    ' _ "$SHIM_TEST_DIR/test_helpers.sh"

test_summary
