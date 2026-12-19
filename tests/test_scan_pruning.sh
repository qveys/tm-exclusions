#!/usr/bin/env bash
# test_scan_pruning.sh — Real traversal pruning of the dynamic scan (issue #13).
#
# Proves, on a generated tree under a temporary HOME, that:
#   * parity: the pruned scan produces exactly the same tmutil calls (same
#     paths, same order) as the unpruned traversal (TM_EXCLUSIONS_NO_SCAN_PRUNE=1),
#     in apply and --uninstall modes, with and without `keep` rules;
#   * pruning: directories under a prune zone (layer 1), under a known static
#     exclusion (layer 2) and below an unconditional match (layer 3) are never
#     visited by find, while guarded patterns (`target` without a build file),
#     --uninstall and `keep` rules keep the traversal they need.
# A wrapper `find` records every directory the traversal visits (an -exec
# clause evaluated before the real expression), so the assertions are about
# traversal cost, not just about final results. tmutil is always a stub.
set -euo pipefail

SCAN_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${SCAN_DIR}/test_helpers.sh"

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/bin"
export TM_EXCLUSIONS_SKIP_INVENTORY=1 TM_EXCLUSIONS_SKIP_DU=1
export TM_EXCLUSIONS_REPORT="$TEST_DIR/report"
export TEST_CALLS="$TEST_DIR/calls"
export VISITED="$TEST_DIR/visited"
export LANG=C LC_ALL=C
unset TM_EXCLUSIONS_EXTRA_CONF TM_EXCLUSIONS_REPORT_DESKTOP TM_EXCLUSIONS_LOCALES_DIR
unset TM_EXCLUSIONS_DEFAULT_CONF TM_EXCLUSIONS_NO_SCAN_PRUNE

cat > "$TEST_DIR/bin/tmutil" <<'STUB'
#!/bin/sh
printf '%s %s\n' "$1" "$2" >> "$TEST_CALLS"
if [ "$1" = isexcluded ]; then
    if [ "${TEST_STUB_EXCLUDED:-0}" = "1" ] && [ "$2" != "${TEST_STUB_INCLUDED_PATH:-}" ]; then
        printf '[Excluded] %s\n' "$2"
    else
        printf '[Included] %s\n' "$2"
    fi
fi
exit 0
STUB
cat > "$TEST_DIR/bin/brew" <<'STUB'
#!/bin/sh
exit 0
STUB
cat > "$TEST_DIR/bin/sudo" <<'STUB'
#!/bin/sh
case "$1" in
    -n|-v) exit 0 ;;
    tmutil) shift; exec tmutil "$@" ;;
    *) exit 1 ;;
esac
STUB
# Visit-recording find: `find ROOT -maxdepth N EXPR...` becomes
# `find ROOT -maxdepth N ( -type d -exec <log> {} + ! -type d ) -o ( EXPR )`.
# The first clause logs every directory find evaluates and is always false, so
# the real expression (and its -prune decisions) runs unchanged afterwards.
cat > "$TEST_DIR/bin/find" <<'STUB'
#!/bin/sh
root="$1"; depth_flag="$2"; depth="$3"; shift 3
# The -exec clause disables find's implicit -print, so add it back for
# expressions (e.g. the pre-#13 one) that rely on it.
for a in "$@"; do
    if [ "$a" = -print ]; then
        exec /usr/bin/find "$root" "$depth_flag" "$depth" \
            '(' -type d -exec sh -c 'printf "%s\n" "$@" >> "$VISITED"' sh '{}' + ! -type d ')' \
            -o '(' "$@" ')'
    fi
done
exec /usr/bin/find "$root" "$depth_flag" "$depth" \
    '(' -type d -exec sh -c 'printf "%s\n" "$@" >> "$VISITED"' sh '{}' + ! -type d ')' \
    -o '(' "$@" ')' -print
STUB
chmod +x "$TEST_DIR/bin/"*
export PATH="$TEST_DIR/bin:$PATH"

BASH32="$TEST_BASH"

# build_tree HOME — one fixed shape exercising every pruning layer.
build_tree() {
    local h="$1"
    mkdir -p "$h/.config/tm_exclusions"
    # layer 1: prune zones (one with glob metacharacters in its name)
    mkdir -p "$h/zone/a/node_modules/deep" "$h/zo*ne[1]/b/node_modules/deep"
    mkdir -p "$h/zone-sibling/node_modules"
    # layer 2: static exclusion with nested matches and deep dirs
    mkdir -p "$h/staticdir/p/node_modules/q" "$h/staticdir/deep/er"
    # layer 3: unconditional match with nested matches below it
    mkdir -p "$h/proj/node_modules/.pnpm/a/node_modules/b/c"
    mkdir -p "$h/proj/src/lib"
    # guarded pattern: target with a build file is excluded, descendants covered
    mkdir -p "$h/cargo/target/debug/node_modules"
    touch "$h/cargo/Cargo.toml"
    # guarded pattern: target WITHOUT a build file is not excluded, so a match
    # below it must still be discovered
    mkdir -p "$h/nocargo/target/inner/node_modules/nested"
    # ordinary project dir with spaces
    mkdir -p "$h/my proj/node_modules"
}

write_conf() {
    cat > "$1" <<'CONF'
# generated for test_scan_pruning
path|$HOME/staticdir|static rule
pattern|node_modules|Node modules
pattern|target|rust target
prune|$HOME/zone|prune zone
prune|$HOME/zo*ne[1]|prune zone with glob characters
CONF
}

reset_logs() { : > "$TEST_CALLS"; : > "$VISITED"; }

assert_files_equal() {
    local exp="$1" act="$2" desc="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if diff -u "$exp" "$act" > "$TEST_DIR/last_diff" 2>&1; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "${GREEN}  PASS${NC} %s\n" "$desc"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} %s\n" "$desc"
        sed 's/^/    /' "$TEST_DIR/last_diff" >&2
    fi
}

# run_scan HOME CONF LABEL BASH-BINARY NOPRUNE [extra args...]
# Leaves tmutil mutation calls in $TEST_DIR/calls.LABEL and visited dirs in
# $TEST_DIR/visited.LABEL.
run_scan() {
    local h="$1" conf="$2" label="$3" shbin="$4" noprune="$5"
    shift 5
    reset_logs
    env HOME="$h" TM_EXCLUSIONS_DEFAULT_CONF="$conf" \
        TM_EXCLUSIONS_NO_SCAN_PRUNE="$noprune" "$shbin" "$TM_EXCLUSIONS" -q "$@" \
        > "$TEST_DIR/out.$label" 2>&1
    grep -E '^(addexclusion|removeexclusion) ' "$TEST_CALLS" > "$TEST_DIR/calls.$label" || true
    sort -u "$VISITED" > "$TEST_DIR/visited.$label"
    cp "$TM_EXCLUSIONS_REPORT" "$TEST_DIR/report.$label" 2>/dev/null || : > "$TEST_DIR/report.$label"
}

echo "tm-exclusions scan pruning tests (#13)"
echo "========================================"

H="$TEST_DIR/home"
CONF="$TEST_DIR/default.conf"
build_tree "$H"
write_conf "$CONF"

# ---------------------------------------------------------------------------
# Apply mode: parity and layers 1-3
# ---------------------------------------------------------------------------
echo ""
echo "--- Apply mode (all three layers) ---"

run_scan "$H" "$CONF" apply_full "$BASH32" 1
run_scan "$H" "$CONF" apply_pruned "$BASH32" 0

assert_true "unpruned reference run excluded something" \
    test -s "$TEST_DIR/calls.apply_full"
assert_files_equal "$TEST_DIR/calls.apply_full" "$TEST_DIR/calls.apply_pruned" \
    "parity: pruned scan issues the same tmutil calls, same order, as the full traversal"

assert_true "reference traversal visits the prune zone contents" \
    grep -qxF "$H/zone/a/node_modules" "$TEST_DIR/visited.apply_full"
# shellcheck disable=SC2016
assert_true "layer 1: nothing below a prune zone is visited" \
    bash -c '! grep -qE "^'"$H"'/zone/" "$1"' _ "$TEST_DIR/visited.apply_pruned"
assert_true "reference traversal visits the glob-named prune zone contents" \
    grep -qxF "$H/zo*ne[1]/b/node_modules" "$TEST_DIR/visited.apply_full"
# shellcheck disable=SC2016
assert_true "layer 1: zone with glob characters is pruned (not mistaken for a pattern)" \
    bash -c '! grep -qF -e "'"$H"'/zo*ne[1]/" "$1"' _ "$TEST_DIR/visited.apply_pruned"
assert_true "layer 1: the zone root itself is reported as PRUNE" \
    grep -qF "PRUNE  $H/zone (scan skipped, not an exclusion)" "$TEST_DIR/report.apply_pruned"
assert_true "prune decisions have their own category" \
    grep -qxF "── Prune zones ──" "$TEST_DIR/report.apply_pruned"
assert_true "prune counter matches the number of PRUNE detail lines" \
    grep -qxF "Prune zones: $(grep -c '^PRUNE ' "$TEST_DIR/report.apply_pruned")" "$TEST_DIR/report.apply_pruned"
# shellcheck disable=SC2016
assert_true "layer 2: nothing below a static exclusion is visited" \
    bash -c '! grep -qE "^'"$H"'/staticdir/" "$1"' _ "$TEST_DIR/visited.apply_pruned"
assert_true "reference traversal visits below the static exclusion" \
    grep -qxF "$H/staticdir/p/node_modules" "$TEST_DIR/visited.apply_full"
assert_true "layer 3: a matched node_modules is visited (it is the match)" \
    grep -qxF "$H/proj/node_modules" "$TEST_DIR/visited.apply_pruned"
# shellcheck disable=SC2016
assert_true "layer 3: nothing below a matched node_modules is visited" \
    bash -c '! grep -qE "^'"$H"'/proj/node_modules/" "$1"' _ "$TEST_DIR/visited.apply_pruned"
assert_true "reference traversal visits below a matched node_modules" \
    grep -qxF "$H/proj/node_modules/.pnpm/a/node_modules" "$TEST_DIR/visited.apply_full"
assert_true "guarded pattern: below an unconfirmed target/ the traversal continues" \
    grep -qxF "$H/nocargo/target/inner/node_modules" "$TEST_DIR/visited.apply_pruned"
assert_true "guarded pattern: node_modules below a rejected target/ is still excluded" \
    grep -qxF "addexclusion $H/nocargo/target/inner/node_modules" "$TEST_DIR/calls.apply_pruned"
assert_true "ordinary directories are still visited" \
    grep -qxF "$H/proj/src/lib" "$TEST_DIR/visited.apply_pruned"

FULL_N="$(grep -c . "$TEST_DIR/visited.apply_full")"
PRUNED_N="$(grep -c . "$TEST_DIR/visited.apply_pruned")"
echo "  info: directories visited, full traversal=$FULL_N pruned=$PRUNED_N"
assert_true "pruned traversal visits strictly fewer directories ($PRUNED_N < $FULL_N)" \
    test "$PRUNED_N" -lt "$FULL_N"

# ---------------------------------------------------------------------------
# A trailing slash denotes the same zone for both traversals. A sibling
# sharing the same prefix must still be scanned and excluded normally.
sed 's|/zone|/zone///|' "$CONF" > "$TEST_DIR/slash.conf"
for no_prune in 0 1; do
    run_scan "$H" "$TEST_DIR/slash.conf" "slash$no_prune" "$BASH32" "$no_prune"
    assert_file_lacks_regex "$TEST_DIR/calls.slash$no_prune" '/zone/' \
        "zone with trailing slashes is respected (no_prune=$no_prune)"
    assert_file_contains "$TEST_DIR/calls.slash$no_prune" "addexclusion $H/zone-sibling/node_modules" \
        "zone with trailing slashes leaves its sibling alone (no_prune=$no_prune)"
done

# --uninstall: layers 2 and 3 are off (every nested exclusion must be found)
# ---------------------------------------------------------------------------
echo ""
echo "--- Uninstall mode (only layer 1) ---"

export TEST_STUB_EXCLUDED=1
run_scan "$H" "$CONF" un_full "$BASH32" 1 --uninstall
run_scan "$H" "$CONF" un_pruned "$BASH32" 0 --uninstall
unset TEST_STUB_EXCLUDED

assert_true "uninstall: reference run removed exclusions" \
    test -s "$TEST_DIR/calls.un_full"
assert_files_equal "$TEST_DIR/calls.un_full" "$TEST_DIR/calls.un_pruned" \
    "parity (uninstall): same tmutil calls, same order, with and without pruning"
assert_true "uninstall: nested matches below node_modules are still visited" \
    grep -qxF "$H/proj/node_modules/.pnpm/a/node_modules" "$TEST_DIR/visited.un_pruned"
assert_true "uninstall: directories below a static rule are still visited" \
    grep -qxF "$H/staticdir/p/node_modules" "$TEST_DIR/visited.un_pruned"
# shellcheck disable=SC2016
assert_true "uninstall: prune zones stay pruned" \
    bash -c '! grep -qE "^'"$H"'/zone/" "$1"' _ "$TEST_DIR/visited.un_pruned"

for report_mode in apply_full apply_pruned un_full un_pruned; do
    prune_report="$TEST_DIR/report.$report_mode"
    assert_true "$report_mode: prune counter agrees with emitted decisions" \
        grep -qxF "Prune zones: $(grep -c '^PRUNE ' "$prune_report")" "$prune_report"
    assert_file_contains "$prune_report" '── Prune zones ──' \
        "$report_mode: prune category is independent of scan mode"
    assert_file_lacks_regex "$prune_report" '^SKIP .*/zone(/| )' \
        "$report_mode: prune decisions never use SKIP"
done
assert_file_contains "$TEST_DIR/report.apply_full" \
    "PRUNE  $H/zone/a/node_modules (scan skipped, not an exclusion)" \
    "full traversal uses PRUNE for a match below a zone"
assert_file_contains "$TEST_DIR/report.apply_full" "prune|$H/zone |" \
    "full traversal keeps the covering prune rule context"

# ---------------------------------------------------------------------------
# keep rules: layer 3 must stay off (a keep decides per match), parity holds
# ---------------------------------------------------------------------------
echo ""
echo "--- keep rules (layer 3 off) ---"

KH="$TEST_DIR/keephome"
build_tree "$KH"
KCONF="$TEST_DIR/keep.conf"
# shellcheck disable=SC2016
{ cat "$CONF"; printf 'keep|$HOME/proj/node_modules/.pnpm|keep a nested store\n'; } > "$KCONF"

run_scan "$KH" "$KCONF" keep_full "$BASH32" 1
run_scan "$KH" "$KCONF" keep_pruned "$BASH32" 0

assert_files_equal "$TEST_DIR/calls.keep_full" "$TEST_DIR/calls.keep_pruned" \
    "parity (keep): same tmutil calls, same order, with and without pruning"
assert_true "keep: a protected subtree below a match is still traversed" \
    grep -qxF "$KH/proj/node_modules/.pnpm/a" "$TEST_DIR/visited.keep_pruned"
# shellcheck disable=SC2016
assert_true "keep: layer 1 still prunes zones" \
    bash -c '! grep -qE "^'"$KH"'/zone/" "$1"' _ "$TEST_DIR/visited.keep_pruned"
# shellcheck disable=SC2016
assert_true "keep: the protected path itself is never excluded" \
    bash -c '! grep -qF "'"$KH"'/proj/node_modules/.pnpm" "$1"' _ "$TEST_DIR/calls.keep_pruned"

# ---------------------------------------------------------------------------
# Bash 5 (when available): same parity
# ---------------------------------------------------------------------------
if [[ -x /opt/homebrew/bin/bash ]]; then
    echo ""
    echo "--- Bash 5 parity ---"
    run_scan "$H" "$CONF" b5_pruned /opt/homebrew/bin/bash 0
    assert_files_equal "$TEST_DIR/calls.apply_full" "$TEST_DIR/calls.b5_pruned" \
        "parity (Bash 5): pruned scan equals the full traversal reference"
fi

# ---------------------------------------------------------------------------
# Match guards for `.gradle`, `venv`, `virtualenv`, `Pods` and `.output`: only
# real project caches, environments and build outputs are excluded; the Gradle user home and
# look-alike source directories stay in backups.
# ---------------------------------------------------------------------------
echo ""
echo "--- Match guards: .gradle, venv, virtualenv, Pods, .output ---"

G_HOME="$TEST_DIR/g"
G_CONF="$TEST_DIR/g.conf"
mkdir -p "$G_HOME/.config/tm_exclusions"
cat > "$G_CONF" <<'CONF'
path|$HOME/.gradle/caches|Gradle cache
pattern|.gradle|Gradle project cache
pattern|venv|Python virtual environment
pattern|virtualenv|Python virtual environment (alt)
pattern|Pods|CocoaPods dependencies
pattern|.output|Build output (Nuxt/Nitro)
CONF
# Gradle user home: credentials and init scripts next to regenerable caches.
# $HOME itself looks like a Gradle project (wrapper at its root): ~/.gradle
# must still never be excluded as a whole.
mkdir -p "$G_HOME/.gradle/caches" "$G_HOME/.gradle/init.d"
touch "$G_HOME/.gradle/gradle.properties" "$G_HOME/gradlew"
# Project caches, one per recognised sibling file.
mkdir -p "$G_HOME/app-build/.gradle" "$G_HOME/app-build-kts/.gradle" \
    "$G_HOME/app-settings/.gradle" "$G_HOME/app-settings-kts/.gradle" \
    "$G_HOME/app-wrapper/.gradle"
touch "$G_HOME/app-build/build.gradle" "$G_HOME/app-build-kts/build.gradle.kts" \
    "$G_HOME/app-settings/settings.gradle" "$G_HOME/app-settings-kts/settings.gradle.kts" \
    "$G_HOME/app-wrapper/gradlew"
# A `.gradle` directory outside any Gradle project.
mkdir -p "$G_HOME/notes/.gradle"
# Real environments (pyvenv.cfg, legacy bin/activate) and look-alikes.
mkdir -p "$G_HOME/py/venv" "$G_HOME/legacy/virtualenv/bin" \
    "$G_HOME/cpython/Lib/venv" "$G_HOME/omz/plugins/virtualenv"
touch "$G_HOME/py/venv/pyvenv.cfg" "$G_HOME/legacy/virtualenv/bin/activate" \
    "$G_HOME/cpython/Lib/venv/__init__.py" \
    "$G_HOME/omz/plugins/virtualenv/virtualenv.plugin.zsh"
# CocoaPods install next to its Podfile vs a folder that is merely named Pods;
# Nuxt/Nitro output (a Nitro build marker inside .output) vs an npm project
# whose .output holds user data, vs a stray .output directory.
mkdir -p "$G_HOME/ios/Pods" "$G_HOME/music/Pods" "$G_HOME/web/.output" \
    "$G_HOME/logs/.output" "$G_HOME/npm-web/.output"
touch "$G_HOME/ios/Podfile" "$G_HOME/web/package.json" \
    "$G_HOME/web/.output/nitro.json" "$G_HOME/npm-web/package.json" \
    "$G_HOME/npm-web/.output/data.json" "$G_HOME/music/Pods/episode.mp3"

run_scan "$G_HOME" "$G_CONF" guards "$BASH32" 0
sed 's|^\([a-z]*\) .*/g/|\1 |' "$TEST_DIR/calls.guards" | LC_ALL=C sort > "$TEST_DIR/guards_actual"
cat > "$TEST_DIR/guards_expected" <<'EOF'
addexclusion .gradle/caches
addexclusion app-build-kts/.gradle
addexclusion app-build/.gradle
addexclusion app-settings-kts/.gradle
addexclusion app-settings/.gradle
addexclusion app-wrapper/.gradle
addexclusion ios/Pods
addexclusion legacy/virtualenv
addexclusion py/venv
addexclusion web/.output
EOF
assert_files_equal "$TEST_DIR/guards_expected" "$TEST_DIR/guards_actual" \
    "guards: project caches, real environments and build outputs only (not ~/.gradle, not look-alikes)"
assert_eq 0 "$(grep -c 'npm-web/.output' "$TEST_DIR/guards_actual" || true)" \
    "guards: an npm project .output without the Nitro marker stays backed up"

# Upgrade: an older catalog excluded ~/.gradle as a whole through the
# unguarded pattern. The retired parent exclusion is dropped...
TEST_STUB_EXCLUDED=1 run_scan "$G_HOME" "$G_CONF" guards_retired "$BASH32" 0
sed 's|^\([a-z]*\) .*/g/|\1 |' "$TEST_DIR/calls.guards_retired" | LC_ALL=C sort > "$TEST_DIR/guards_retired_actual"
printf 'removeexclusion .gradle\n' > "$TEST_DIR/guards_retired_expected"
assert_files_equal "$TEST_DIR/guards_retired_expected" "$TEST_DIR/guards_retired_actual" \
    "guards: a leftover ~/.gradle exclusion from an older catalog is dropped"

# Previously excluded AI data roots become eligible for backup on upgrade.
mkdir -p "$G_HOME/.cache/huggingface" "$G_HOME/Library/Application Support/Claude/vm_bundles" \
    "$G_HOME/Library/Application Support/JetBrains/Toolbox/plugins"
TEST_STUB_EXCLUDED=1 run_scan "$G_HOME" "$G_CONF" ai_retired "$BASH32" 0
for retired in ".cache/huggingface" "Library/Application Support/Claude/vm_bundles" \
    "Library/Application Support/JetBrains/Toolbox/plugins"; do
    assert_true "upgrade removes the legacy exclusion on $retired" \
        grep -Fxq "removeexclusion $G_HOME/$retired" "$TEST_DIR/calls.ai_retired"
done
rmdir "$G_HOME/Library/Application Support/JetBrains/Toolbox/plugins" \
    "$G_HOME/Library/Application Support/JetBrains/Toolbox" \
    "$G_HOME/Library/Application Support/JetBrains" \
    "$G_HOME/.cache/huggingface" "$G_HOME/Library/Application Support/Claude/vm_bundles"

# ...unless the user excludes ~/.gradle on purpose with their own path rule.
cat > "$G_HOME/.config/tm_exclusions/custom.conf" <<'CONF'
path|$HOME/.gradle|whole Gradle user home, on purpose
CONF
TEST_STUB_EXCLUDED=1 run_scan "$G_HOME" "$G_CONF" guards_optin "$BASH32" 0
assert_eq 0 "$(grep -c . "$TEST_DIR/calls.guards_optin" || true)" \
    "guards: a user path rule on ~/.gradle keeps its exclusion (no removal)"

# Same rule written with a trailing slash: no remove/add ping-pong.
cat > "$G_HOME/.config/tm_exclusions/custom.conf" <<'CONF'
path|$HOME/.gradle/|whole Gradle user home, trailing slash
CONF
TEST_STUB_EXCLUDED=1 run_scan "$G_HOME" "$G_CONF" guards_optin_slash "$BASH32" 0
assert_eq 0 "$(grep -c . "$TEST_DIR/calls.guards_optin_slash" || true)" \
    "guards: a user path rule with a trailing slash also keeps the exclusion"

# A keep rule below ~/.gradle must not block dropping the retired parent
# exclusion: that removal is what puts the kept file back in backups. The run
# exits non-zero here (the all-excluded stub makes check_keeps report the keep).
cat > "$G_HOME/.config/tm_exclusions/custom.conf" <<'CONF'
keep|$HOME/.gradle/gradle.properties|signing credentials
CONF
reset_logs
env HOME="$G_HOME" TM_EXCLUSIONS_DEFAULT_CONF="$G_CONF" TEST_STUB_EXCLUDED=1 \
    "$BASH32" "$TM_EXCLUSIONS" -q > "$TEST_DIR/out.guards_keep" 2>&1 || true
assert_eq 1 "$(grep -c '^removeexclusion .*/g/\.gradle$' "$TEST_CALLS" || true)" \
    "guards: a keep rule below ~/.gradle does not block dropping the retired parent"
rm -f "$G_HOME/.config/tm_exclusions/custom.conf"

# --uninstall ignores the new guards: earlier versions excluded every match,
# so look-alikes and non-project .gradle directories must be reachable.
TEST_STUB_EXCLUDED=1 run_scan "$G_HOME" "$G_CONF" guards_uninstall "$BASH32" 0 --uninstall
sed 's|^\([a-z]*\) .*/g/|\1 |' "$TEST_DIR/calls.guards_uninstall" | LC_ALL=C sort -u > "$TEST_DIR/guards_uninstall_actual"
for lookalike in .gradle notes/.gradle cpython/Lib/venv omz/plugins/virtualenv py/venv app-build/.gradle \
    music/Pods logs/.output ios/Pods npm-web/.output web/.output; do
    assert_true "guards: --uninstall removes the exclusion on $lookalike" \
        grep -Fxq "removeexclusion $lookalike" "$TEST_DIR/guards_uninstall_actual"
done
assert_eq 0 "$(grep -c '^addexclusion ' "$TEST_DIR/guards_uninstall_actual" || true)" \
    "guards: --uninstall adds nothing"

# ---------------------------------------------------------------------------
# Exercise the shipped rules in a dry run with traversal pruning enabled.
echo ""
echo "--- Default catalog: generated project directories ---"

CATALOG_HOME="$TEST_DIR/catalog"
CATALOG_CONF="$ROOT/config/default.conf"
mkdir -p "$CATALOG_HOME/.nuget/"{packages,NuGet} \
    "$CATALOG_HOME/mix/"{_build,deps} "$CATALOG_HOME/mix-no-lock/deps" \
    "$CATALOG_HOME/docs/_build" "$CATALOG_HOME/lib/deps" \
    "$CATALOG_HOME/haskell/"{.stack-work,dist-newstyle} "$CATALOG_HOME/web/bower_components" \
    "$CATALOG_HOME/cmake/cmake-build-debug/"{CMakeFiles,assets} \
    "$CATALOG_HOME/cmake/source/CMakeFiles" "$CATALOG_HOME/cmake/fake/"{CMakeFiles,CMakeCache.txt} \
    "$CATALOG_HOME/dart/.dart_tool" "$CATALOG_HOME/flutter/.dart_tool" \
    "$CATALOG_HOME/dart-no-config/.dart_tool/node_modules" "$CATALOG_HOME/dart-no-manifest/.dart_tool" \
    "$CATALOG_HOME/zig/"{.zig-cache,zig-out} "$CATALOG_HOME/elm/elm-stuff" "$CATALOG_HOME/godot/.godot" \
    "$CATALOG_HOME/lookalikes/"{.zig-cache,zig-out,elm-stuff,.godot,build.zig,elm.json,project.godot} \
    "$CATALOG_HOME/Library/game/.godot" "$CATALOG_HOME/Game.app/Contents/Resources/game/.godot"
touch "$CATALOG_HOME/.nuget/NuGet/NuGet.Config" "$CATALOG_HOME/mix/"{mix.exs,mix.lock} \
    "$CATALOG_HOME/mix-no-lock/mix.exs" "$CATALOG_HOME/lib/mix.lock" \
    "$CATALOG_HOME/cmake/cmake-build-debug/"{CMakeCache.txt,assets/notes.txt} \
    "$CATALOG_HOME/cmake/source/CMakeLists.txt" \
    "$CATALOG_HOME/dart/"{pubspec.yaml,pubspec.lock,.dart_tool/package_config.json,main.dart} \
    "$CATALOG_HOME/flutter/"{pubspec.yaml,.dart_tool/package_config.json} \
    "$CATALOG_HOME/dart-no-config/pubspec.yaml" "$CATALOG_HOME/dart-no-manifest/.dart_tool/package_config.json" \
    "$CATALOG_HOME/zig/build.zig" "$CATALOG_HOME/elm/elm.json" "$CATALOG_HOME/godot/project.godot" \
    "$CATALOG_HOME/Library/game/project.godot" "$CATALOG_HOME/Game.app/Contents/"{Info.plist,Resources/game/project.godot}

reset_logs
HOME="$CATALOG_HOME" TM_EXCLUSIONS_DEFAULT_CONF="$CATALOG_CONF" \
    "$BASH32" "$TM_EXCLUSIONS" --dry-run --trace > "$TEST_DIR/out.catalog" 2> "$TEST_DIR/trace.catalog"
# Compare the complete selection inside HOME, ignoring absolute system rules.
awk -v prefix="WOULD $CATALOG_HOME/" '
    index($0, prefix) == 1 {sub(/ \[.*/, ""); print substr($0, length(prefix) + 1)}
' \
    "$TM_EXCLUSIONS_REPORT" | LC_ALL=C sort \
    > "$TEST_DIR/catalog_actual"
cat > "$TEST_DIR/catalog_expected" <<'EOF'
.nuget/packages
cmake/cmake-build-debug/CMakeFiles
dart-no-config/.dart_tool/node_modules
dart/.dart_tool
elm/elm-stuff
flutter/.dart_tool
godot/.godot
haskell/.stack-work
haskell/dist-newstyle
mix/_build
mix/deps
web/bower_components
zig/.zig-cache
zig/zig-out
EOF
assert_files_equal "$TEST_DIR/catalog_expected" "$TEST_DIR/catalog_actual" \
    "default dry run selects only regenerable subtrees and scans below rejected candidates"
for path in docs/_build lib/deps mix-no-lock/deps; do
    assert_file_contains "$TEST_DIR/trace.catalog" "$path (guard: ${path##*/})" \
        "trace reports a guard skip for $path"
done
for category in Elixir Haskell; do
    assert_file_contains "$TEST_DIR/out.catalog" "══ $category ══" "$category has a console header"
    assert_file_contains "$TM_EXCLUSIONS_REPORT" "── $category ──" "$category has a report header"
done

mkdir -p "$CATALOG_HOME/.config/tm_exclusions"
cat > "$CATALOG_HOME/.config/tm_exclusions/custom.conf" <<'CONF'
keep|$HOME/cmake/cmake-build-debug/CMakeFiles|Preserve CMake files
keep|$HOME/dart/.dart_tool|Preserve Dart tooling data
CONF
run_scan "$CATALOG_HOME" "$CATALOG_CONF" catalog_keep "$BASH32" 0 --dry-run
for path in cmake/cmake-build-debug/CMakeFiles dart/.dart_tool; do
    assert_file_contains "$TEST_DIR/report.catalog_keep" "KEEP  $CATALOG_HOME/$path (protected by keep," \
        "keep protects the eligible $path"
done

rm "$CATALOG_HOME/.config/tm_exclusions/custom.conf" \
    "$CATALOG_HOME/mix/mix.exs" "$CATALOG_HOME/cmake/cmake-build-debug/CMakeCache.txt" \
    "$CATALOG_HOME/dart/.dart_tool/package_config.json" "$CATALOG_HOME/zig/build.zig" \
    "$CATALOG_HOME/elm/elm.json" "$CATALOG_HOME/godot/project.godot"
TEST_STUB_EXCLUDED=1 run_scan "$CATALOG_HOME" "$CATALOG_CONF" catalog_uninstall "$BASH32" 0 --uninstall
for path in mix/_build mix/deps cmake/cmake-build-debug/CMakeFiles dart/.dart_tool \
    zig/.zig-cache zig/zig-out elm/elm-stuff godot/.godot; do
    assert_true "uninstall removes the exclusion on $path after its marker disappears" \
        grep -Fxq "removeexclusion $CATALOG_HOME/$path" "$TEST_DIR/calls.catalog_uninstall"
done

# ---------------------------------------------------------------------------
# prune-pattern: scan-only prune by directory name (issue #235)
# ---------------------------------------------------------------------------
echo ""
echo "--- prune-pattern (scan-only prune by directory name) ---"

NH="$TEST_DIR/namehome"
NCONF="$TEST_DIR/name.conf"
mkdir -p "$NH/.config/tm_exclusions"
mkdir -p "$NH/one/ArchivedWork-a/node_modules/deep" "$NH/two/deeper/ArchivedWork/x/node_modules" \
    "$NH/three/NotArchivedWork/node_modules" "$NH/three/proj/node_modules"
cat > "$NCONF" <<'CONF'
pattern|node_modules|Node modules
prune-pattern|ArchivedWork*|Skip archived project trees
CONF
for no_prune in 0 1; do
    for mode_args in "" "--dry-run" "--report-only"; do
        label="name${no_prune}${mode_args//-/}"
        # shellcheck disable=SC2086
        run_scan "$NH" "$NCONF" "$label" "$BASH32" "$no_prune" $mode_args
        assert_file_lacks_regex "$TEST_DIR/calls.$label" '/ArchivedWork' \
            "prune-pattern: no mutation below either root (no_prune=$no_prune ${mode_args:-apply})"
        assert_file_lacks_regex "$TEST_DIR/report.$label" '^(ADD|WOULD|NEED) .*/ArchivedWork[^/]*/' \
            "prune-pattern: no exclusion candidate below a root (no_prune=$no_prune ${mode_args:-apply})"
    done
done
assert_file_contains "$TEST_DIR/calls.name0" "addexclusion $NH/three/NotArchivedWork/node_modules" \
    "prune-pattern: a similarly named non-match is still scanned"
assert_file_contains "$TEST_DIR/calls.name0" "addexclusion $NH/three/proj/node_modules" \
    "prune-pattern: other matches are unaffected"
assert_files_equal "$TEST_DIR/calls.name1" "$TEST_DIR/calls.name0" \
    "prune-pattern: pruned and full traversals issue the same tmutil calls"
for root in "$NH/one/ArchivedWork-a" "$NH/two/deeper/ArchivedWork"; do
    assert_file_contains "$TEST_DIR/report.name0" "PRUNE  $root (scan skipped, not an exclusion)" \
        "prune-pattern: a prune decision is emitted for $root"
    assert_file_lacks_regex "$TEST_DIR/visited.name0" "^$root/" \
        "prune-pattern: the traversal stops at $root"
done
assert_file_contains "$TEST_DIR/report.name0" "prune-pattern|ArchivedWork*" \
    "prune-pattern: the decision carries its rule provenance"
assert_file_contains "$TEST_DIR/visited.name1" "$NH/one/ArchivedWork-a/node_modules" \
    "prune-pattern: the reference traversal still walks the roots"
export TEST_STUB_EXCLUDED=1
run_scan "$NH" "$NCONF" name_un_full "$BASH32" 1 --uninstall
run_scan "$NH" "$NCONF" name_un_pruned "$BASH32" 0 --uninstall
unset TEST_STUB_EXCLUDED
assert_files_equal "$TEST_DIR/calls.name_un_full" "$TEST_DIR/calls.name_un_pruned" \
    "prune-pattern: uninstall uses the same scope with and without scan pruning"
assert_file_lacks_regex "$TEST_DIR/calls.name_un_pruned" '/ArchivedWork[^/]*/' \
    "prune-pattern: uninstall does not discover exclusions below a root"
assert_file_lacks_regex "$TEST_DIR/visited.name_un_pruned" "^$NH/one/ArchivedWork-a/" \
    "prune-pattern: uninstall traversal stops at the root"

run_scan "$NH" "$NCONF" name_trace "$BASH32" 0 --trace --dry-run
assert_file_lacks_regex "$TEST_DIR/out.name_trace" 'WALK +.*/ArchivedWork[^ /]*/' \
    "prune-pattern: the trace stops at the matching roots"
assert_file_contains "$TEST_DIR/out.name_trace" "$NH/two/deeper/ArchivedWork" \
    "prune-pattern: the trace lists each reached root"

# Both traversals must recognize a prune root even when HOME ends in '/'.
for no_prune in 0 1; do
    label="name_slash$no_prune"
    run_scan "$NH/" "$NCONF" "$label" "$BASH32" "$no_prune" --dry-run
    expected_prune="$NH/one/ArchivedWork-a"
    if [[ "$no_prune" -eq 1 ]]; then expected_prune="$expected_prune/node_modules"; fi
    assert_file_contains "$TEST_DIR/report.$label" "PRUNE  $expected_prune (scan skipped, not an exclusion)" \
        "prune-pattern: records a prune with a trailing slash in HOME (no_prune=$no_prune)"
    assert_file_lacks_regex "$TEST_DIR/report.$label" '^WOULD .*/ArchivedWork[^/]*/' \
        "prune-pattern: skips descendants with a trailing slash in HOME (no_prune=$no_prune)"
    assert_file_contains "$TEST_DIR/report.$label" "WOULD $NH/three/proj/node_modules" \
        "prune-pattern: a match outside the prune tree is still discovered (no_prune=$no_prune)"
done

# Validation rejects empty targets, path separators and dot entries.
printf 'prune-pattern|a/b|nested\nprune-pattern||empty\nprune-pattern|.|dot\nprune-pattern|..|parent\nprune-pattern|ok*|fine\n' > "$TEST_DIR/bad.conf"
# shellcheck disable=SC2016
assert_true "prune-pattern: check-conf fails on invalid lines" \
    bash -c '! bash "$1" "$2" >"$3" 2>&1' _ "$SCAN_DIR/../scripts/check-conf.sh" "$TEST_DIR/bad.conf" "$TEST_DIR/bad.out"
assert_file_contains "$TEST_DIR/bad.out" "bad.conf:1: error: prune-pattern must be a directory name" \
    "prune-pattern: check-conf rejects a path separator"
assert_file_contains "$TEST_DIR/bad.out" "bad.conf:2: error: empty target field for 'prune-pattern'" \
    "prune-pattern: check-conf rejects an empty target"
for line in 3 4; do
    assert_file_contains "$TEST_DIR/bad.out" "bad.conf:$line: error: prune-pattern " \
        "prune-pattern: check-conf rejects the dot entry on line $line"
done
mkdir -p "$TEST_DIR/addhome/.config/tm_exclusions"
: > "$TEST_DIR/addhome/.config/tm_exclusions/custom.conf"
for bad in "a/b" "" . ..; do
    # shellcheck disable=SC2016
    assert_true "prune-pattern: --add rejects '$bad'" \
        bash -c '! HOME="$1" bash "$2" -q --add prune-pattern "$3" reason >/dev/null 2>&1' _ \
            "$TEST_DIR/addhome" "$TM_EXCLUSIONS" "$bad"
done
assert_true "prune-pattern: --add accepts a basename glob" \
    env HOME="$TEST_DIR/addhome" bash "$TM_EXCLUSIONS" -q --add prune-pattern 'Old*' reason
assert_file_contains "$TEST_DIR/addhome/.config/tm_exclusions/custom.conf" "prune-pattern|Old*|reason" \
    "prune-pattern: --add writes the rule"

# shellcheck disable=SC2016
assert_true "prune-pattern: loader rejects invalid targets" \
    bash -c '! HOME="$1" TM_EXCLUSIONS_DEFAULT_CONF="$2" bash "$3" -q --dry-run >/dev/null 2>&1' _ \
        "$TEST_DIR/addhome" "$TEST_DIR/bad.conf" "$TM_EXCLUSIONS"
for line in 3 4; do
    assert_file_contains "$TM_EXCLUSIONS_REPORT" "bad.conf:$line" \
        "prune-pattern: loader rejects the dot entry on line $line"
done

mkdir -p "$TEST_DIR/addhome/~Archive/node_modules" "$TEST_DIR/addhome/\$HOMEArchive/node_modules"
# shellcheck disable=SC2016
for glob in '~Arch*' '$HOMEArch*'; do
    assert_true "prune-pattern: --add accepts the literal glob '$glob'" \
        env HOME="$TEST_DIR/addhome" bash "$TM_EXCLUSIONS" -q --add prune-pattern "$glob" reason
done
assert_true "prune-pattern: check-conf accepts literal globs" \
    bash "$SCAN_DIR/../scripts/check-conf.sh" "$TEST_DIR/addhome/.config/tm_exclusions/custom.conf"
run_scan "$TEST_DIR/addhome" "$NCONF" name_literal "$BASH32" 0 --dry-run
# shellcheck disable=SC2016
for root in '~Archive' '$HOMEArchive'; do
    assert_file_contains "$TEST_DIR/report.name_literal" "PRUNE  $TEST_DIR/addhome/$root (scan skipped, not an exclusion)" \
        "prune-pattern: the loader preserves the literal glob for '$root'"
done

# ---------------------------------------------------------------------------
# Custom markers: verify traversal, mutations and original rule provenance.
echo ""
echo "--- Custom project markers ---"
M_HOME="$TEST_DIR/marker-home"
M_CONF="$M_HOME/.config/tm_exclusions/custom.conf"
M_DEFAULT="$TEST_DIR/marker-default.conf"
mkdir -p "${M_CONF%/*}" "$M_HOME/a [project]/out-1" "$M_HOME/b/out-2" \
    "$M_HOME/c/out-0/sub/out-3" "$M_HOME/d/out-4" "$M_HOME/d/.meson.build" \
    "$M_HOME/e/out-5" "$M_HOME/zone/out-6" "$M_HOME/kept/out-7" "$M_HOME/a [project]/target" \
    "$M_HOME/plain"
touch "$M_HOME/a [project]/.meson.build" "$M_HOME/b/.meson.debug" \
    "$M_HOME/c/out-0/sub/.meson.build" "$M_HOME/zone/.meson.build" "$M_HOME/kept/.meson.build"
ln -s "$M_HOME/b/.meson.debug" "$M_HOME/e/.meson.build"
: > "$M_DEFAULT"
cat > "$M_CONF" <<'CONF'
#@Meson
pattern|plain|Plain match
pattern-if|.meson.*/out-[0-9]|Meson output
pattern-if|.meson.*/targ?t|Still subject to the target guard
prune|$HOME/zone|Pruned output
CONF

run_scan "$M_HOME" "$M_DEFAULT" marker_apply "$BASH32" 0
printf 'addexclusion %s\n' "$M_HOME/a [project]/out-1" "$M_HOME/b/out-2" \
    "$M_HOME/c/out-0/sub/out-3" "$M_HOME/kept/out-7" "$M_HOME/plain" > "$TEST_DIR/marker-expected"
assert_files_equal "$TEST_DIR/marker-expected" "$TEST_DIR/calls.marker_apply" \
    "only eligible candidates and the plain pattern are applied"
assert_true "rejected custom candidate does not prune nested output" \
    grep -Fxq "$M_HOME/c/out-0/sub/out-3" "$TEST_DIR/visited.marker_apply"
assert_file_contains "$TEST_DIR/report.marker_apply" \
    "$M_CONF:3 | pattern-if|.meson.*/out-[0-9] | Meson output" "report preserves custom marker rule provenance"

printf '%s\n' "keep|\$HOME/kept/out-7|Protected output" >> "$M_CONF"
run_scan "$M_HOME" "$M_DEFAULT" marker_keep "$BASH32" 0
assert_file_lacks_regex "$TEST_DIR/calls.marker_keep" '/kept/out-7$' "keep blocks an eligible custom match"

rm "$M_HOME/b/.meson.debug"
# The CLI hands tmutil the physical path of the protected directory (on macOS
# $TMPDIR lives behind /var -> /private/var), and the stub compares it verbatim.
M_KEPT="$(cd -P -- "$M_HOME/kept/out-7" && pwd -P)"
TEST_STUB_EXCLUDED=1 TEST_STUB_INCLUDED_PATH="$M_KEPT" \
    run_scan "$M_HOME" "$M_DEFAULT" marker_uninstall "$BASH32" 0 --uninstall
printf 'removeexclusion %s\n' "$M_HOME/a [project]/out-1" \
    "$M_HOME/c/out-0/sub/out-3" "$M_HOME/plain" > "$TEST_DIR/marker-expected"
assert_files_equal "$TEST_DIR/marker-expected" "$TEST_DIR/calls.marker_uninstall" \
    "uninstall requires a current custom marker and respects protections"

assert_exit_code 0 "CLI accepts a pattern-if rule" env HOME="$M_HOME" \
    "$BASH32" "$TM_EXCLUSIONS" --add pattern-if 'meson.build/meson-out-*' 'Meson CLI rule'
assert_file_contains "$M_CONF" 'pattern-if|meson.build/meson-out-*|Meson CLI rule' \
    "CLI writes both globs literally"
for target in 'marker/sub/out' 'marker/' '/output' '../out' 'marker/..'; do
    assert_exit_code 1 "CLI rejects a malformed pattern-if target: $target" env HOME="$M_HOME" \
        "$BASH32" "$TM_EXCLUSIONS" --add pattern-if "$target" 'invalid target'
done
assert_exit_code 1 "CLI rejects an empty pattern-if reason" env HOME="$M_HOME" \
    "$BASH32" "$TM_EXCLUSIONS" --add pattern-if 'meson.build/meson-out-*' ''

printf '%s\n' 'pattern-if|../out-*|Invalid path' 'pattern-if|meson.build/out-*|' >> "$M_CONF"
assert_exit_code 1 "config loader rejects malformed pattern-if rules" env HOME="$M_HOME" \
    TM_EXCLUSIONS_DEFAULT_CONF="$M_DEFAULT" "$BASH32" "$TM_EXCLUSIONS" --dry-run
assert_file_contains "$TM_EXCLUSIONS_REPORT" "provide a reason. $M_CONF:8" \
    "config loader reports the invalid marker target at its line number"
assert_file_contains "$TM_EXCLUSIONS_REPORT" "provide a reason. $M_CONF:9" \
    "config loader also reports the missing reason"

# ---------------------------------------------------------------------------
# Guard list drift: pattern_is_guarded must name every pattern that
# pattern_match_allowed can reject.
# ---------------------------------------------------------------------------
echo ""
echo "--- Guarded pattern list stays in sync ---"

FN_LABELS="$(awk '
    /^pattern_match_allowed\(\)/ {infn=1; next}
    infn && /^}/ {exit}
    infn && /^    case "\$pat" in/ {incase=1; next}
    incase && /^        \*\)/ {exit}
    incase && /^        [._A-Za-z][._A-Za-z|-]*\)$/ {gsub(/[ )]/, ""); gsub(/\|/, "\n"); print}
' "$TM_EXCLUSIONS" | LC_ALL=C sort | tr '\n' ' ')"
GUARD_LABELS="$(awk '
    /^pattern_is_guarded\(\)/ {infn=1; next}
    infn && /^}/ {exit}
    infn && /\) return 0 ;;/ {sub(/\) return 0 ;;.*/, ""); gsub(/^ +/, ""); gsub(/\|/, "\n"); print}
' "$TM_EXCLUSIONS" | LC_ALL=C sort | tr '\n' ' ')"
assert_eq ".dart_tool .godot .gradle .output .zig-cache CMakeFiles Pods _build deps elm-stuff site-packages target venv virtualenv worktrees zig-out " "$FN_LABELS" \
    "pattern_match_allowed() guards the patterns this test expects"
assert_eq "$FN_LABELS" "$GUARD_LABELS" \
    "pattern_is_guarded() lists exactly the patterns guarded in pattern_match_allowed()"

test_summary
