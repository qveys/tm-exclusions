#!/usr/bin/env bash
# test_label_rules.sh — Tests for the auto-labeling rules (docs/LABELS.md) and
# the way .github/workflows/triage.yml applies them.
#
# The rules are evaluated with node, the runtime the workflow itself uses, so
# the regular expressions behave exactly as they do in GitHub Actions. Without
# node the rule checks are reported as skipped (never silently); the structural
# checks on the workflow always run.
#
# Run: bash tests/test_label_rules.sh

set -euo pipefail

LABEL_TEST_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${LABEL_TEST_DIR}/test_helpers.sh"

LABELS_DOC="${ROOT}/docs/LABELS.md"
TRIAGE="${ROOT}/.github/workflows/triage.yml"

echo "auto-labeling rules tests"
echo "========================================"

echo ""
echo "--- Workflow structure ---"
assert_true "issues are classified only when opened" \
    grep -qF "github.event_name == 'issues' && github.event.action == 'opened'" "$TRIAGE"
assert_true "classifier keeps running when normalize-title is skipped (!cancelled())" \
    grep -qF '!cancelled() &&' "$TRIAGE"
assert_true "workflow honours the group scope field" \
    grep -qF 'group.scope === "title"' "$TRIAGE"

echo ""
echo "--- Rule scopes in docs/LABELS.md ---"
assert_true "Status declares scope title" \
    awk '/"Status": \{/{f=1} f&&/"scope": "title"/{ok=1} f&&/"Priority": \{/{exit} END{exit !ok}' "$LABELS_DOC"
assert_true "Priority declares scope title" \
    awk '/"Priority": \{/{f=1} f&&/"scope": "title"/{ok=1} f&&/"Effort": \{/{exit} END{exit !ok}' "$LABELS_DOC"

echo ""
echo "--- Rule evaluation ---"
if ! command -v node > /dev/null 2>&1; then
    test_skip "node not installed" "status/priority/type rule evaluation"
    test_summary
fi

# classify <title> <body> <Prefix> -> comma-separated matching suffixes.
# Mirrors evaluateGroup() in triage.yml: the haystack is the lower-cased title
# for groups with "scope": "title", else title + body.
classify() {
    # shellcheck disable=SC2016 # the JavaScript program must not be expanded by the shell
    node -e '
const fs = require("fs");
const [doc, title, body, prefix] = process.argv.slice(1);
const md = fs.readFileSync(doc, "utf8");
const s = md.indexOf("<!-- label-rules:start -->");
const e = md.indexOf("<!-- label-rules:end -->");
const cfg = JSON.parse(md.slice(s, e).match(/```json\s*([\s\S]*?)\s*```/i)[1]);
const group = cfg.groups[prefix];
const text = (title + "\n" + body).toLowerCase();
const hay = group.scope === "title" ? title.toLowerCase() : text;
const hits = [];
for (const rule of group.rules) {
  if (rule.patterns.some((p) => new RegExp(p, "im").test(hay))) {
    hits.push(rule.suffix);
    if (group.match === "first") break;
  }
}
process.stdout.write(hits.join(","));
' "$LABELS_DOC" "$1" "$2" "$3"
}

assert_eq "" "$(classify "Adjust matching" "done P0 blocked duplicate" Status)" \
    "body words do not set a status"
assert_eq "" "$(classify "Adjust matching" "done P0 critical" Priority)" \
    "body words do not set a priority"
assert_eq "Fixed" "$(classify "done" "" Status)" \
    "a status word in the title still sets the status"
assert_eq "Critical" "$(classify "P0 outage" "" Priority)" \
    "a priority word in the title still sets the priority"
assert_eq "Fixed" "$(classify "fixed-by #123" "" Status)" \
    "fixed-by is still read as Fixed"
assert_eq "" "$(classify "export fixed-path exclusion rules" "" Status)" \
    "fixed-path is not read as Fixed"
assert_eq "" "$(classify "add a run for use right after a dependency install" "" Status)" \
    "the word dependency does not set Blocked"
assert_eq "Blocked" "$(classify "blocked by a macOS limitation" "" Status)" \
    "the word blocked still sets Blocked"
assert_eq "Test" "$(classify "Adjust matching" "needs a smoke test" Type)" \
    "groups without a scope still read the body"

test_summary
