#!/usr/bin/env bash
# Regression checks: isolated HOME and fake commands, never real Time Machine.
set -euo pipefail
# Resolve the repo root before sourcing: test_helpers.sh reuses SCRIPT_DIR for it.
SAFETY_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${SAFETY_DIR}/test_helpers.sh"

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
export HOME="$TEST_DIR/home"
mkdir -p "$HOME/.config/tm_exclusions" "$TEST_DIR/bin"
export TM_EXCLUSIONS_DEFAULT_CONF="$TEST_DIR/default.conf"
export TM_EXCLUSIONS_SKIP_INVENTORY=1 TM_EXCLUSIONS_SKIP_DU=1
export TM_EXCLUSIONS_REPORT="$TEST_DIR/report"
export TEST_CALLS="$TEST_DIR/calls"
export LANG=C LC_ALL=C
unset TM_EXCLUSIONS_EXTRA_CONF TM_EXCLUSIONS_REPORT_DESKTOP TM_EXCLUSIONS_LOCALES_DIR
cat > "$TEST_DIR/bin/tmutil" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TEST_CALLS"
case "$1" in
    isexcluded)
        [ -n "${TEST_EXCLUDED_PATH:-}" ] && [ "$2" = "$TEST_EXCLUDED_PATH" ] && {
            printf '[Excluded] %s\n' "$2"; exit 0; }
        case "${TEST_STATUS:-included}" in
            fail) exit 1 ;;
            malformed) printf 'unknown [Included] %s\n' "$2" ;;
            excluded) printf '[Excluded] %s\n' "$2" ;;
            *) printf '[Included] %s\n' "$2" ;;
        esac ;;
    addexclusion|removeexclusion) exit "${TEST_MUTATE_EXIT:-0}" ;;
esac
STUB
cat > "$TEST_DIR/bin/brew" <<'STUB'
#!/bin/sh
[ "$1" != --cache ] || printf '%s\n' "$HOME/brew-cache"
exit 0
STUB
cat > "$TEST_DIR/bin/sudo" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod +x "$TEST_DIR/bin/"*
export PATH="$TEST_DIR/bin:$PATH"

# Uses the shared helpers' run_cli against the CLI under test.
run() {
    run_cli "$1" "$TEST_DIR/out" "${@:2}"
}

mkdir -p "$HOME/project/cache/saved" "$HOME/project/other/tool-cache" "$HOME/brew-cache" \
    "$HOME/disks/private.sparsebundle" "$HOME/disks/public.sparsebundle"
ln -s "$HOME/project/cache" "$HOME/cache-alias"
cat > "$TM_EXCLUSIONS_DEFAULT_CONF" <<'CONF'
path|$HOME/project|broad parent
path|$HOME/cache-alias|alias parent
path|$HOME/project/cache/../cache|dot parent
path|$HOME/project/cache/saved|saved state
pattern|tool-cache|regenerable cache
setting|scan_images|true
CONF
cat > "$HOME/.config/tm_exclusions/custom.conf" <<'CONF'
keep|~/project/cache/saved/|precious state
keep|~/brew-cache|retain brew cache
keep|~/disks/private.sparsebundle|VM data
CONF
photo="$HOME/Pictures/Family Archive.photoslibrary"
mkdir -p "$photo/resources/tool-cache" "$photo/resources/private.sparsebundle"
run 0
assert_true "neither discovery scan processes Photos library contents" not grep -Fq "$photo/" "$TEST_CALLS"
assert_file_contains "$TEST_CALLS" "addexclusion $HOME/project/other/tool-cache" \
    "regenerable cache outside keep is excluded"
assert_file_contains "$TEST_CALLS" "addexclusion $HOME/disks/public.sparsebundle" \
    "opted-in sparsebundle is excluded"
assert_eq 2 "$(grep -c '^addexclusion ' "$TEST_CALLS")" "only two mutations are performed"
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'precious state' "report keeps the rule reason"
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'Summary by rule' "report includes the rule summary"
assert_file_contains "$TM_EXCLUSIONS_REPORT" \
    "$(printf '\t%s:5 | pattern|tool-cache | regenerable cache' "$TM_EXCLUSIONS_DEFAULT_CONF")" \
    "rule summary attributes the dynamic match to its config line"
assert_file_lacks_regex "$TM_EXCLUSIONS_REPORT" 'tmutil listexclusions|status: (ok|empty|failed|unavailable)' \
    "report has no tmutil listing section (that verb does not exist)"
assert_eq 0 "$(cut -d' ' -f1 "$TEST_CALLS" | grep -Evc '^(addexclusion|removeexclusion|isexcluded)$' || true)" \
    "tmutil is never invoked with a verb other than addexclusion/removeexclusion/isexcluded"
assert_file_contains "$TM_EXCLUSIONS_REPORT" "KEEP  $HOME/project (protected by keep" \
    "keep blocks the broad parent exclusion"
run 0 --report-only
assert_file_lacks_regex "$TEST_CALLS" '^(addexclusion|removeexclusion) ' \
    "report-only performs no mutation"
assert_file_contains "$TM_EXCLUSIONS_REPORT" "NEED  $HOME/project/other/tool-cache" \
    "report-only still records the needed exclusion"
run 0 --uninstall --force --dry-run
assert_file_lacks_regex "$TEST_CALLS" '^(addexclusion|removeexclusion) ' \
    "forced uninstall dry-run performs no mutation"
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD_REMOVE $HOME/project/other/tool-cache" \
    "forced uninstall dry-run plans the removable path"
assert_true "forced uninstall dry-run leaves kept paths alone" \
    not grep -Fq "WOULD_REMOVE $HOME/project/cache/saved" "$TM_EXCLUSIONS_REPORT"

# Persistent exclusions (including inherited ones) are an error, never silently removed.
export TEST_STATUS=excluded
run 1 --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'Protected path is still excluded' \
    "an already-excluded protected path is reported"
assert_file_lacks_regex "$TEST_CALLS" '^(addexclusion|removeexclusion) ' \
    "an already-excluded protected path is not mutated"
unset TEST_STATUS

# On APFS these spellings can name the same object; on case-sensitive
# volumes create both trees so every candidate exists on either kind of host.
mkdir -p "$HOME/Client" "$HOME/client" "$HOME/Archive/cache" "$HOME/archive" \
    "$HOME/Équipe" "$HOME/équipe" "$HOME/ClientBackup"
touch "$HOME/Équipe/Data" "$HOME/équipe/data"
cat > "$TM_EXCLUSIONS_DEFAULT_CONF" <<'CONF'
keep|~/client/future/saved|future child
keep|~/archive|directory
keep|~/équipe/data|file
path|~/Client|ancestor of a future keep
path|~/Archive/cache|descendant of a keep
path|~/Équipe/Data|alternate file spelling
path|~/ClientBackup|unrelated sibling
CONF
: > "$HOME/.config/tm_exclusions/custom.conf"
run 0 --dry-run
assert_volume_decision() {
    local candidate="$1"
    if [[ "$2" -ef "$3" ]]; then
        assert_file_contains "$TM_EXCLUSIONS_REPORT" "KEEP  $candidate (" "keep protects $candidate"
    else
        assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $candidate " "separate tree remains eligible: $candidate"
    fi
}
assert_volume_decision "$HOME/Client" "$HOME/Client" "$HOME/client"
assert_volume_decision "$HOME/Archive/cache" "$HOME/Archive" "$HOME/archive"
assert_volume_decision "$HOME/Équipe/Data" "$HOME/Équipe/Data" "$HOME/équipe/data"
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $HOME/ClientBackup " "a sibling with a shared prefix stays eligible"

# Default discovery does not pick up VM images; opting in discloses truncation.
: > "$TM_EXCLUSIONS_DEFAULT_CONF"
: > "$HOME/.config/tm_exclusions/custom.conf"
run 0 --dry-run
assert_true "image discovery stays off by default" \
    not grep -Fq 'sparsebundle' "$TM_EXCLUSIONS_REPORT"
printf '%s\n' 'setting|scan_images|true' > "$TM_EXCLUSIONS_DEFAULT_CONF"
bad_image="$HOME/disks/"$'bad\nname.utm'
bad_file="$HOME/disks/"$'bad\nname.vbox'
mkdir "$bad_image" "$HOME/disks/"$'ordinary\ndirectory'
touch "$bad_file"
run 1 --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'Errors: 2' "only rejected image candidates count as errors"
for rejected in "$bad_image" "$bad_file"; do
    assert_file_contains "$TM_EXCLUSIONS_REPORT" "$(printf '%q' "$rejected")" \
        "the saved report identifies each rejected image on one line"
done
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $HOME/disks/public.sparsebundle" \
    "discovery still processes valid siblings"
rmdir "$bad_image"
rm "$bad_file"
for ((i=0; i<51; i++)); do mkdir "$HOME/disks/$i.sparsebundle"; done
run 0 --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'LIMIT Image discovery limited to 50' \
    "candidate overflow is disclosed as LIMIT"
assert_eq 50 "$(grep -c '^WOULD .*sparsebundle' "$TM_EXCLUSIONS_REPORT")" \
    "image discovery is capped at 50 candidates"

# Hypervisor bundles are candidates whole (contents pruned, no size gate); flat
# images are size-gated; a .vbox file is excluded alone unless it sits in a folder
# named after it (<name>/<name>.vbox), which then stands for the VM; cloud trees stay pruned.
rm -rf "$HOME/disks"
mkdir -p "$HOME/vms/a.utm/Data" "$HOME/vms/b.vmwarevm" "$HOME/vms/c.parallels" "$HOME/vms/d.pvm" \
    "$HOME/vms/a.utm/nested.vmwarevm" "$HOME/VirtualBox VMs/box" "$HOME/Documents/Documents.vbox" \
    "$HOME/Library/CloudStorage/Drive/e.utm" \
    "$HOME/Library/Mobile Documents/f.vmwarevm"
for big in "$HOME/vms/big.iso" "$HOME/vms/big.ova" "$HOME/Library/CloudStorage/Drive/big.iso"; do
    dd if=/dev/zero of="$big" bs=1 count=0 seek=537919488 2>/dev/null
done
: > "$HOME/vms/small.iso"
: > "$HOME/vms/small.ova"
: > "$HOME/VirtualBox VMs/box/box.vbox"
: > "$HOME/stray.vbox"
: > "$HOME/Documents/loose.vbox"
run 0 --dry-run
for found in vms/a.utm vms/b.vmwarevm vms/c.parallels vms/d.pvm vms/big.iso vms/big.ova \
    "VirtualBox VMs/box" Documents/loose.vbox stray.vbox; do
    assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $HOME/$found " \
        "VM discovery reports $found"
done
for missing in small.iso small.ova nested.vmwarevm CloudStorage 'Mobile Documents' \
    'box/box.vbox'; do
    assert_file_lacks_regex "$TM_EXCLUSIONS_REPORT" "^WOULD .*$missing" \
        "VM discovery skips $missing"
done
assert_eq 9 "$(grep '^WOULD ' "$TM_EXCLUSIONS_REPORT" | grep -vc 'brew-cache')" \
    "VM discovery plans exactly the expected paths"
assert_true "a loose .vbox does not exclude its whole folder" \
    not grep -Fq "WOULD $HOME/Documents " "$TM_EXCLUSIONS_REPORT"
assert_true "a directory named like its parent plus .vbox is not a candidate" \
    not grep -Fq "WOULD $HOME/Documents/Documents.vbox " "$TM_EXCLUSIONS_REPORT"
rm -rf "$HOME/vms" "$HOME/VirtualBox VMs" "$HOME/stray.vbox" "$HOME/Library" "$HOME/Documents"

# A folder named after its .vbox is never $HOME, with or without a trailing slash.
HOME_PLAIN="$HOME"
: > "$HOME/home.vbox"
for HOME in "$HOME_PLAIN" "$HOME_PLAIN/"; do
    export HOME
    run 0 --dry-run
    assert_file_contains "$TM_EXCLUSIONS_REPORT" "home.vbox " \
        "a .vbox named like HOME is excluded as a file (HOME=$HOME)"
    assert_true "HOME is never proposed (HOME=$HOME)" \
        not grep -Eq "^WOULD ${HOME_PLAIN}/* " "$TM_EXCLUSIONS_REPORT"
done
HOME="$HOME_PLAIN"
export HOME
rm -f "$HOME/home.vbox"

# Exact duplicates and covered descendants never use up the 50 slots; real overflow still does.
make_vms() {
    local n i
    for ((i = 0; i < $1; i++)); do
        n="$HOME/many/vm$i"
        mkdir -p "$n"
        : > "$n/vm$i.vbox"
        dd if=/dev/zero of="$n/disk.vmdk" bs=1 count=0 seek=537919488 2>/dev/null
    done
}
make_vms 26
run 0 --dry-run
assert_eq 26 "$(grep -c '^WOULD .*many/vm[0-9]* ' "$TM_EXCLUSIONS_REPORT")" \
    "26 VM folders (vbox + large vmdk) are all planned once"
assert_true "26 VM folders do not trigger LIMIT" \
    not grep -Fq 'LIMIT' "$TM_EXCLUSIONS_REPORT"
make_vms 51
run 0 --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'LIMIT Image discovery limited to 50' \
    "51 distinct VM folders still disclose LIMIT"
assert_eq 50 "$(grep -c '^WOULD .*many/vm[0-9]* ' "$TM_EXCLUSIONS_REPORT")" \
    "51 distinct VM folders are capped at 50"
rm -rf "$HOME/many"

# A keep inside a VM folder protects the folder, so its descendants stay candidates;
# without keep they are covered by the folder. Sorted order must not hide descendants
# behind look-alike siblings (v, v-b, v.x) across ~200 raw candidates.
mkdir -p "$HOME/VMs/Box/saved" "$HOME/VMs/Free"
for name in Box Free; do
    : > "$HOME/VMs/$name/$name.vbox"
    dd if=/dev/zero of="$HOME/VMs/$name/disk.vmdk" bs=1 count=0 seek=537919488 2>/dev/null
done
printf '%s\n' 'keep|~/VMs/Box/saved|precious state' > "$HOME/.config/tm_exclusions/custom.conf"
run 0 --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" "KEEP  $HOME/VMs/Box (" \
    "a keep inside a VM folder protects the folder"
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $HOME/VMs/Box/disk.vmdk " \
    "the disk of a protected VM folder stays a candidate"
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $HOME/VMs/Free " \
    "an unprotected VM folder is excluded as a whole"
assert_true "an unprotected VM folder covers its disk" \
    not grep -Fq "WOULD $HOME/VMs/Free/disk.vmdk " "$TM_EXCLUSIONS_REPORT"
: > "$HOME/.config/tm_exclusions/custom.conf"
rm -rf "$HOME/VMs"
for name in $(seq 0 39) v v-b v.x; do
    mkdir -p "$HOME/many/vm$name"
    : > "$HOME/many/vm$name/vm$name.vbox"
    for k in 1 2 3 4; do
        dd if=/dev/zero of="$HOME/many/vm$name/disk$k.vmdk" bs=1 count=0 seek=537919488 2>/dev/null
    done
done
run 0 --dry-run
assert_eq 43 "$(grep -c '^WOULD .*many/vm[0-9a-z.-]* ' "$TM_EXCLUSIONS_REPORT")" \
    "200+ raw candidates collapse to one entry per VM folder"
assert_true "collapsed VM folders do not trigger LIMIT" \
    not grep -Fq 'LIMIT' "$TM_EXCLUSIONS_REPORT"
assert_file_lacks_regex "$TM_EXCLUSIONS_REPORT" '^WOULD .*\.vmdk ' \
    "covered disks are not planned on their own"
rm -rf "$HOME/many"

# Uninstall caps at 200, not 50: 25 VM folders (50 candidates with their descendants)
# must not starve an independent disk excluded alone, and no LIMIT is shown below the cap.
make_vms 25
dd if=/dev/zero of="$HOME/zz-alone.vmdk" bs=1 count=0 seek=537919488 2>/dev/null
TEST_EXCLUDED_PATH="$HOME/zz-alone.vmdk" run 0 --uninstall --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD_REMOVE $HOME/zz-alone.vmdk" \
    "uninstall reaches an independent disk past 50 candidates"
assert_true "uninstall below its cap reports no LIMIT" not grep -Fq 'LIMIT' "$TM_EXCLUSIONS_REPORT"
rm -rf "$HOME/many" "$HOME/zz-alone.vmdk"

# Past 200 distinct candidates uninstall discloses LIMIT and keeps 200. Discovery only
# (processing 200 paths is slow), run from a sourced temp copy of the script.
mkdir -p "$HOME/lots"
for ((i = 0; i < 201; i++)); do mkdir "$HOME/lots/d$i.sparsebundle"; done
sed '/^main /d' "$ROOT/tm_exclusions.sh" > "$TEST_DIR/functions.sh"
for mode in uninstall apply; do
    expected=50
    [[ "$mode" = uninstall ]] && expected=200
    out="$(bash -c 'set -euo pipefail
        source "$1"; source "$2/locales/en.sh"; declare_i18n_en
        CONF_SCAN_IMAGES=1 MODE="$3"
        collect_post_scan_paths
        printf "%s\n" "$EXTRA_PATHS" | grep -c sparsebundle
        printf "%s\n" "$REPORT_LINES" | grep -c "^LIMIT "' _ "$TEST_DIR/functions.sh" "$ROOT" "$mode")"
    assert_eq "$expected
1" "$out" "$mode discovery keeps $expected of 201 candidates and reports LIMIT once"
done
rm -rf "$HOME/lots"

# Uninstall must still offer a disk excluded alone by an older version, even though
# exclusion mode now covers it with its VM folder (Box/Box.vbox) or bundle (X.utm).
mkdir -p "$HOME/Box" "$HOME/X.utm/Data"
: > "$HOME/Box/Box.vbox"
for big in "$HOME/Box/disk.vmdk" "$HOME/X.utm/Data/disk.qcow2"; do
    dd if=/dev/zero of="$big" bs=1 count=0 seek=537919488 2>/dev/null
done
TEST_EXCLUDED_PATH="$HOME/Box/disk.vmdk" run 0 --uninstall --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD_REMOVE $HOME/Box/disk.vmdk" \
    "uninstall offers the disk an older version excluded alone in a VM folder"
TEST_EXCLUDED_PATH="$HOME/Box/Box.vbox" run 0 --uninstall --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD_REMOVE $HOME/Box/Box.vbox" \
    "uninstall offers a .vbox file excluded alone, not only its folder"
TEST_EXCLUDED_PATH="$HOME/X.utm/Data/disk.qcow2" run 0 --uninstall --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD_REMOVE $HOME/X.utm/Data/disk.qcow2" \
    "uninstall offers the disk an older version excluded alone inside a bundle"
run 0 --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" "WOULD $HOME/X.utm " \
    "exclusion mode still takes the bundle whole"
assert_true "exclusion mode does not walk into the bundle" \
    not grep -Fq "X.utm/Data" "$TM_EXCLUSIONS_REPORT"
rm -rf "$HOME/Box" "$HOME/X.utm"

# Documented limit: a keep inside a VM bundle protects the whole bundle; its disks are
# not walked, so they are not excluded individually.
mkdir -p "$HOME/Protected.utm/Data/saved"
dd if=/dev/zero of="$HOME/Protected.utm/Data/independent.qcow2" bs=1 count=0 seek=537919488 2>/dev/null
printf '%s\n' 'keep|~/Protected.utm/Data/saved|precious state' > "$HOME/.config/tm_exclusions/custom.conf"
run 0 --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" "KEEP  $HOME/Protected.utm (" \
    "a keep inside a VM bundle protects the bundle"
assert_file_lacks_regex "$TM_EXCLUSIONS_REPORT" '^WOULD .*independent\.qcow2' \
    "disks of a protected bundle are not excluded individually"
: > "$HOME/.config/tm_exclusions/custom.conf"
rm -rf "$HOME/Protected.utm"
mkdir -p "$HOME/disks/private.sparsebundle"

# tmutil prints the status first. Literal markers in a pathname are user data.
mkdir -p "$HOME/[Excluded] project/node_modules" "$HOME/[Included] project/node_modules"
printf '%s\n' 'pattern|node_modules|dependencies' > "$TM_EXCLUSIONS_DEFAULT_CONF"
run 0
assert_file_contains "$TEST_CALLS" "addexclusion $HOME/[Excluded] project/node_modules" \
    "an Included path with an Excluded marker in its name is added"
TEST_STATUS=excluded run 0 --uninstall
assert_file_contains "$TEST_CALLS" "removeexclusion $HOME/[Included] project/node_modules" \
    "an Excluded path with an Included marker in its name is removed"

# A failed or unrecognized status must not be treated as Included in any mode.
# Literal placeholder is expanded by the CLI.
# shellcheck disable=SC2016
printf '%s\n' 'path|$HOME/project|test reason' > "$TM_EXCLUSIONS_DEFAULT_CONF"
for TEST_STATUS in fail malformed; do
    export TEST_STATUS
    for mode in --dry-run --report-only --uninstall; do
        run 1 "$mode"
        assert_file_contains "$TM_EXCLUSIONS_REPORT" \
            'Unable to determine Time Machine exclusion status:' \
            "unknown status ($TEST_STATUS, $mode) is reported"
        assert_file_lacks_regex "$TEST_CALLS" '^(addexclusion|removeexclusion) ' \
            "unknown status ($TEST_STATUS, $mode) performs no mutation"
        assert_file_lacks_regex "$TM_EXCLUSIONS_REPORT" '^(NEED|WOULD|ADD) ' \
            "unknown status ($TEST_STATUS, $mode) plans no change"
    done
done
export TEST_STATUS=included TEST_MUTATE_EXIT=1
run 1
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'Error excluding:' \
    "a failed add is reported"
export TEST_STATUS=excluded
run 1 --uninstall
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'Error removing exclusion:' \
    "a failed removal is reported"
unset TEST_STATUS TEST_MUTATE_EXIT

# Partial discovery retains its results and records failure in the persisted report.
cat > "$TEST_DIR/bin/find" <<'STUB'
#!/bin/sh
printf 'find: unreadable fixture: Permission denied\n' >&2
case "$*" in
    *-print0*) printf '%s\000' "$HOME/disks/private.sparsebundle" ;;
    *) printf '%s\n' "$HOME/project/other/tool-cache" ;;
esac
exit 1
STUB
chmod +x "$TEST_DIR/bin/find"
for config in $'pattern|tool-cache|cache reason\npattern|other|other reason' 'setting|scan_images|true'; do
    printf '%s\n' "$config" > "$TM_EXCLUSIONS_DEFAULT_CONF"
    run 1 --dry-run
    assert_eq 1 "$(grep -c '^ERROR Incomplete scan:' "$TM_EXCLUSIONS_REPORT")" "one error per traversal"
    assert_file_contains "$TM_EXCLUSIONS_REPORT" 'unreadable fixture: Permission denied' \
        "partial scan failure is reported ($config)"
    assert_file_contains "$TM_EXCLUSIONS_REPORT" 'WOULD ' \
        "partial scan results are still planned ($config)"
done
rm "$TEST_DIR/bin/find"

# A missing required catalog fails closed, including when a custom rule exists.
printf '%s\n' 'path|~/project|custom path' > "$HOME/.config/tm_exclusions/custom.conf"
for mode in --report-only ""; do
    # An empty mode selects the default apply operation.
    TM_EXCLUSIONS_DEFAULT_CONF="$TEST_DIR/absent.conf" run 1 ${mode:+"$mode"}
    assert_file_contains "$TM_EXCLUSIONS_REPORT" "Default catalog missing or unreadable: $TEST_DIR/absent.conf" \
        "missing catalog is named in the report ($mode)"
    assert_true "missing catalog stops before tmutil ($mode)" test ! -s "$TEST_CALLS"
done
: > "$TM_EXCLUSIONS_DEFAULT_CONF"
run 0 --report-only
assert_file_contains "$TM_EXCLUSIONS_REPORT" "NEED  $HOME/project " "an empty catalog still loads custom rules"
: > "$HOME/.config/tm_exclusions/custom.conf"

# Invalid keep input prevents every mutation; CLI --add persists a usable rule.
printf '%s\n' 'path|~/project|test' 'keep|relative/path|invalid' > "$TM_EXCLUSIONS_DEFAULT_CONF"
run 1
assert_file_lacks_regex "$TEST_CALLS" '^(addexclusion|removeexclusion) ' \
    "an invalid keep rule prevents all mutation"
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'Invalid keep rule' \
    "an invalid keep rule is reported"
printf '%s' '# last comment' > "$HOME/.config/tm_exclusions/custom.conf"
: > "$TM_EXCLUSIONS_DEFAULT_CONF"
run 0 --add keep "$HOME/project" 'preserve state'
assert_file_contains "$HOME/.config/tm_exclusions/custom.conf" \
    "keep|$HOME/project|preserve state" "--add persists the keep rule"
assert_true "--add starts a new line after an unterminated comment" \
    grep -Fxq "keep|$HOME/project|preserve state" "$HOME/.config/tm_exclusions/custom.conf"
run 0 --add keep "$HOME/other" 'another keep'
assert_eq 3 "$(wc -l < "$HOME/.config/tm_exclusions/custom.conf" | tr -d ' ')" \
    "--add preserves the comment and adds no blank line after a terminated rule"
run 1 --add keep 'relative/path' 'invalid'
run 1 --add keep "$HOME/project" $'bad\npath|/|injection'
run 0 --lang fr --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" 'preserve state' \
    "the added keep rule survives a localized run"

# Resolve static rules in catalog order without splitting expanded glob matches.
mkdir -p "$HOME/duplicate" "$HOME/pipe" "$HOME/pipe|literal"
cat > "$TM_EXCLUSIONS_DEFAULT_CONF" <<'CONF'
#@First category
path|$HOME/duplicate|first reason
#@Second category
path|$HOME/duplicate|second reason
path|$HOME/pipe*literal|literal glob
CONF
run 0 --dry-run
assert_file_contains "$TEST_CALLS" "isexcluded $HOME/pipe|literal" \
    "a static glob preserves a pipe in the matched path"
assert_file_lacks_regex "$TEST_CALLS" '^isexcluded .*/pipe$' \
    "a static glob never checks the truncated path"
assert_file_contains "$TM_EXCLUSIONS_REPORT" \
    "$(printf '2\t%s:2 | path|%s/duplicate | first reason' "$TM_EXCLUSIONS_DEFAULT_CONF" "$HOME")" \
    "duplicate static rules aggregate under the first context"
assert_file_lacks_regex "$TM_EXCLUSIONS_REPORT" 'second reason' \
    "duplicate static rules never switch to the second context"

# Literal keeps support root and symlink/dot spellings; nested du entries count once.
# Temp file (removed with TEST_DIR by the EXIT trap), never `source <(...)`:
# that defines nothing under Bash 3.2.
write_functions_file "$TEST_DIR/tm_exclusions_functions.sh"
# shellcheck disable=SC1091
source "$TEST_DIR/tm_exclusions_functions.sh"
require_functions normalize_path du_track_path keep_blocks parse_config_file
# du accounting stores physical spellings, so expectations are normalized too
# (/var is a symlink to /private/var on macOS).
PHYSICAL_PROJECT="$(normalize_path "$HOME/project")"
DU_PATHS=""
du_track_path "$HOME/project/cache/saved"
du_track_path "$HOME/project"
du_track_path "$HOME/project/other/tool-cache"
finalize_du_paths
assert_eq "$PHYSICAL_PROJECT" "$DU_PATHS" "nested du entries collapse into their parent"
DU_PATHS=""
du_track_path "$HOME/project/other/tool-cache"
du_track_path "$HOME/cache-alias/saved"
finalize_du_paths
assert_eq "$(printf '%s\n%s' \
    "$(normalize_path "$HOME/project/other/tool-cache")" \
    "$(normalize_path "$HOME/project/cache/saved")")" "$DU_PATHS" \
    "symlinked and dot spellings dedupe against their physical parent"
DU_PATHS=""
du_track_path "$HOME/project"
du_track_path "$HOME/cache-alias/saved"
finalize_du_paths
assert_eq "$PHYSICAL_PROJECT" "$DU_PATHS" \
    "a physical parent absorbs its symlinked descendants"
# Accounting must normalize each candidate once, independent of paths already seen.
NORMALIZE_CALLS="$TEST_DIR/normalize_calls"
eval "$(declare -f normalize_path | sed '1s/normalize_path/original_normalize_path/')"
normalize_path() {
    printf '%s\n' "$1" >> "$NORMALIZE_CALLS"
    original_normalize_path "$@"
}
for candidate_count in 8 16; do
    DU_PATHS=""
    : > "$NORMALIZE_CALLS"
    for ((candidate=0; candidate<candidate_count; candidate++)); do
        candidate_path="$HOME/accounting/path$candidate"
        mkdir -p "$candidate_path"
        du_track_path "$candidate_path"
    done
    finalize_du_paths
    assert_eq "$candidate_count" "$(wc -l < "$NORMALIZE_CALLS" | tr -d ' ')" \
        "du accounting normalizes $candidate_count siblings exactly once each"
done
eval "$(declare -f original_normalize_path | sed '1s/original_normalize_path/normalize_path/')"
unset -f original_normalize_path
DU_PATHS=""

CONF_KEEPS="$(normalize_path "$HOME/cache-alias/../cache/saved")"
assert_true "keep blocks its parent" keep_blocks "$HOME/project/cache"
assert_true "keep ignores unrelated siblings" not keep_blocks "$HOME/project/other/tool-cache"
CONF_KEEPS=/
assert_true "root keep blocks everything" keep_blocks "$HOME/project"

# Catalog protects mixed state roots and retains regenerable caches.
# Used by sourced functions.
# shellcheck disable=SC2034
CONF_PATHS="" CONF_PATTERNS="" CONF_RULES="" CONF_KEEPS=""
source "$ROOT/locales/en.sh"
declare_i18n_en
# Path globs expand at load time: give the nvm rules one installed version.
mkdir -p "$HOME/.nvm/versions/node/v22.1.0/lib" "$HOME/.nvm/versions/node/v22.1.0/bin" \
    "$HOME/.nvm/versions/node/v22.1.0/etc"
touch "$HOME/.nvm/versions/node/v22.1.0/etc/npmrc"
jb="$HOME/Library/Application Support/JetBrains"
mkdir -p "$jb/IntelliJIdea2026.3/plugins" "$jb/WebStorm2026.2/plugins" "$jb/Toolbox/plugins/ssh"
parse_config_file "$ROOT/config/default.conf"
for target in "$jb/Toolbox/plugins" /Applications "$HOME/Applications" /opt/homebrew \
    "$HOME/Library/pnpm" "$HOME/.local/share/pnpm" "$HOME/.bun" "$HOME/.nvm" "$HOME/.nvm/versions" \
    "$HOME/Library/Python" "$HOME/.local/share/uv" "$HOME/.uv" \
    "$HOME/.conda" "$HOME/miniconda3" "$HOME/anaconda3" "$HOME/miniforge3" \
    "$HOME/Library/Containers/com.docker.docker" "$HOME/Library/Group Containers/group.com.docker" \
    "$HOME/Library/Application Support/Docker Desktop" \
    "$HOME/.sbt" "$HOME/.android/avd" "$HOME/.rvm" "$HOME/.gem" "$HOME/.cocoapods" \
    "$HOME/Library/Developer/Xcode/Archives" "$HOME/Library/Developer/CoreSimulator/Devices" \
    /Library/Developer/CommandLineTools \
    "$HOME/Library/Logs" "$HOME/.pulumi" "$HOME/.helm" "$HOME/.ollama/models" "$HOME/.nuget" \
    "$HOME/Library/Application Support/Claude/local-agent-mode-sessions" \
    "$HOME/Library/Application Support/Code" \
    "$HOME/Library/Application Support/Cursor/User/workspaceStorage" \
    "$HOME/Library/Application Support/Antigravity/User/workspaceStorage" \
    "$HOME/Library/Application Support/Antigravity IDE/User/workspaceStorage"; do
    assert_true "catalog does not ship $target" \
        not grep -Fxq "$target" <<<"$CONF_PATHS"
done
# Focused regenerable subtrees ship by default; their mixed parents stay opt-in.
for target in "$jb/IntelliJIdea2026.3/plugins" "$jb/WebStorm2026.2/plugins" \
    "$HOME/.cache/npm/_cacache" "$HOME/.cache/npm/_npx" "$HOME/.local/share/pnpm/store" \
    "$HOME/.local/share/gradle/caches" "$HOME/.local/share/gradle/wrapper" \
    "$HOME/.nuget/packages" \
    "$HOME/.bun/install/cache" "$HOME/.nvm/.cache" "$HOME/.cache/uv" \
    "$HOME/.local/share/uv/python" "$HOME/.local/share/uv/tools" \
    "$HOME/Library/pnpm/store" "$HOME/Library/Android/sdk" /opt/homebrew/Cellar \
    /opt/homebrew/Caskroom /usr/local/Cellar /usr/local/Caskroom \
    "$HOME/Library/Application Support/Code/CachedData"; do
    assert_true "catalog ships $target" \
        grep -Fxq "$target" <<<"$CONF_PATHS"
done
# nvm: only per-version lib/ and bin/ are excluded; etc/npmrc (global npm
# config, possibly an auth token) stays in backups.
assert_eq ".nvm/.cache .nvm/versions/node/v22.1.0/bin .nvm/versions/node/v22.1.0/lib " \
    "$(grep -F "/.nvm/" <<<"$CONF_PATHS" | sed "s|^$HOME/||" | LC_ALL=C sort | tr '\n' ' ')" \
    "catalog excludes nvm lib/bin per version and never etc/npmrc"
hf="$HOME/.cache/huggingface"
vm="$HOME/Library/Application Support/Claude/vm_bundles"
assert_eq "$(printf '%s\n' "$hf/hub" "$hf/xet")" "$(grep -F "$hf" <<<"$CONF_PATHS" | LC_ALL=C sort)" \
    "Hugging Face rules cover only downloaded caches"
assert_eq "$vm/claudevm.bundle/rootfs.img" "$(grep -F "$vm" <<<"$CONF_PATHS")" \
    "Claude VM rule covers only the base image"
for pattern in .codex .auto-claude worktrees build dist .cache cache; do
    assert_true "catalog does not ship the $pattern pattern" \
        not grep -Fxq "$pattern" <<<"$CONF_PATTERNS"
done
for pattern in node_modules bower_components _build deps .stack-work dist-newstyle \
    CMakeFiles .dart_tool .zig-cache zig-out elm-stuff .godot \
    unplugged .angular .build Carthage vendor bundle bin obj .terraform .terragrunt-cache cdk.out; do
    assert_true "catalog ships the $pattern pattern" \
        grep -Fxq "$pattern" <<<"$CONF_PATTERNS"
done

mkdir -p "$TEST_DIR/no-git" "$HOME/yarn-project/.yarn/cache"
ln -s "$(command -v dirname)" "$TEST_DIR/no-git/dirname"
touch "$HOME/yarn-project/yarn.lock"
PATH="$TEST_DIR/no-git" assert_true "Yarn cache guard fails closed without Git" \
    not pattern_match_allowed cache "$HOME/yarn-project/.yarn/cache"
cat > "$TEST_DIR/no-git/git" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TEST_CALLS"
case "$3" in
    rev-parse) printf 'true\n' ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$TEST_DIR/no-git/git"
: > "$TEST_CALLS"
PATH="$TEST_DIR/no-git" assert_true "Yarn cache guard rejects an unrelated cache" \
    not pattern_match_allowed cache "$HOME/other/cache"
assert_true "Yarn cache guard never invokes Git for unrelated matches" not test -s "$TEST_CALLS"
PATH="$TEST_DIR/no-git" assert_true "Yarn cache guard fails closed if the index cannot be read" \
    not pattern_match_allowed cache "$HOME/yarn-project/.yarn/cache"

printf 'Safety checks passed.\n'
test_summary
