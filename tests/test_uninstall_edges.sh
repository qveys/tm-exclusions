#!/usr/bin/env bash
# test_uninstall_edges.sh — regression tests for GitHub issue #158 (uninstall).
#   a. A symlink outside $HOME whose target inherits an exclusion from its
#      parent: the parent check follows the link target, so no useless sudo
#      is requested and the result is REMOVE, not BLOCKED.
#   b. After `sudo tmutil removeexclusion -p` the status is re-read: a removal
#      that leaves a direct exclusion reports ERROR.
#   c. An unreadable parent (status unknown) never triggers the privileged
#      fallback: no wrong privilege block.
#   d. A fixed-path exclusion on a child of an excluded parent needs two
#      `--uninstall` runs (documented in docs/ARCHITECTURE.md): the first run
#      reports REMOVE for the child once its own attribute is dropped, but the
#      fixed-path entry only clears on the second run.
# Every scenario uses a throwaway HOME, stub tmutil/sudo binaries that only
# record their calls, and never touches the real Time Machine state.
set -euo pipefail

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

# `-w` is always true for root, so root keeps the privileged route for every
# path outside $HOME and the user-writable cases below do not apply.
if [[ "${EUID}" -eq 0 ]]; then
    test_skip root "uninstall edge cases need user-writable routing outside \$HOME"
    exit 0
fi

echo "uninstall edge case tests"
echo "========================================"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
WORK="$(CDPATH='' cd -P "$WORK" && pwd)"

export TM_EXCLUSIONS_SKIP_DU=1 TM_EXCLUSIONS_SKIP_INVENTORY=1
UE_HOME="$WORK/home"
UE_BIN="$WORK/bin"
UE_STATE="$WORK/state"
UE_OUT="$WORK/outside"
mkdir -p "$UE_HOME/.config/tm_exclusions" "$UE_BIN" "$UE_STATE" \
    "$UE_OUT/tree/child" "$UE_OUT/legacy" "$UE_OUT/stuck" "$UE_OUT/nc/child" \
    "$UE_OUT/t2/child"
: > "$UE_HOME/.config/tm_exclusions/custom.conf"
: > "$UE_STATE/attr"; : > "$UE_STATE/fixed"
: > "$UE_STATE/calls"; : > "$UE_STATE/unknown"

# Symlink-aware isexcluded (like the real tmutil, which follows links), with
# failure injections: paths in $UE_STATE/unknown return an error (status
# unknown), and UE_STUCK=1 makes `removeexclusion -p` succeed without removing
# anything. UE_UNKNOWN_AFTER_SUDO=1 makes the status of the path unreadable
# after the privileged call. The -p calls fail unless the sudo stub sets UE_ROOT.
cat > "$UE_BIN/tmutil" <<'STUB'
#!/bin/sh
printf '%s%s\n' "${UE_ROOT:+sudo }" "$*" >> "$UE_STATE/calls"
resolve() {
    # Let the filesystem resolve directory links, including targets ending in /.
    if [ -d "$1" ]; then
        CDPATH='' cd -P "$1" && pwd
        return $?
    fi
    p="$1"; n=0
    while [ -L "$p" ] && [ "$n" -lt 40 ]; do
        n=$((n + 1)); t="$(readlink "$p")" || break
        case "$t" in /*) p="$t" ;; *) p="$(dirname "$p")/$t" ;; esac
    done
    printf '%s' "$p"
}
drop() { grep -vxF -- "$2" "$1" > "$1.tmp"; mv "$1.tmp" "$1"; }
case "$1" in
    isexcluded)
        state='[Included]'
        p="$(resolve "$2")"
        while :; do
            if grep -qxF -- "$p" "$UE_STATE/unknown" 2>/dev/null; then
                printf 'tmutil: cannot check %s\n' "$2"
                exit 1
            fi
            if grep -qxF -- "$p" "$UE_STATE/attr" 2>/dev/null \
                || grep -qxF -- "$p" "$UE_STATE/fixed" 2>/dev/null; then
                state='[Excluded]'
                break
            fi
            [ "$p" != / ] || break
            p="$(dirname "$p")"
        done
        printf '%s %s\n' "$state" "$2" ;;
    removeexclusion)
        if [ "$2" = -p ]; then
            [ "${UE_ROOT:-0}" = 1 ] || exit 1
            [ "${UE_STUCK:-0}" = 1 ] || drop "$UE_STATE/fixed" "$3"
            if [ "${UE_UNKNOWN_AFTER_SUDO:-0}" = 1 ]; then
                printf '%s\n' "$3" >> "$UE_STATE/unknown"
            fi
        else
            drop "$UE_STATE/attr" "$2"
        fi ;;
esac
exit 0
STUB
# UE_SUDO=1: passwordless sudo is available. Default: sudo needs a password.
cat > "$UE_BIN/sudo" <<'STUB'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$UE_STATE/sudo-calls"
[ "${UE_SUDO:-0}" = 1 ] || exit 1
case "$1" in
    -n|-v) exit 0 ;;
    tmutil) shift; UE_ROOT=1 exec tmutil "$@" ;;
    *) exit 1 ;;
esac
STUB
cat > "$UE_BIN/xattr" <<'STUB'
#!/bin/sh
[ -e "$1" ] || exit 1
if grep -qxF -- "$1" "$UE_STATE/attr"; then
    printf '%s\n' com.apple.metadata:com_apple_backup_excludeItem
fi
STUB
chmod +x "$UE_BIN/"*
export UE_STATE UE_SUDO UE_STUCK UE_ROOT
UE_SUDO=0; UE_STUCK=0; UE_ROOT=""
UE_ENV=(env HOME="$UE_HOME" PATH="$UE_BIN:$PATH" UE_STATE="$UE_STATE"
    TM_EXCLUSIONS_DEFAULT_CONF="$UE_HOME/rules"
    TM_EXCLUSIONS_REPORT="$UE_HOME/report" TM_EXCLUSIONS_SKIP_DU=1
    TM_EXCLUSIONS_SKIP_INVENTORY=1)
ue_run() {
    UE_RC=0
    : > "$UE_STATE/calls"; rm -f "$UE_STATE/sudo-calls"
    "${UE_ENV[@]}" bash "$TM_EXCLUSIONS" --lang en "$@" < /dev/null \
        > "$UE_HOME/out" 2> "$UE_HOME/err" || UE_RC=$?
}

# ---------------------------------------------------------------------------
# a. Symlink inheriting through its target's parent (issue #158 a)
# ---------------------------------------------------------------------------
printf '%s\n' "$UE_OUT/tree" > "$UE_STATE/attr"
: > "$UE_STATE/fixed"; : > "$UE_STATE/unknown"
ln -sfn "$UE_OUT/tree/child" "$UE_OUT/link"
printf 'path|%s|symlink to an inherited child\n' "$UE_OUT/link" > "$UE_HOME/rules"
ue_run --uninstall
assert_eq 0 "$UE_RC" "uninstall of a symlink inheriting through its target exits 0"
assert_file_contains "$UE_HOME/report" "REMOVE $UE_OUT/link" \
    "inherited symlink exclusion is removed, not privilege-blocked"
assert_file_contains "$UE_HOME/report" 'Blocked (privileges): 0' \
    "inherited symlink exclusion leaves the Blocked count at 0"
assert_true "inherited symlink exclusion never invokes sudo" \
    not test -e "$UE_STATE/sudo-calls"
assert_file_lacks_regex "$UE_STATE/calls" 'sudo' \
    "inherited symlink exclusion never reaches the privileged tmutil route"

ln -s "$UE_OUT/tree/child" "$UE_OUT/alias"
ln -s 'alias///' "$UE_OUT/slash-link"
printf 'path|%s|symlink with trailing slashes in its target\n' "$UE_OUT/slash-link" > "$UE_HOME/rules"
ue_run --uninstall
assert_eq 0 "$UE_RC" "uninstall follows a symlink target ending in slashes"
assert_file_contains "$UE_HOME/report" "REMOVE $UE_OUT/slash-link" \
    "a trailing slash does not hide the target's inherited exclusion"
assert_true "a trailing slash on an inherited symlink target never triggers sudo" \
    not test -e "$UE_STATE/sudo-calls"

# ---------------------------------------------------------------------------
# b. Privileged removal that leaves the path excluded (issue #158 b)
# ---------------------------------------------------------------------------
printf 'path|%s|stuck fixed-path exclusion\n' "$UE_OUT/stuck" > "$UE_HOME/rules"
printf '%s\n' "$UE_OUT/stuck" > "$UE_STATE/fixed"
: > "$UE_STATE/attr"
UE_SUDO=1 UE_STUCK=1 ue_run --uninstall
UE_SUDO=0; UE_STUCK=0
assert_eq 1 "$UE_RC" "a privileged removal that leaves the path excluded exits 1"
assert_file_contains "$UE_HOME/report" "Error removing exclusion: $UE_OUT/stuck" \
    "a removal that leaves the path excluded reports ERROR, never REMOVE"
assert_file_lacks_regex "$UE_HOME/report" "^REMOVE $UE_OUT/stuck" \
    "no REMOVE line is written for a path that is still excluded"
assert_true "the stuck fixed-path exclusion is still there" \
    grep -qxF -- "$UE_OUT/stuck" "$UE_STATE/fixed"
# Sanity: a privileged removal that really clears the path still reports REMOVE.
UE_SUDO=1 UE_STUCK=0 ue_run --uninstall
UE_SUDO=0; UE_STUCK=0
assert_eq 0 "$UE_RC" "a privileged removal that clears the path exits 0"
assert_file_contains "$UE_HOME/report" "REMOVE $UE_OUT/stuck" \
    "a cleared fixed-path exclusion is still reported as REMOVE"
assert_true "the cleared fixed-path exclusion is gone" \
    not test -s "$UE_STATE/fixed"
# Privileged route re-read: a plain attribute `sudo -p` does not clear, so a
# read-only path carrying only the attribute reports ERROR, not REMOVE.
chmod 555 "$UE_OUT/legacy"
printf '%s\n' "$UE_OUT/legacy" > "$UE_STATE/attr"
: > "$UE_STATE/fixed"
printf 'path|%s|read-only attribute exclusion\n' "$UE_OUT/legacy" > "$UE_HOME/rules"
UE_SUDO=1 UE_STUCK=0 ue_run --uninstall
UE_SUDO=0; UE_STUCK=0
chmod 755 "$UE_OUT/legacy"
assert_eq 1 "$UE_RC" "a privileged removal leaving an attribute exits 1"
assert_file_contains "$UE_HOME/report" "Error removing exclusion: $UE_OUT/legacy" \
    "a read-only path still excluded after sudo -p reports ERROR, not REMOVE"

# ---------------------------------------------------------------------------
# c. Unreadable parent never privilege-blocks (issue #158 c)
# ---------------------------------------------------------------------------
: > "$UE_STATE/attr"
printf '%s\n' "$UE_OUT/nc/child" > "$UE_STATE/fixed"
printf '%s\n' "$UE_OUT/nc" > "$UE_STATE/unknown"
printf 'path|%s|child under an unreadable parent\n' "$UE_OUT/nc/child" > "$UE_HOME/rules"
ue_run --uninstall
assert_eq 0 "$UE_RC" "uninstall below an unreadable parent exits 0"
assert_file_contains "$UE_HOME/report" "REMOVE $UE_OUT/nc/child" \
    "an unknown parent status never produces a privilege block"
assert_file_contains "$UE_HOME/report" 'Blocked (privileges): 0' \
    "an unknown parent status leaves the Blocked count at 0"
assert_true "an unknown parent status never invokes sudo" \
    not test -e "$UE_STATE/sudo-calls"

# ---------------------------------------------------------------------------
# d. Fixed-path child under an excluded parent takes two runs (issue #158 d,
# documented in docs/ARCHITECTURE.md)
# ---------------------------------------------------------------------------
: > "$UE_STATE/unknown"
printf '%s\n' "$UE_OUT/t2" > "$UE_STATE/attr"
printf '%s\n' "$UE_OUT/t2/child" > "$UE_STATE/fixed"
printf 'path|%s|child fixed-path exclusion\npath|%s|excluded parent\n' \
    "$UE_OUT/t2/child" "$UE_OUT/t2" > "$UE_HOME/rules"
UE_SUDO=1 ue_run --uninstall
UE_SUDO=0
assert_eq 0 "$UE_RC" "first uninstall run with an excluded parent exits 0"
assert_file_contains "$UE_HOME/report" "REMOVE $UE_OUT/t2/child" \
    "first run removes the child once its own attribute is dropped"
assert_true "the child fixed-path exclusion survives the first run" \
    grep -qxF -- "$UE_OUT/t2/child" "$UE_STATE/fixed"
UE_SUDO=1 ue_run --uninstall
UE_SUDO=0
assert_eq 0 "$UE_RC" "second uninstall run exits 0"
assert_file_contains "$UE_HOME/report" "REMOVE $UE_OUT/t2/child" \
    "second run removes the child fixed-path exclusion"
assert_file_contains "$UE_STATE/calls" "sudo removeexclusion -p $UE_OUT/t2/child" \
    "second run clears the fixed-path exclusion with sudo tmutil removeexclusion -p"
assert_true "the child fixed-path exclusion is gone after the second run" \
    not test -s "$UE_STATE/fixed"

# A successful privileged removal can leave the child excluded by inheritance.
chmod 555 "$UE_OUT/t2/child"
printf '%s\n' "$UE_OUT/t2" > "$UE_STATE/attr"
printf '%s\n' "$UE_OUT/t2/child" > "$UE_STATE/fixed"
printf 'path|%s|read-only child with fixed-path exclusion\n' \
    "$UE_OUT/t2/child" > "$UE_HOME/rules"
UE_SUDO=1 ue_run --uninstall
chmod 755 "$UE_OUT/t2/child"
assert_eq 0 "$UE_RC" "privileged removal succeeds when only inheritance remains"
assert_file_contains "$UE_HOME/report" "REMOVE $UE_OUT/t2/child" \
    "report confirms removal of the read-only child's own exclusion"
assert_true "the read-only child's fixed-path exclusion is gone" \
    not test -s "$UE_STATE/fixed"
assert_true "the child's parent exclusion remains" \
    grep -qxF -- "$UE_OUT/t2" "$UE_STATE/attr"
chmod 555 "$UE_OUT/t2/child"
printf '%s\n' "$UE_OUT/t2/child" >> "$UE_STATE/attr"
UE_SUDO=1 ue_run --uninstall
chmod 755 "$UE_OUT/t2/child"
assert_eq 1 "$UE_RC" "privileged removal fails when the excluded child still has an attribute"
assert_file_contains "$UE_HOME/report" "Error removing exclusion: $UE_OUT/t2/child" \
    "an excluded parent cannot hide an attribute remaining on the child"

# The lexical parent cannot mask an exclusion on the symlink's target.
ln -s "$UE_OUT/legacy" "$UE_OUT/t2/alias"
ln -s alias "$UE_OUT/t2/link"
printf '%s\n' "$UE_OUT/legacy" > "$UE_STATE/fixed"
printf 'path|%s|symlink with an excluded lexical parent\n' \
    "$UE_OUT/t2/link" > "$UE_HOME/rules"
UE_SUDO=1 ue_run --uninstall
assert_eq 0 "$UE_RC" "uninstall succeeds for the directly excluded symlink target"
assert_file_contains "$UE_HOME/report" "REMOVE $UE_OUT/t2/link" \
    "report confirms removal through the symlink"
assert_true "the symlink chain's target fixed-path exclusion is gone" \
    not test -s "$UE_STATE/fixed"
assert_true "the link's lexical parent exclusion remains" \
    grep -qxF -- "$UE_OUT/t2" "$UE_STATE/attr"

# A successful command with an unreadable status is an error on either route.
printf 'path|%s|privileged removal with unreadable status\n' "$UE_OUT/stuck" > "$UE_HOME/rules"
for mode in 755 555; do
    chmod "$mode" "$UE_OUT/stuck"
    printf '%s\n' "$UE_OUT/stuck" > "$UE_STATE/fixed"
    : > "$UE_STATE/unknown"
    UE_SUDO=1 UE_STUCK=1 UE_UNKNOWN_AFTER_SUDO=1 ue_run --uninstall
    assert_eq 1 "$UE_RC" "unreadable status after sudo exits 1 (mode $mode)"
    assert_file_contains "$UE_HOME/report" "Error removing exclusion: $UE_OUT/stuck" \
        "unreadable status after sudo reports ERROR (mode $mode)"
    assert_file_lacks_regex "$UE_HOME/report" "^REMOVE $UE_OUT/stuck" \
        "unreadable status after sudo never reports REMOVE (mode $mode)"
done
chmod 755 "$UE_OUT/stuck"

test_summary
