#!/usr/bin/env bash
# Fixed-path export uses stubbed plist reads and never touches Time Machine.
set -euo pipefail

# shellcheck source=tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
WORK="$(cd -P -- "$WORK" && pwd)"
export HOME="$WORK/home"
export LC_ALL=C
export PATH="$TEST_SHIM_DIR:$WORK/bin:$PATH"
export TM_EXCLUSIONS_TM_PLIST="$WORK/prefs.plist"
export TM_EXCLUSIONS_DEFAULT_CONF="$WORK/default.conf"
export TM_EXCLUSIONS_REPORT="$WORK/report.txt"
export TM_EXCLUSIONS_SKIP_INVENTORY=1 TM_EXCLUSIONS_SKIP_DU=1
export PL_FIXTURES="$WORK/fixtures" CALLS="$WORK/calls"
unset TM_EXCLUSIONS_EXTRA_CONF

custom="$HOME/.config/tm_exclusions/custom.conf"
template="$WORK/export rules.conf"
target_a="$HOME/A space"
target_z="$HOME/Z it's \"café\" "
keep_parent="$HOME/parent"
keep_child="$HOME/pinned/inner"
glob="$HOME/name[1]*?"
pipe="$HOME/has|separator"
# shellcheck disable=SC2016 # this target must contain the literal HOME token
expand="$HOME/"'$HOME-cache'
tab="$HOME/"$'has\ttab'
newline="$HOME/"$'has\nnewline'

mkdir -p "$WORK/bin" "$PL_FIXTURES" "${custom%/*}" "$target_a" "$target_z" \
    "$keep_parent/protected" "$keep_child" "$glob" "$pipe" "$expand" "$tab" "$newline"
printf 'keep|%s|protected ancestor\n' "$HOME/pinned" > "$TM_EXCLUSIONS_DEFAULT_CONF"
printf 'keep|%s|protected descendant\n' "$keep_parent/protected" > "$custom"
cp "$custom" "$WORK/custom.before"
: > "$TM_EXCLUSIONS_TM_PLIST"

cat > "$WORK/bin/plutil" <<'STUB'
#!/bin/sh
[ "$1" = -extract ] || exit 2
case "${PL_MODE:-ok}" in
    deny) echo "Operation not permitted" >&2; exit 1 ;;
    absent) echo "No value at that key path" >&2; exit 1 ;;
esac
case "$2" in
    SkipPaths)
        if [ -n "${COMPETING_EXPORT:-}" ]; then printf "competing export\n" > "$COMPETING_EXPORT"; fi
        [ "$4" = -expect ] && [ "$5" = array ] || exit 3
        [ "${PL_MODE:-ok}" != scalar ] || exit 1
        cat "$PL_FIXTURES/count"
        ;;
    SkipPaths.*)
        [ "$4" = -expect ] && [ "$5" = string ] && [ "$6" = -n ] || exit 3
        if [ "${PL_MODE:-ok}" = bad-element ] && [ "$2" = SkipPaths.1 ]; then exit 1; fi
        cat "$PL_FIXTURES/${2#SkipPaths.}"
        ;;
    *) exit 2 ;;
esac
STUB
cat > "$WORK/bin/tmutil" <<'STUB'
#!/bin/sh
printf 'tmutil %s\n' "$*" >> "$CALLS"
if [ "$1" = isexcluded ]; then
    shift
    for path do printf '[Included] %s\n' "$path"; done
fi
STUB
cat > "$WORK/bin/sudo" <<'STUB'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$CALLS"
exit 1
STUB
chmod +x "$WORK/bin/"*

# Fail after noclobber has opened the destination.
mkdir "$WORK/fail-write"
cat > "$WORK/fail-write/chmod" <<'STUB'
#!/bin/sh
[ -f "$3" ] || exit 2
exit 1
STUB
chmod +x "$WORK/fail-write/chmod"

i=0
for target in "$target_z" "$keep_child" "$HOME/missing" "$target_a" "$glob" \
    "$target_z" "$target_a/" "$target_z///" "$pipe" "$keep_parent" "$newline" "$expand" "$tab"; do
    printf '%s' "$target" > "$PL_FIXTURES/$i"
    i=$((i + 1))
done
printf '%s\n' "$i" > "$PL_FIXTURES/count"

run_cli() {
    bash "$TM_EXCLUSIONS" --lang en "$@"
}

run_cli --export-fixed-paths "$template" > "$WORK/export.log" 2>&1
assert_file_contains "$WORK/export.log" 'no longer exists' 'stale omission is reported'
assert_file_contains "$WORK/export.log" 'conflicts with a keep rule' 'protected omission is reported'
assert_file_contains "$WORK/export.log" 'cannot be represented literally' 'unsafe targets are reported'
assert_file_contains "$WORK/export.log" 'not a single-line absolute path' 'reader omissions are reported'
assert_exit_code 0 'export leaves custom.conf unchanged' cmp "$custom" "$WORK/custom.before"
assert_exit_code 1 'export makes no tmutil or sudo call' test -e "$CALLS"
assert_exit_code 1 'export does not save a run report' test -e "$TM_EXCLUSIONS_REPORT"

case "$(uname -s)" in
    Darwin) perm="$(stat -f '%Lp' "$template")" ;;
    *) perm="$(stat -c '%a' "$template")" ;;
esac
assert_exit_code 0 'the template is mode 0600' test "$perm" = 600
grep '^#path|' "$template" > "$WORK/actual-rules"
printf '#path|%s|Fixed-path exclusion from the source Mac\n' "$target_a" "$target_z" > "$WORK/expected-rules"
assert_exit_code 0 'rules are distinct, sorted, commented and literal' cmp "$WORK/actual-rules" "$WORK/expected-rules"

assert_exit_code 1 'existing export is refused' run_cli --export-fixed-paths "$template"
ln -s "$WORK/never-created" "$WORK/link"
assert_exit_code 1 'a dangling destination symlink is refused' run_cli --export-fixed-paths "$WORK/link"
assert_exit_code 1 'the dangling symlink target was not created' test -e "$WORK/never-created"

for mode in deny scalar bad-element; do
    assert_exit_code 1 "read failure ($mode) is fatal" env PL_MODE="$mode" bash "$TM_EXCLUSIONS" --lang fr --export-fixed-paths "$WORK/failed"
    assert_exit_code 1 "read failure ($mode) creates no export" test -e "$WORK/failed"
done
assert_output_contains "préférences système Time Machine" 'source failure is localized' env PL_MODE=deny bash "$TM_EXCLUSIONS" --lang fr --export-fixed-paths "$WORK/failed"
assert_exit_code 0 'a missing SkipPaths key produces an empty template' env PL_MODE=absent bash "$TM_EXCLUSIONS" --export-fixed-paths "$WORK/empty"
assert_exit_code 1 'the empty template contains no rule' grep -q '^#path|' "$WORK/empty"
assert_exit_code 1 'dry run cannot be combined with export' run_cli --export-fixed-paths "$WORK/failed" --dry-run
assert_exit_code 1 'config commands cannot be combined with export' run_cli --init --export-fixed-paths "$WORK/failed"
assert_exit_code 1 'export requires a destination' run_cli --export-fixed-paths

equals_template="$WORK/equals rules.conf"
assert_exit_code 0 'the equals form accepts a destination with spaces' run_cli "--export-fixed-paths=$equals_template"
assert_exit_code 0 'both argument forms produce the same template' cmp "$template" "$equals_template"
assert_exit_code 1 'the equals form rejects an empty destination' run_cli --export-fixed-paths=
assert_exit_code 1 'the two argument forms cannot be combined' run_cli --export-fixed-paths "$WORK/failed" "--export-fixed-paths=$WORK/other"
assert_exit_code 1 'the equals form conflicts with help before argument parsing' run_cli --help "--export-fixed-paths=$WORK/failed"

assert_output_contains 'Could not create the fixed-path export' 'a post-open chmod failure is reported' \
    env PATH="$WORK/fail-write:$PATH" bash "$TM_EXCLUSIONS" --lang en --export-fixed-paths "$WORK/write-failed"
assert_exit_code 1 'a post-open chmod failure exits nonzero' \
    env PATH="$WORK/fail-write:$PATH" bash "$TM_EXCLUSIONS" --lang en --export-fixed-paths "$WORK/write-failed"
assert_exit_code 1 'a post-open chmod failure leaves no destination' test -e "$WORK/write-failed"

competing_template="$WORK/competing"
assert_exit_code 1 'noclobber refuses a destination created during the read' \
    env COMPETING_EXPORT="$competing_template" bash "$TM_EXCLUSIONS" --lang en --export-fixed-paths "$competing_template"
assert_file_contains "$competing_template" 'competing export' 'a failed open preserves the competing file'

TM_EXCLUSIONS_EXTRA_CONF="$template" run_cli --dry-run --quiet > "$WORK/preview.log"
assert_exit_code 1 'the untouched template adds zero rules' grep -Fq -- "$target_a" "$TM_EXCLUSIONS_REPORT"
sed 's/^#path|/path|/' "$template" > "$WORK/selected"
TM_EXCLUSIONS_EXTRA_CONF="$WORK/selected" run_cli --dry-run --quiet > "$WORK/preview.log"
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $target_a [" 'selected path with spaces reloads literally'
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $target_z [" 'quotes, non-ASCII and trailing spaces reload literally'

test_summary
