#!/usr/bin/env bash
# test_version_display.sh — build info in the displayed version (#148).
# A git checkout or worktree of the script shows "X.Y.Z+N (sha[, dirty])" in
# --version and the report header; a copy without .git next to it (make
# install, Homebrew) and a PATH without git show the plain "X.Y.Z" with no
# stderr output. VERSION itself and `make version` stay plain.
# Everything runs in a mktemp -d tree; the temp repositories use their own
# identity and no signing, hooks or global config.
# Run: bash tests/test_version_display.sh
set -euo pipefail

export LANG=C
export LC_ALL=C
export TM_EXCLUSIONS_SKIP_INVENTORY=1
export TM_EXCLUSIONS_SKIP_DU=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

TEST_HOME="$(mktemp -d)"
trap 'rm -rf "${TEST_HOME}"' EXIT

EXPECTED_VERSION=$(sed -n 's/^readonly VERSION="\([^"]*\)"/\1/p' "$TM_EXCLUSIONS")
if [[ -z "$EXPECTED_VERSION" ]]; then
    echo "FAIL: could not extract VERSION from $TM_EXCLUSIONS" >&2
    exit 1
fi

# Copies the script, its locales and default rules into <dir> (the
# source-checkout layout).
copy_script() {
    mkdir -p "$1/config"
    cp "$TM_EXCLUSIONS" "$1/tm_exclusions.sh"
    cp -R "$SCRIPT_DIR/locales" "$1/locales"
    cp "$SCRIPT_DIR/config/default.conf" "$1/config/default.conf"
}

# Initialises <dir> as a repository with one commit of its content.
init_repo() {
    tgit -C "$1" init -q
    tgit -C "$1" add -A
    tgit -C "$1" commit -q -m initial
}

tgit() {
    env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
        git -c user.name=test -c user.email=test@example.invalid \
        -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null "$@"
}

# Runs --version; stdout to <out>, stderr to <out>.err.
version_run() {
    local out="$1" script="$2"
    shift 2
    env "$@" "$TEST_BASH" "$script" --version > "$out" 2> "$out.err"
}

HAVE_GIT=1
command -v git >/dev/null 2>&1 || HAVE_GIT=0

# ---- Non-git copy (make install / Homebrew layout) ----
echo ""
echo "--- Copy without .git ---"
PLAIN="$TEST_HOME/plain"
copy_script "$PLAIN"
assert_exit_code 0 "plain copy: --version exits 0" version_run "$TEST_HOME/plain.out" "$PLAIN/tm_exclusions.sh"
assert_eq "tm-exclusions $EXPECTED_VERSION" "$(cat "$TEST_HOME/plain.out")" "plain copy: --version prints the plain version"
assert_eq "" "$(cat "$TEST_HOME/plain.out.err")" "plain copy: no stderr output"

if [[ "$HAVE_GIT" -eq 0 ]]; then
    test_skip "git checkout cases" "git is not installed"
    test_summary
fi

# ---- Git checkout ----
echo ""
echo "--- Git checkout ---"
REPO="$TEST_HOME/repo"
copy_script "$REPO"
init_repo "$REPO"
tgit -C "$REPO" tag "v$EXPECTED_VERSION"
assert_exit_code 0 "tagged checkout: --version exits 0" version_run "$TEST_HOME/tag.out" "$REPO/tm_exclusions.sh"
TAG_SHA="$(tgit -C "$REPO" rev-parse --short=7 HEAD)"
assert_eq "tm-exclusions $EXPECTED_VERSION ($TAG_SHA)" "$(cat "$TEST_HOME/tag.out")" "tagged checkout: version and commit, no count"

echo "change" > "$REPO/extra.txt"
tgit -C "$REPO" add extra.txt
tgit -C "$REPO" commit -q -m one
# A later tag of another version must not reset the count from v<VERSION>.
tgit -C "$REPO" tag v99.0.0
echo "change" > "$REPO/extra2.txt"
tgit -C "$REPO" add extra2.txt
tgit -C "$REPO" commit -q -m two
HEAD_SHA="$(tgit -C "$REPO" rev-parse --short=7 HEAD)"
version_run "$TEST_HOME/ahead.out" "$REPO/tm_exclusions.sh" || true
assert_eq "tm-exclusions ${EXPECTED_VERSION}+2 ($HEAD_SHA)" "$(cat "$TEST_HOME/ahead.out")" "checkout 2 commits ahead: +2 and commit"
assert_eq "" "$(cat "$TEST_HOME/ahead.out.err")" "checkout: no stderr output"

echo "edit" >> "$REPO/extra.txt"
version_run "$TEST_HOME/dirty.out" "$REPO/tm_exclusions.sh" || true
assert_eq "tm-exclusions ${EXPECTED_VERSION}+2 ($HEAD_SHA, dirty)" "$(cat "$TEST_HOME/dirty.out")" "dirty checkout: dirty flag"

# Run from another directory through a relative path: the script directory,
# not the caller's cwd, selects the repository.
OUTSIDE="$TEST_HOME/outside"
mkdir -p "$OUTSIDE"
(cd "$OUTSIDE" && bash ../repo/tm_exclusions.sh --version) > "$TEST_HOME/rel.out" 2>/dev/null || true
assert_eq "tm-exclusions ${EXPECTED_VERSION}+2 ($HEAD_SHA, dirty)" "$(cat "$TEST_HOME/rel.out")" "relative invocation uses the script's repository"

# Plain copy run from inside a git repository: cwd does not matter.
(cd "$REPO" && bash "$PLAIN/tm_exclusions.sh" --version) > "$TEST_HOME/plain-in-repo.out" 2>/dev/null || true
assert_eq "tm-exclusions $EXPECTED_VERSION" "$(cat "$TEST_HOME/plain-in-repo.out")" "plain copy run from a git cwd stays plain"

# ---- Read-only: the checkout is never written (#171) ----
echo ""
echo "--- Read-only checkout ---"
# git describe --dirty refreshes the index and rewrites .git/index, even with
# GIT_OPTIONAL_LOCKS=0. A touched tracked file (stat data stale, content the
# same) is what makes the index refresh write; neither --version nor the
# report header may change the inode or the bytes of .git/index.
# shellcheck disable=SC2012 # ls -i is the portable way to read an inode (macOS and Linux)
index_state() { # <repo>: inode and checksum of .git/index
    printf '%s %s\n' "$(ls -i "$1/.git/index" | awk '{print $1}')" "$(cksum < "$1/.git/index")"
}
RO="$TEST_HOME/readonly"
copy_script "$RO"
init_repo "$RO"
tgit -C "$RO" tag "v$EXPECTED_VERSION"
RO_SHA="$(tgit -C "$RO" rev-parse --short=7 HEAD)"
sleep 1
touch "$RO/config/default.conf"
BEFORE="$(index_state "$RO")"
version_run "$TEST_HOME/ro.out" "$RO/tm_exclusions.sh" || true
assert_eq "tm-exclusions $EXPECTED_VERSION ($RO_SHA)" "$(cat "$TEST_HOME/ro.out")" "touched but unchanged file is not dirty"
assert_eq "$BEFORE" "$(index_state "$RO")" "--version leaves .git/index untouched (inode and bytes)"
echo "edit" >> "$RO/config/default.conf"
BEFORE="$(index_state "$RO")"
version_run "$TEST_HOME/ro-dirty.out" "$RO/tm_exclusions.sh" || true
assert_eq "tm-exclusions $EXPECTED_VERSION ($RO_SHA, dirty)" "$(cat "$TEST_HOME/ro-dirty.out")" "modified file is still reported dirty"
assert_eq "$BEFORE" "$(index_state "$RO")" "dirty --version leaves .git/index untouched"
touch "$RO/locales/en.sh"
mkdir -p "$TEST_HOME/ro-home/.config/tm_exclusions"
: > "$TEST_HOME/ro-home/.config/tm_exclusions/custom.conf"
: > "$TEST_HOME/rules"
BEFORE="$(index_state "$RO")"
env HOME="$TEST_HOME/ro-home" TM_EXCLUSIONS_DEFAULT_CONF="$TEST_HOME/rules" \
    TM_EXCLUSIONS_REPORT="$TEST_HOME/ro-report.txt" \
    bash "$RO/tm_exclusions.sh" --report-only --quiet > /dev/null 2>&1 || true
assert_eq "$BEFORE" "$(index_state "$RO")" "a report run leaves .git/index untouched"

# A corrupt index: describe still works without --dirty, but status fails. A
# failed status must not be read as "clean": plain version, no stderr output.
BAD="$TEST_HOME/badindex"
copy_script "$BAD"
init_repo "$BAD"
tgit -C "$BAD" tag "v$EXPECTED_VERSION"
printf 'not an index' > "$BAD/.git/index"
version_run "$TEST_HOME/badindex.out" "$BAD/tm_exclusions.sh" || true
assert_eq "tm-exclusions $EXPECTED_VERSION" "$(cat "$TEST_HOME/badindex.out")" "corrupt .git/index: plain version, not a clean build"
assert_eq "" "$(cat "$TEST_HOME/badindex.out.err")" "corrupt .git/index: no stderr output"

# ---- Git worktree (.git is a file) ----
echo ""
echo "--- Git worktree ---"
tgit -C "$REPO" worktree add -q "$TEST_HOME/wt" HEAD 2>/dev/null
assert_true "worktree has a .git file" test -f "$TEST_HOME/wt/.git"
version_run "$TEST_HOME/wt.out" "$TEST_HOME/wt/tm_exclusions.sh" || true
assert_eq "tm-exclusions ${EXPECTED_VERSION}+2 ($HEAD_SHA)" "$(cat "$TEST_HOME/wt.out")" "worktree: +2 and commit, clean"

# ---- Symlinks to the script ----
echo ""
echo "--- Symlinks ---"
LINKS="$TEST_HOME/links"
mkdir -p "$LINKS"
ln -s "$REPO/tm_exclusions.sh" "$LINKS/tmx-abs"
ln -s tmx-abs "$LINKS/tmx-chain"
version_run "$TEST_HOME/link.out" "$LINKS/tmx-chain" || true
assert_eq "tm-exclusions ${EXPECTED_VERSION}+2 ($HEAD_SHA, dirty)" "$(cat "$TEST_HOME/link.out")" "symlink chain to a checkout keeps build info"
assert_eq "" "$(cat "$TEST_HOME/link.out.err")" "symlink chain: no stderr output"

# Homebrew layout: bin/tm-exclusions -> ../Cellar/.../bin/tm-exclusions, data
# under the keg's share/; the whole prefix sits in a git repository, as an
# old /opt/homebrew does, but no .git is next to the resolved script.
BREW="$TEST_HOME/brew"
KEG="$BREW/Cellar/tm-exclusions/$EXPECTED_VERSION"
mkdir -p "$KEG/bin" "$KEG/share/tm-exclusions" "$BREW/bin"
cp "$TM_EXCLUSIONS" "$KEG/bin/tm-exclusions"
cp -R "$SCRIPT_DIR/locales" "$KEG/share/tm-exclusions/locales"
cp "$SCRIPT_DIR/config/default.conf" "$KEG/share/tm-exclusions/default.conf"
ln -s "../Cellar/tm-exclusions/$EXPECTED_VERSION/bin/tm-exclusions" "$BREW/bin/tm-exclusions"
init_repo "$BREW"
version_run "$TEST_HOME/brew.out" "$BREW/bin/tm-exclusions" || true
assert_eq "tm-exclusions $EXPECTED_VERSION" "$(cat "$TEST_HOME/brew.out")" "Homebrew-style symlink: plain version"
assert_eq "" "$(cat "$TEST_HOME/brew.out.err")" "Homebrew-style symlink: no stderr output"

# ---- Release tag not reachable ----
echo ""
echo "--- Untagged builds ---"
NOTAG="$TEST_HOME/notag"
copy_script "$NOTAG"
init_repo "$NOTAG"
NOTAG_SHA="$(tgit -C "$NOTAG" rev-parse --short=7 HEAD)"
version_run "$TEST_HOME/notag.out" "$NOTAG/tm_exclusions.sh" || true
assert_eq "tm-exclusions $EXPECTED_VERSION ($NOTAG_SHA, untagged)" "$(cat "$TEST_HOME/notag.out")" "no tag: commit marked untagged"
tgit -C "$NOTAG" tag v0.0.1
echo "edit" >> "$NOTAG/config/default.conf"
version_run "$TEST_HOME/othertag.out" "$NOTAG/tm_exclusions.sh" || true
assert_eq "tm-exclusions $EXPECTED_VERSION ($NOTAG_SHA, dirty, untagged)" "$(cat "$TEST_HOME/othertag.out")" "only another version's tag: untagged, dirty"

# ---- .git present but git describe fails ----
echo ""
echo "--- Broken repositories ---"
broken_case() {
    local name="$1" desc="$2" dir="$TEST_HOME/$1"
    version_run "$TEST_HOME/$name.out" "$dir/tm_exclusions.sh" || true
    assert_eq "tm-exclusions $EXPECTED_VERSION" "$(cat "$TEST_HOME/$name.out")" "$desc: plain version"
    assert_eq "" "$(cat "$TEST_HOME/$name.out.err")" "$desc: no stderr output"
}
copy_script "$TEST_HOME/emptygit"
mkdir "$TEST_HOME/emptygit/.git"
broken_case emptygit "empty .git directory"
copy_script "$TEST_HOME/nocommit"
tgit -C "$TEST_HOME/nocommit" init -q
broken_case nocommit "repository without commits"
copy_script "$TEST_HOME/badlink"
printf 'gitdir: %s\n' "$TEST_HOME/does-not-exist" > "$TEST_HOME/badlink/.git"
broken_case badlink "broken gitdir file"
# An empty .git inside a tagged enclosing repository: git must not discover
# the enclosing one (the parent directory is the discovery ceiling).
ENCLOSING="$TEST_HOME/enclosing"
mkdir -p "$ENCLOSING"
echo "outer" > "$ENCLOSING/outer.txt"
init_repo "$ENCLOSING"
tgit -C "$ENCLOSING" tag "v$EXPECTED_VERSION"
copy_script "$ENCLOSING/nested"
mkdir "$ENCLOSING/nested/.git"
broken_case enclosing/nested "empty .git inside a tagged repository"

# ---- Script copied into an unrelated repository ----
echo ""
echo "--- Unrelated repository ---"
OTHER="$TEST_HOME/other"
mkdir -p "$OTHER"
cp "$TM_EXCLUSIONS" "$OTHER/tm_exclusions.sh"
cp -R "$SCRIPT_DIR/locales" "$OTHER/locales"
init_repo "$OTHER"
tgit -C "$OTHER" tag "v$EXPECTED_VERSION"
version_run "$TEST_HOME/other.out" "$OTHER/tm_exclusions.sh" || true
assert_eq "tm-exclusions $EXPECTED_VERSION" "$(cat "$TEST_HOME/other.out")" "copy at an unrelated repository root: plain version"

# ---- PATH without git ----
echo ""
echo "--- PATH without git ---"
NOGIT_BIN="$TEST_HOME/nogit-bin"
mkdir -p "$NOGIT_BIN"
for dir in /usr/bin /bin /usr/sbin /sbin; do
    [[ -d "$dir" ]] || continue
    for tool in "$dir"/*; do
        name="${tool##*/}"
        case "$name" in git | git-*) continue ;; esac
        # -L too: a dangling system symlink (e.g. on merged-/usr Linux, where
        # /bin and /usr/bin list the same names) fails -e, and a second ln -s
        # on the same name would then abort the suite.
        [[ -e "$NOGIT_BIN/$name" || -L "$NOGIT_BIN/$name" ]] || ln -s "$tool" "$NOGIT_BIN/$name"
    done
done
assert_true "no git in the test PATH" not env PATH="$NOGIT_BIN" sh -c 'command -v git >/dev/null 2>&1'
BASH_BIN="$(command -v bash)"
env PATH="$NOGIT_BIN" "$BASH_BIN" "$REPO/tm_exclusions.sh" --version > "$TEST_HOME/nogit.out" 2> "$TEST_HOME/nogit.out.err" || true
assert_eq "tm-exclusions $EXPECTED_VERSION" "$(cat "$TEST_HOME/nogit.out")" "no git: plain version"
assert_eq "" "$(cat "$TEST_HOME/nogit.out.err")" "no git: no stderr output"

# ---- Report header ----
echo ""
echo "--- Report header ---"
R_HOME="$TEST_HOME/home"
mkdir -p "$R_HOME/.config/tm_exclusions"
: > "$R_HOME/.config/tm_exclusions/custom.conf"
: > "$TEST_HOME/rules"
env HOME="$R_HOME" TM_EXCLUSIONS_DEFAULT_CONF="$TEST_HOME/rules" \
    TM_EXCLUSIONS_REPORT="$TEST_HOME/report-repo.txt" \
    bash "$REPO/tm_exclusions.sh" --report-only --quiet > /dev/null 2>&1 || true
assert_file_contains "$TEST_HOME/report-repo.txt" "tm-exclusions ${EXPECTED_VERSION}+2 ($HEAD_SHA, dirty)" "checkout report header shows build info"
env HOME="$R_HOME" TM_EXCLUSIONS_DEFAULT_CONF="$TEST_HOME/rules" \
    TM_EXCLUSIONS_REPORT="$TEST_HOME/report-plain.txt" \
    bash "$PLAIN/tm_exclusions.sh" --report-only --quiet > /dev/null 2>&1 || true
assert_true "plain report header is the plain version" grep -qx "tm-exclusions $EXPECTED_VERSION" "$TEST_HOME/report-plain.txt"

# ---- VERSION and make version stay plain ----
echo ""
echo "--- VERSION unchanged ---"
# shellcheck disable=SC2016 # the expression is expanded by eval
assert_true "VERSION is X.Y.Z" eval '[[ "$EXPECTED_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]'

test_summary
