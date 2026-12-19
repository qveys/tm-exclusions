#!/usr/bin/env bash
# test-shim.sh — create and verify the per-user `bash` shim dir for tests.
#
# Usage: TEST_BASH=/bin/bash [TEST_SHIM_DIR=...] bash scripts/test-shim.sh
#   Prints the verified shim directory on stdout. Exits non-zero, printing
#   nothing usable, when the directory cannot be made private to the current
#   user. Idempotent: an existing good directory is reused.
#
# Callers put the printed directory first in PATH so every `bash` the suites
# or their children start uses TEST_BASH. The directory is per-user (uid
# suffix) and mode 700; a pre-existing symlink, a foreign owner or a wrong
# mode is a hard refusal, so a planted `bash` in shared /tmp is never used.
#
# Bash 3.2+ compatible (macOS stock bash).

set -uo pipefail

fail() { printf 'test-shim.sh: %s\n' "$1" >&2; exit 1; }

TEST_BASH="${TEST_BASH:-/bin/bash}"
if [[ "$TEST_BASH" != */* ]]; then
    TEST_BASH="$(command -v bash)" || fail "no bash found on PATH"
fi
[[ -f "$TEST_BASH" && -x "$TEST_BASH" ]] || fail "TEST_BASH is not an executable file: $TEST_BASH"

dir="${TEST_SHIM_DIR:-${TMPDIR:-/tmp}/tm-exclusions-test-shim-$(id -u)}"
[[ -n "$dir" ]] || fail "empty shim directory"

# Refuse a planted symlink before mkdir -p would happily follow it. Fresh
# directories are created mode 700 via umask (never chmodded into shape: a
# pre-existing dir with the wrong mode is refused below, not repaired).
[[ ! -L "$dir" ]] || fail "refusing shim dir $dir: it is a symlink"
(umask 077 && mkdir -p "$dir") || fail "cannot create shim dir $dir"
[[ -d "$dir" && ! -L "$dir" ]] || fail "refusing shim dir $dir: not a real directory"
[[ -O "$dir" ]] || fail "refusing shim dir $dir: not owned by the current user"
case "$(uname -s)" in
    Darwin*) mode="$(stat -f '%Lp' "$dir")" ;;
    *) mode="$(stat -c '%a' "$dir")" ;;
esac
[[ "$mode" == "700" ]] || fail "refusing shim dir $dir: mode is $mode, want 700"

# Stage the link on the same filesystem so mv can replace it atomically.
staging="$(mktemp -d "$dir/.bash.XXXXXXXX")" || fail "cannot stage link in $dir"
trap 'rm -rf -- "$staging"' EXIT
ln -s -- "$TEST_BASH" "$staging/bash" || fail "cannot stage link for $dir/bash"
# Use the parent as the destination so mv replaces bash even if it is a
# symlink to a directory. The staged link's basename supplies the final name.
# macOS refuses the rename ("are identical") when the existing shim already
# resolves to the same file as the staged link, e.g. on every run after the
# first. A symbolic link that already runs TEST_BASH counts as replaced; any
# other failure (a hard link or regular file, another binary, a directory) is
# real.
if ! mv_err="$(mv -f -- "$staging/bash" "$dir/" 2>&1)"; then
    [[ -L "$dir/bash" && -x "$dir/bash" && "$dir/bash" -ef "$TEST_BASH" ]] \
        || fail "cannot replace $dir/bash${mv_err:+: $mv_err}"
fi
[[ -x "$dir/bash" ]] || fail "shim $dir/bash is not executable"

printf '%s\n' "$dir"
