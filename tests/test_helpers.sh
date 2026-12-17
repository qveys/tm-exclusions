#!/usr/bin/env bash
# test_helpers.sh — Shared test utilities for tm-exclusions smoke tests
# Source this file from test scripts.

set -euo pipefail

# Path to the main script under test
SCRIPT_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}/.." >/dev/null 2>&1 && pwd
)"
# Exported for use by test scripts that source this file
# shellcheck disable=SC2034
ROOT="${SCRIPT_DIR}"
# shellcheck disable=SC2034
TM_EXCLUSIONS="${SCRIPT_DIR}/tm_exclusions.sh"

# Pinned test interpreter: /bin/bash (Bash 3.2 on macOS, which is what the
# project targets; the system bash on Linux, so Linux CI does not check 3.2).
# A newer bash first in PATH never leaks into the suites (see the shim setup
# below). Override with TEST_BASH=/path/to/bash.
# shellcheck disable=SC2034
if [[ -z "${TEST_BASH:-}" ]]; then
    if [[ -x /bin/bash ]]; then
        TEST_BASH=/bin/bash
    else
        TEST_BASH="$(command -v bash)" || exit 1
        [[ "$TEST_BASH" = /* ]] || TEST_BASH="$PWD/$TEST_BASH"
    fi
fi
export TEST_BASH
# A `bash` symlink to the pinned interpreter (scripts/test-shim.sh: per-user
# 700 dir, hard refusal on a planted symlink, foreign owner or wrong mode),
# kept first in PATH so every `bash` the suites or their children start runs
# under TEST_BASH: bare and `VAR=value`-prefixed calls, `env`, `bash -c`
# children, scripts the suites run, hook internals and `#!/usr/bin/env bash`
# fixtures. The Makefile sets this up for `make test`; direct suite runs set
# it up here, aborting when verification fails. Tests that rebuild PATH from
# scratch must keep it first (TEST_SHIM_DIR).
# shellcheck disable=SC2034
_shim_bash="$TEST_BASH"
_shim_want="${TEST_SHIM_DIR:-}"
TEST_SHIM_DIR="$(TEST_BASH="$_shim_bash" TEST_SHIM_DIR="$_shim_want" \
    "$_shim_bash" "$SCRIPT_DIR/scripts/test-shim.sh")" \
    || { printf 'test_helpers.sh: test shim setup failed\n' >&2; exit 1; }
export TEST_SHIM_DIR

# Never open the macOS administrator authorization window from a test run: the
# default route is sudo (stubbed by each suite). tests/test_admin_dialog.sh sets
# TM_EXCLUSIONS_PRIV_ROUTE per run to exercise the other routes with a stub.
export TM_EXCLUSIONS_PRIV_ROUTE="${TM_EXCLUSIONS_PRIV_ROUTE:-sudo}"
case "${PATH}" in
    "${TEST_SHIM_DIR}"|"${TEST_SHIM_DIR}":*) ;;
    *) PATH="${TEST_SHIM_DIR}:${PATH}"; export PATH ;;
esac
# shellcheck disable=SC2016 # expanded by the inner bash
printf 'test shell: %s; test interpreter: %s (%s)\n' \
    "$BASH_VERSION" "$TEST_BASH" "$("$TEST_BASH" -c 'echo $BASH_VERSION')" >&2

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# Colors (if terminal supports them)
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    NC='\033[0m'
else
    RED=''
    GREEN=''
    # shellcheck disable=SC2034
    YELLOW=''
    NC=''
fi

# Assert that a command exits with the expected code
# Usage: assert_exit_code <expected_code> <description> <command> [args...]
assert_exit_code() {
    local expected="$1"
    local desc="$2"
    shift 2
    TESTS_RUN=$((TESTS_RUN + 1))

    local actual=0
    "$@" >/dev/null 2>&1 || actual=$?

    if [[ "${actual}" -eq "${expected}" ]]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "${GREEN}  PASS${NC} %s\n" "$desc"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} %s (expected exit %d, got %d)\n" "$desc" "$expected" "$actual"
    fi
}

# Assert that command output contains a string
# Usage: assert_output_contains <expected_string> <description> <command> [args...]
assert_output_contains() {
    local expected="$1"
    local desc="$2"
    shift 2
    TESTS_RUN=$((TESTS_RUN + 1))

    local output
    output="$("$@" 2>&1)" || true

    if grep -q -- "$expected" <<<"$output"; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "${GREEN}  PASS${NC} %s\n" "$desc"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} %s (output did not contain '%s')\n" "$desc" "$expected"
        printf "    Output was: %s\n" "$output"
    fi
}

# Assert that command output does NOT contain a string
# Usage: assert_output_not_contains <unexpected_string> <description> <command> [args...]
assert_output_not_contains() {
    local unexpected="$1"
    local desc="$2"
    shift 2
    TESTS_RUN=$((TESTS_RUN + 1))

    local output
    output="$("$@" 2>&1)" || true

    if grep -q -- "$unexpected" <<<"$output"; then
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} %s (output contained '%s')\n" "$desc" "$unexpected"
    else
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "${GREEN}  PASS${NC} %s\n" "$desc"
    fi
}

# Write the CLI's functions (everything but the trailing `main "$@"` call) to a
# file, to be sourced by the caller. Never `source <(...)`: under Bash 3.2
# (stock macOS) that returns 0 without defining anything, a silent false green.
# Usage: write_functions_file <dest_file> [script]   (script defaults to the CLI)
write_functions_file() {
    sed '/^main /d' "${2:-$TM_EXCLUSIONS}" > "$1"
}

# Fail the whole suite unless every named function is defined (call it right
# after sourcing, so a load that silently did nothing cannot go unnoticed).
# Usage: require_functions <name>...
require_functions() {
    local fn
    for fn in "$@"; do
        if ! declare -F "$fn" >/dev/null 2>&1; then
            echo "FAIL: function $fn is not defined (script load failed silently?)" >&2
            exit 1
        fi
    done
}

# Record a block of assertions that cannot run in this environment (for example
# permission checks as root). The line is printed where the block would run and
# the count appears in the summary, so a skip is never silent.
# Usage: test_skip <reason> <description>
test_skip() {
    TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    printf "${YELLOW}  SKIP${NC} (%s) %s\n" "$1" "$2"
}

# Print test summary and exit with appropriate code. A suite that ran no
# assertion proves nothing, so it fails.
test_summary() {
    echo ""
    echo "========================================"
    printf "Tests run: %d  Passed: ${GREEN}%d${NC}  Failed: ${RED}%d${NC}\n" \
        "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_FAILED"
    if [[ "${TESTS_SKIPPED}" -gt 0 ]]; then
        printf "Skipped blocks: ${YELLOW}%d${NC} (see the SKIP lines above)\n" "$TESTS_SKIPPED"
    fi
    echo "========================================"

    if [[ "${TESTS_RUN}" -eq 0 ]]; then
        echo "FAIL: no assertion was executed (suite did not load or run anything)" >&2
        exit 1
    fi
    if [[ "${TESTS_FAILED}" -gt 0 ]]; then
        exit 1
    fi
    exit 0
}

# Run the CLI under test, clearing the recorded stub calls first.
# Usage: run_cli <expected_exit_code> <log_file> [args...]
run_cli() {
    local expected="$1"
    local log_file="$2"
    shift 2
    [[ -n "${TEST_CALLS:-}" ]] && : > "$TEST_CALLS"
    local actual=0
    bash "$TM_EXCLUSIONS" "$@" > "$log_file" 2>&1 || actual=$?
    TESTS_RUN=$((TESTS_RUN + 1))
    if [[ "$actual" -ne "$expected" ]]; then
        cat "$log_file" >&2
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} CLI exit %d (expected %d): %s\n" "$actual" "$expected" "$*"
        return 1
    fi
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf "${GREEN}  PASS${NC} CLI exit %d: %s\n" "$expected" "$*"
    return 0
}

# Assert a file contains a literal string
# Usage: assert_file_contains <file> <expected_string> <description>
assert_file_contains() {
    local file="$1"
    local expected="$2"
    local desc="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if [[ -f "$file" ]] && grep -Fq -- "$expected" "$file"; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "${GREEN}  PASS${NC} %s\n" "$desc"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} %s (missing '%s')\n" "$desc" "$expected"
        [[ -f "$file" ]] && tail -n 40 "$file" >&2
    fi
}

# Assert a file does NOT contain a regular expression
# Usage: assert_file_lacks_regex <file> <regex> <description>
assert_file_lacks_regex() {
    local file="$1"
    local pattern="$2"
    local desc="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if [[ -f "$file" ]] && grep -Eq -- "$pattern" "$file"; then
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} %s (unexpected '%s')\n" "$desc" "$pattern"
    else
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "${GREEN}  PASS${NC} %s\n" "$desc"
    fi
}

# Assert two values are equal
# Usage: assert_eq <expected> <actual> <description>
assert_eq() {
    local expected="$1"
    local actual="$2"
    local desc="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if [[ "$expected" = "$actual" ]]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "${GREEN}  PASS${NC} %s\n" "$desc"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} %s (expected '%s', got '%s')\n" "$desc" "$expected" "$actual"
    fi
}

# Assert that a shell predicate succeeds
# Usage: assert_true <description> <command> [args...]
assert_true() {
    local desc="$1"
    shift
    TESTS_RUN=$((TESTS_RUN + 1))
    if "$@"; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        printf "${GREEN}  PASS${NC} %s\n" "$desc"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf "${RED}  FAIL${NC} %s\n" "$desc"
    fi
}

# Invert a predicate for assert_true: not <command> [args...]
not() {
    "$@" && return 1
    return 0
}
