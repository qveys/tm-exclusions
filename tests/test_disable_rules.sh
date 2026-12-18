#!/usr/bin/env bash
# test_disable_rules.sh — disable|<kind>:<target>|reason entries (#246): a user
# config file turns off one built-in rule.
#
# Run: bash tests/test_disable_rules.sh

set -euo pipefail

DISABLE_TEST_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${DISABLE_TEST_DIR}/test_helpers.sh"

TEST_HOME="$(mktemp -d)"
trap 'rm -rf "$TEST_HOME"' EXIT

echo "disable rule tests"
echo "========================================"

# Build an isolated HOME with a small built-in catalog and a tmutil stub that
# records its calls and reports the paths listed in $H/excluded as excluded.
# Usage: new_home <name>  (sets H)
new_home() {
    H="$TEST_HOME/$1"
    mkdir -p "$H/bin" "$H/.config/tm_exclusions" "$H/proj/node_modules" "$H/proj/__pycache__" \
        "$H/.npm/_npx" "$H/.cache/other"
    : > "$H/excluded"
    : > "$H/unknown"
    : > "$H/tmutil.calls"
    cat > "$H/catalog.conf" <<CONF
#@Node.js
path|\$HOME/.npm/_npx|npx package cache
path|\$HOME/.cache/other|other cache
pattern|node_modules|Node.js dependencies
#@Python
pattern|__pycache__|Python bytecode
CONF
    cat > "$H/bin/tmutil" <<STUB
#!/bin/sh
echo "\$*" >> "$H/tmutil.calls"
if [ "\$1" = isexcluded ]; then
    if grep -Fxq -- "\$2" "$H/unknown"; then exit 1; fi
    if grep -Fxq -- "\$2" "$H/excluded"; then printf '[Excluded] %s\n' "\$2"; else printf '[Included] %s\n' "\$2"; fi
fi
STUB
    chmod +x "$H/bin/tmutil"
}

# Run the CLI in $H. Usage: run_in_home <rc-var> <args...>; output in $H/out, report in $H/report.
run_in_home() {
    local rc_var="$1" rc=0
    shift
    env HOME="$H" PATH="$H/bin:$PATH" TM_EXCLUSIONS_DEFAULT_CONF="$H/catalog.conf" \
        TM_EXCLUSIONS_REPORT="$H/report" TM_EXCLUSIONS_SKIP_DU=1 \
        ${EXTRA_ENV:+"$EXTRA_ENV"} \
        bash "$TM_EXCLUSIONS" "$@" > "$H/out" 2>&1 || rc=$?
    printf -v "$rc_var" '%s' "$rc"
}

# shellcheck disable=SC2329 # invoked through assert_true
calls_lack() {
    ! grep -Fq -- "$1" "$H/tmutil.calls"
}

# shellcheck disable=SC2329 # invoked through assert_true
calls_lack_line() {
    ! grep -Fxq -- "$1" "$H/tmutil.calls"
}

# True when a "removeexclusion <argument>" line of file $1 gives, evaluated as
# a shell would, exactly one argument equal to path $2 (a report line ends the
# argument at " [" with its config location, the terminal line at the end).
# shellcheck disable=SC2329 # invoked through assert_true
removal_arg_is_safe() {
    local line arg want="$2"
    while IFS= read -r line; do
        arg="${line#*removeexclusion }"
        arg="${arg%% \[*}"
        arg="${arg%)}"
        # shellcheck disable=SC2086,SC2294 # the evaluation is the point
        eval "set -- $arg" 2>/dev/null || continue
        if [[ "$#" -eq 1 && "$1" == "$want" ]]; then return 0; fi
    done <<EOF
$(grep -F -- "removeexclusion " "$1")
EOF
    return 1
}

echo ""
echo "--- Without a disable entry (baseline) ---"
new_home base
RC=0
run_in_home RC
assert_eq 0 "$RC" "baseline apply exits 0"
assert_file_contains "$H/tmutil.calls" "addexclusion $H/proj/node_modules" "baseline excludes node_modules"
assert_file_contains "$H/tmutil.calls" "addexclusion $H/proj/__pycache__" "baseline excludes __pycache__"

echo ""
echo "--- A disabled pattern excludes nothing (apply and dry-run) ---"
new_home pat
printf 'disable|pattern:node_modules|I want node_modules in my backups\n' > "$H/.config/tm_exclusions/custom.conf"
RC=0
run_in_home RC
assert_eq 0 "$RC" "apply with a disabled pattern exits 0"
assert_true "apply: no exclusion for the disabled pattern" calls_lack "addexclusion $H/proj/node_modules"
assert_file_contains "$H/tmutil.calls" "addexclusion $H/proj/__pycache__" "apply: other built-in patterns still apply"
assert_file_contains "$H/tmutil.calls" "addexclusion $H/.npm/_npx" "apply: built-in paths still apply"
assert_file_contains "$H/report" "DISABLED pattern|node_modules" "report lists the disabled pattern"
assert_file_contains "$H/report" "exclusions it already set are not removed" "report explains what disabling means"
assert_file_contains "$H/report" "I want node_modules in my backups" "report shows the user's reason"
assert_file_contains "$H/report" "── Node.js ──" "report groups the disabled rule under its category"
: > "$H/tmutil.calls"
run_in_home RC --dry-run
assert_eq 0 "$RC" "dry-run with a disabled pattern exits 0"
assert_file_lacks_regex "$H/report" "(WOULD|ADD|NEED) +$H/proj/node_modules" "dry-run: no planned exclusion for the disabled pattern"
assert_file_contains "$H/report" "DISABLED pattern|node_modules" "dry-run report lists the disabled pattern"
assert_file_contains "$H/report" "$H/proj/__pycache__" "dry-run still plans the other pattern"

echo ""
echo "--- A disabled path, with an exclusion left over from an earlier run ---"
new_home path
# shellcheck disable=SC2016 # the literal $HOME is expanded by the CLI
printf 'disable|path:$HOME/.npm/_npx|keep the npx cache\n' > "$H/.config/tm_exclusions/custom.conf"
printf '%s\n' "$H/.npm/_npx" > "$H/excluded"
RC=0
run_in_home RC
assert_eq 0 "$RC" "apply with a disabled path exits 0"
assert_true "the disabled path is not added again" calls_lack "addexclusion $H/.npm/_npx"
assert_true "the old exclusion is left alone, not removed" calls_lack "removeexclusion $H/.npm/_npx"
assert_file_contains "$H/report" "DISABLED path|$H/.npm/_npx" "report lists the disabled path rule"
assert_file_contains "$H/report" "DISABLED $H/.npm/_npx (still excluded; its built-in rule is disabled. If no active rule covers it" \
    "report explains the exclusion that is still set"
assert_file_contains "$H/out" "tmutil removeexclusion $H/.npm/_npx" "terminal output gives the removal command"
assert_file_contains "$H/tmutil.calls" "addexclusion $H/.cache/other" "the other built-in path still applies"
run_in_home RC --uninstall
assert_eq 0 "$RC" "uninstall with a disabled path exits 0"
assert_true "uninstall does not touch a disabled rule's exclusion" calls_lack "removeexclusion $H/.npm/_npx"
assert_file_contains "$H/report" "DISABLED $H/.npm/_npx (still excluded; its built-in rule is disabled. If no active rule covers it" \
    "uninstall report explains the exclusion it leaves"

echo ""
echo "--- A path that is not excluded produces no leftover line ---"
new_home notexcl
printf 'disable|path:~/.npm/_npx/|tilde and trailing slash\n' > "$H/.config/tm_exclusions/custom.conf"
RC=0
run_in_home RC
assert_eq 0 "$RC" "~ and trailing-slash spellings match the built-in rule"
assert_true "the disabled path is not excluded" calls_lack "addexclusion $H/.npm/_npx"
assert_file_contains "$H/report" "DISABLED path|$H/.npm/_npx" "the rule is listed as disabled"
assert_file_lacks_regex "$H/report" "still excluded; its built-in rule is disabled" "no leftover line when nothing is excluded"

echo ""
echo "--- A disabled pattern whose matches an earlier run left excluded ---"
for mode_args in "" "--dry-run" "--report-only" "--uninstall"; do
    new_home patexcl
    printf 'disable|pattern:node_modules|keep my dependencies\n' > "$H/.config/tm_exclusions/custom.conf"
    printf '%s\n' "$H/proj/node_modules" > "$H/excluded"
    RC=0
    # shellcheck disable=SC2086 # an empty or single-option string
    run_in_home RC $mode_args
    assert_eq 0 "$RC" "disabled pattern with an old exclusion exits 0 (${mode_args:-apply})"
    assert_file_contains "$H/report" "DISABLED $H/proj/node_modules (still excluded; its built-in rule is disabled. If no active rule covers it" \
        "the existing exclusion is reported (${mode_args:-apply})"
    assert_file_contains "$H/out" "tmutil removeexclusion $H/proj/node_modules" \
        "the terminal gives the removal command (${mode_args:-apply})"
    assert_true "the old exclusion is not removed (${mode_args:-apply})" calls_lack "removeexclusion"
    assert_true "the disabled match is not added (${mode_args:-apply})" calls_lack "addexclusion $H/proj/node_modules"
    assert_file_lacks_regex "$H/report" "DISABLED $H/proj/__pycache__" "an included match is not reported (${mode_args:-apply})"
done
echo "--- ... with no other active pattern, and when nothing is excluded ---"
new_home patonly
printf 'pattern|node_modules|Node.js dependencies\n' > "$H/catalog.conf"
printf 'disable|pattern:node_modules|only rule\n' > "$H/.config/tm_exclusions/custom.conf"
printf '%s\n' "$H/proj/node_modules" > "$H/excluded"
RC=0
run_in_home RC --dry-run
assert_eq 0 "$RC" "the only pattern disabled: dry-run exits 0"
assert_file_contains "$H/report" "DISABLED $H/proj/node_modules (still excluded; its built-in rule is disabled. If no active rule covers it" \
    "reported even when no pattern is left to scan"
assert_true "dry-run only reads statuses" calls_lack "exclusion"
: > "$H/excluded"
run_in_home RC --dry-run
assert_file_contains "$H/report" "DISABLED pattern|node_modules" "the disabled rule is still listed"
assert_file_lacks_regex "$H/report" "still excluded; its built-in rule is disabled" "no leftover line when the match is included"

echo ""
echo "--- The removal advice is conditional when an active rule covers the path ---"
new_home overlap
mkdir -p "$H/proj"
: > "$H/proj/marker"
printf 'pattern|node_modules|Node.js dependencies\n' > "$H/catalog.conf"
printf 'pattern-if|marker/node_modules|active rule\ndisable|pattern:node_modules|disabled built-in\n' > "$H/.config/tm_exclusions/custom.conf"
printf '%s\n' "$H/proj/node_modules" > "$H/excluded"
for lang in en fr; do
    RC=0
    run_in_home RC --dry-run --lang "$lang"
    assert_eq 0 "$RC" "overlap with an active pattern-if: dry-run exits 0 ($lang)"
    if [[ "$lang" = en ]]; then
        assert_file_contains "$H/report" "If no active rule covers it, remove it with: tmutil removeexclusion" "the advice is conditional ($lang)"
        assert_file_lacks_regex "$H/report" "earlier run" "the exclusion is not attributed to an earlier run ($lang)"
    else
        assert_file_contains "$H/report" "Si aucune règle active ne le couvre, le retirer avec : tmutil removeexclusion" "the advice is conditional ($lang)"
    fi
done
assert_file_contains "$H/report" "pattern-if|marker/node_modules" "the active pattern-if rule is still in the report"

echo ""
echo "--- The removal command is shell-safe (spaces, metacharacters) ---"
new_home quoting
mkdir -p "$H/my project/node_modules" "$H/\$(echo DEMO)/node_modules" "$H/a b&c"
# shellcheck disable=SC2016 # the literal $HOME is expanded by the CLI
printf 'path|$HOME/a b&c|odd path cache\npattern|node_modules|Node.js dependencies\n' > "$H/catalog.conf"
# shellcheck disable=SC2016 # the literal $HOME is expanded by the CLI
printf 'disable|pattern:node_modules|keep\ndisable|path:$HOME/a b&c|keep\n' > "$H/.config/tm_exclusions/custom.conf"
printf '%s\n' "$H/my project/node_modules" "$H/\$(echo DEMO)/node_modules" "$H/a b&c" > "$H/excluded"
RC=0
run_in_home RC --dry-run
assert_eq 0 "$RC" "paths with spaces and metacharacters: exits 0"
for quoted_path in "$H/my project/node_modules" "$H/\$(echo DEMO)/node_modules" "$H/a b&c"; do
    assert_true "the report's removal argument is one safe argument: $quoted_path" \
        removal_arg_is_safe "$H/report" "$quoted_path"
    assert_true "the terminal's removal argument is one safe argument: $quoted_path" \
        removal_arg_is_safe "$H/out" "$quoted_path"
done

echo ""
echo "--- A failing traversal or an unreadable status is an error, results kept ---"
new_home failfind
mkdir -p "$H/other/node_modules"
printf 'pattern|node_modules|Node.js dependencies\n' > "$H/catalog.conf"
printf 'disable|pattern:node_modules|keep\n' > "$H/.config/tm_exclusions/custom.conf"
printf '%s\n' "$H/proj/node_modules" > "$H/excluded"
real_find="$(command -v find)"
cat > "$H/bin/find" <<FIND
#!/bin/sh
"$real_find" "\$@"
echo "find: '$H/locked': denied" >&2
exit 1
FIND
chmod +x "$H/bin/find"
RC=0
run_in_home RC --dry-run
assert_file_contains "$H/report" "ERROR Incomplete scan: $H (find: '$H/locked': denied)" \
    "a failed walk is reported with its diagnostic"
assert_file_lacks_regex "$H/report" "Errors: +0" "the error count is not zero"
assert_file_contains "$H/report" "DISABLED $H/proj/node_modules (still excluded; its built-in rule is disabled. If no active rule covers it" \
    "what the walk did list is still reported"
rm -f "$H/bin/find"

new_home unknownstatus
mkdir -p "$H/other/node_modules"
# shellcheck disable=SC2016 # the literal $HOME is expanded by the CLI
printf 'pattern|node_modules|Node.js dependencies\npath|$HOME/.npm/_npx|npx package cache\n' > "$H/catalog.conf"
# shellcheck disable=SC2016 # the literal $HOME is expanded by the CLI
printf 'disable|pattern:node_modules|keep\ndisable|path:$HOME/.npm/_npx|keep\n' > "$H/.config/tm_exclusions/custom.conf"
printf '%s\n' "$H/proj/node_modules" > "$H/excluded"
printf '%s\n' "$H/other/node_modules" "$H/.npm/_npx" > "$H/unknown"
RC=0
run_in_home RC --dry-run
assert_file_contains "$H/report" "ERROR Unable to determine Time Machine exclusion status: $H/other/node_modules" \
    "a pattern match with an unknown status is an error"
assert_file_contains "$H/report" "ERROR Unable to determine Time Machine exclusion status: $H/.npm/_npx" \
    "a path with an unknown status is an error"
assert_file_lacks_regex "$H/report" "Errors: +0" "the unknown statuses are counted"
assert_file_contains "$H/report" "DISABLED $H/proj/node_modules (still excluded; its built-in rule is disabled. If no active rule covers it" \
    "the readable match is still reported"

echo ""
echo "--- A tab in the path, and a match nested in an included match ---"
new_home tabpath
mkdir -p "$H/tab"$'\t'"name/node_modules"
printf 'disable|pattern:node_modules|keep\n' > "$H/.config/tm_exclusions/custom.conf"
printf '%s\n' "$H/tab"$'\t'"name/node_modules" > "$H/excluded"
RC=0
run_in_home RC --dry-run
assert_file_contains "$H/report" "DISABLED $H/tab"$'\t'"name/node_modules (still excluded; its built-in rule is disabled. If no active rule covers it" \
    "the full path with its tab is reported"
assert_true "only the full path is queried, never its first tab field" calls_lack_line "isexcluded $H/tab"

new_home nested
mkdir -p "$H/proj/node_modules/inner/node_modules"
printf 'disable|pattern:node_modules|keep\n' > "$H/.config/tm_exclusions/custom.conf"
printf '%s\n' "$H/proj/node_modules/inner/node_modules" > "$H/excluded"
RC=0
run_in_home RC --dry-run
assert_file_contains "$H/report" "DISABLED $H/proj/node_modules/inner/node_modules (still excluded; its built-in rule is disabled. If no active rule covers it" \
    "an excluded match under an included match is found"
assert_file_lacks_regex "$H/report" "DISABLED $H/proj/node_modules \(still" "the included parent is not reported"

echo ""
echo "--- Several spellings of one disabled target ---"
new_home spell
# shellcheck disable=SC2016 # the literal $HOME is expanded by the CLI
printf 'disable|path:%s/.npm/_npx|absolute\ndisable|path:~/.npm/_npx|tilde\ndisable|path:$HOME/.npm/_npx/|dollar\n' "$H" \
    > "$H/.config/tm_exclusions/custom.conf"
printf 'disable|path:%s/.npm/_npx|extra file\n' "$H" > "$H/extra.conf"
RC=0
EXTRA_ENV="TM_EXCLUSIONS_EXTRA_CONF=$H/extra.conf" run_in_home RC
assert_eq 0 "$RC" "equivalent disables exit 0"
assert_file_lacks_regex "$H/out" "matches no built-in rule" "no false stale warning for any spelling"
assert_file_lacks_regex "$H/report" "WARN  Disable rule" "no stale line in the report"
assert_eq 1 "$(grep -Fc "DISABLED path|$H/.npm/_npx" "$H/report")" "the rule is reported once"
assert_true "the disabled path is not excluded" calls_lack "addexclusion $H/.npm/_npx"

echo ""
echo "--- The stale warning is localized ---"
new_home stalefr
printf 'disable|pattern:no_such_rule|stale\n' > "$H/.config/tm_exclusions/custom.conf"
RC=0
run_in_home RC --lang fr
assert_eq 0 "$RC" "a stale disable does not fail the French run"
assert_file_contains "$H/out" "Attention : la règle disable ne correspond à aucune règle intégrée : pattern:no_such_rule" \
    "French warning prefix"
assert_file_lacks_regex "$H/out" "Warning:" "no English prefix in the French run"

echo ""
echo "--- An absolute spelling accepted by --add passes check-conf ---"
new_home absconf
RC=0
run_in_home RC --add disable path:"$H/.npm/_npx" "absolute spelling"
assert_eq 0 "$RC" "--add disable with an absolute home path exits 0"
CHECK_RC=0
HOME="$H" TM_EXCLUSIONS_DEFAULT_CONF="$H/catalog.conf" bash "$ROOT/scripts/check-conf.sh" \
    "$H/.config/tm_exclusions/custom.conf" > "$H/check.out" 2>&1 || CHECK_RC=$?
assert_eq 0 "$CHECK_RC" "check-conf accepts the file --add produced"

echo ""
echo "--- The extra config file can disable too ---"
new_home extra
printf 'disable|pattern:__pycache__|extra file\n' > "$H/extra.conf"
RC=0
EXTRA_ENV="TM_EXCLUSIONS_EXTRA_CONF=$H/extra.conf" run_in_home RC
assert_eq 0 "$RC" "extra config with a disable exits 0"
assert_true "the pattern disabled from the extra file is not excluded" calls_lack "addexclusion $H/proj/__pycache__"
assert_file_contains "$H/tmutil.calls" "addexclusion $H/proj/node_modules" "other patterns still apply"

echo ""
echo "--- A user rule with the same target is not disabled ---"
new_home mine
printf 'disable|pattern:node_modules|off\npattern|node_modules|my own rule\n' > "$H/.config/tm_exclusions/custom.conf"
RC=0
run_in_home RC
assert_eq 0 "$RC" "disable plus own rule exits 0"
assert_file_contains "$H/tmutil.calls" "addexclusion $H/proj/node_modules" "the user's own pattern still excludes"

echo ""
echo "--- A disable that matches nothing warns and does not stop the run ---"
new_home stale
printf 'disable|pattern:no_such_rule|stale after an upgrade\n' > "$H/.config/tm_exclusions/custom.conf"
RC=0
run_in_home RC
assert_eq 0 "$RC" "a stale disable does not fail the run"
assert_file_contains "$H/out" "Disable rule matches no built-in rule: pattern:no_such_rule" "the warning names the rule"
assert_file_contains "$H/report" "WARN  Disable rule matches no built-in rule" "the report carries the warning"
assert_file_contains "$H/tmutil.calls" "addexclusion $H/proj/node_modules" "built-in rules still apply"

echo ""
echo "--- Invalid disable entries are errors ---"
for bad in 'disable|node_modules|no kind' 'disable|keep:/tmp/x|unknown kind' 'disable|pattern:a/b|slash' \
    'disable|path:relative|relative path' 'disable|pattern:|empty target' \
    'disable|pattern:node_modules|' 'disable|pattern:node_modules'; do
    new_home invalid
    printf '%s\n' "$bad" > "$H/.config/tm_exclusions/custom.conf"
    RC=0
    run_in_home RC
    assert_eq 1 "$RC" "rejected: $bad"
    assert_file_contains "$H/out" "Invalid disable rule" "error message for: $bad"
    assert_eq 0 "$(wc -c < "$H/tmutil.calls" | tr -d ' ')" "nothing is excluded after: $bad"
done

echo ""
echo "--- --add disable ---"
new_home add
RC=0
run_in_home RC --add disable pattern:node_modules "not wanted"
assert_eq 0 "$RC" "--add disable of a built-in pattern exits 0"
assert_file_contains "$H/.config/tm_exclusions/custom.conf" "disable|pattern:node_modules|not wanted" "the rule is appended"
run_in_home RC --add disable pattern:node_modules "not wanted"
assert_eq 0 "$RC" "adding the same disable twice exits 0"
assert_eq 1 "$(grep -Fc 'disable|pattern:node_modules|' "$H/.config/tm_exclusions/custom.conf")" "no duplicate line"
run_in_home RC --add disable pattern:no_such_rule "typo"
assert_eq 1 "$RC" "--add disable of an unknown rule exits 1"
assert_file_contains "$H/out" "Disable rule matches no built-in rule: pattern:no_such_rule" "the error names the rule"
run_in_home RC --lang fr --add disable pattern:no_such_rule "typo"
assert_file_contains "$H/out" "La règle disable ne correspond à aucune règle intégrée" "the French message"
before_add="$(wc -c < "$H/.config/tm_exclusions/custom.conf" | tr -d ' ')"
run_in_home RC --add disable pattern:__pycache__ ""
assert_eq 1 "$RC" "--add disable with an empty reason: exits 1"
assert_file_contains "$H/out" "Invalid disable rule" "the error explains the syntax"
assert_eq "$before_add" "$(wc -c < "$H/.config/tm_exclusions/custom.conf" | tr -d ' ')" "nothing is written without a reason"
run_in_home RC --add disable node_modules "no kind"
assert_eq 1 "$RC" "--add disable without kind: exits 1"
assert_file_contains "$H/out" "Invalid disable rule" "the error explains the syntax"
# shellcheck disable=SC2016 # the literal $HOME is expanded by the CLI
run_in_home RC --add disable path:'$HOME/.npm/_npx' "path"
assert_eq 0 "$RC" "--add disable of a built-in path exits 0"
# shellcheck disable=SC2016 # literal text
assert_file_contains "$H/.config/tm_exclusions/custom.conf" 'disable|path:$HOME/.npm/_npx|path' "the path rule is appended"
run_in_home RC --list
assert_file_contains "$H/out" "disable|pattern:node_modules|not wanted" "--list shows the disable entries"

test_summary
