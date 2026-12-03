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
rm -rf "$T2"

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
