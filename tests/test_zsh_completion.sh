#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
completion="$root/completions/_tm-exclusions"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Extract option arms from parse_args, including aliases. Discard the wildcard
# for --lang=* and normalize both forms to the same option name.
sed -n '/^parse_args() {/,/^}/p' "$root/tm_exclusions.sh" |
    sed -n 's/^ *\(-[a-z][^)]*\|--[a-z][^)]*\))$/\1/p' |
    tr '|' '\n' | sed 's/=\*$//' | LC_ALL=C sort -u > "$work/parser"
grep -Eo -- '--[a-z][a-z-]*=?|-[a-z][,}]' "$completion" |
    sed 's/[=,}]$//' | LC_ALL=C sort -u > "$work/completion"
test -s "$work/parser"
diff -u "$work/parser" "$work/completion"
echo "  PASS zsh definition covers the CLI parser options and aliases"

mkdir -p "$work/stage"/{bin,share}
prefix="$work/stage/bin"
site_functions="$prefix/../share/zsh/site-functions"
# Skip the hook setup prerequisite so the staged install stays isolated.
export TM_EXCLUSIONS_NO_HOOKS=1
make -C "$root" -o setup install PREFIX="$prefix" SUDO= >/dev/null
cmp "$completion" "$site_functions/_tm-exclusions"
touch "$site_functions/_unrelated"
make -C "$root" uninstall PREFIX="$prefix" SUDO= >/dev/null
test ! -e "$site_functions/_tm-exclusions"
test -f "$site_functions/_unrelated"
echo "  PASS staged install and uninstall manage only the shipped zsh definition"

if command -v zsh >/dev/null 2>&1; then
    touch "$work/target with spaces"
    (cd "$work" && TERM=xterm zsh -f "$root/tests/zsh_completion.zsh" "$completion")
else
    echo "  SKIP interactive zsh completion (zsh is unavailable)"
fi
