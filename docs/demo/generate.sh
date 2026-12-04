#!/usr/bin/env bash
# Regenerates docs/assets/demo.gif (and docs/assets/still-dry-run.png) from a
# tm-exclusions checkout. See docs/demo/README.md.
#
# Needs: vhs, ttyd, ffmpeg, Chrome/Chromium, passwordless sudo (to create
# the fake /Users/quentin).
# Usage: generate.sh [path/to/tm-exclusions-checkout]
#        (default: the repository that contains this script)
set -euo pipefail

HERE="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "$source_dir" >/dev/null 2>&1 && pwd
)"
ROOT="$(CDPATH='' cd -P -- "${HERE}/../.." >/dev/null 2>&1 && pwd)"

REPO="${1:-$ROOT}"
# A relative argument is resolved from the caller's working directory, before
# this script changes directory; otherwise the tm-exclusions symlink breaks.
if ! TM_REPO="$(CDPATH='' cd -P -- "$REPO" >/dev/null 2>&1 && pwd)"; then
    printf 'generate.sh: error: checkout not found: %s\n' "$REPO" >&2
    exit 1
fi
export TM_REPO
[[ -f "${TM_REPO}/tm_exclusions.sh" ]] || {
    printf 'generate.sh: error: tm_exclusions.sh not found in %s\n' "$TM_REPO" >&2
    exit 1
}

GOPATH_BIN=""
if command -v go >/dev/null 2>&1; then
    GOPATH_BIN="$(go env GOPATH)/bin"
fi
export PATH="${HERE}/bin:${GOPATH_BIN:+$GOPATH_BIN:}${PATH:-/usr/bin:/bin}"
command -v vhs >/dev/null 2>&1 || {
    printf 'generate.sh: error: vhs not found (go install github.com/charmbracelet/vhs@latest)\n' >&2
    exit 1
}
command -v ttyd >/dev/null 2>&1 || {
    printf 'generate.sh: error: ttyd not found (put it on PATH or in %s/bin)\n' "$HERE" >&2
    exit 1
}

# Remove only a sandbox this script created (the marker file is the proof).
cleanup_sandbox() {
    if [[ -f /Users/quentin/.tm-exclusions-demo-sandbox ]]; then
        sudo -n rm -rf /Users/quentin
    fi
}

"${HERE}/setup-sandbox.sh" "$HERE"
trap cleanup_sandbox EXIT

cd "$HERE"
# Sanitised env: the recorded shell must not inherit the host environment
# (NO_COLOR would disable the UI, and secrets must never reach the recording).
# DEMO_ROOT lets demo-env.sh find the sandbox without a hard-coded path.
env -i \
    HOME="${HOME}" \
    PATH="${PATH}" \
    GOPATH="${GOPATH:-}" \
    DEMO_ROOT="${HERE}" \
    VHS_NO_SANDBOX=true \
    vhs demo.tape
mkdir -p "${ROOT}/docs/assets"
mv -f demo.gif "${ROOT}/docs/assets/demo.gif"
printf 'wrote %s\n' "${ROOT}/docs/assets/demo.gif"
ls -l "${ROOT}/docs/assets/demo.gif"
if [[ -f still-dry-run.png ]]; then
    mv -f still-dry-run.png "${ROOT}/docs/assets/still-dry-run.png"
    printf 'wrote %s\n' "${ROOT}/docs/assets/still-dry-run.png"
    ls -l "${ROOT}/docs/assets/still-dry-run.png"
fi
# trap removes the sandbox on EXIT, including after a vhs failure.
