#!/usr/bin/env bash
# Regenerates docs/assets/social-preview.png from docs/demo/social-preview.html.
# See docs/demo/README.md.
#
# Needs: a Chrome or Chromium browser (google-chrome, chromium, or
# CHROME_BIN). Optional: Inter and IBM Plex Mono for a match with the
# committed image; the HTML falls back to system-ui and DejaVu Sans Mono.
#
# Usage: generate-social-preview.sh [path/to/tm-exclusions-checkout]
#        (default: the repository that contains this script)
set -euo pipefail

HERE="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "$source_dir" >/dev/null 2>&1 && pwd
)"
ROOT="$(CDPATH='' cd -P -- "${HERE}/../.." >/dev/null 2>&1 && pwd)"

REPO="${1:-$ROOT}"
if ! TM_REPO="$(CDPATH='' cd -P -- "$REPO" >/dev/null 2>&1 && pwd)"; then
    printf 'generate-social-preview.sh: error: checkout not found: %s\n' "$REPO" >&2
    exit 1
fi

HTML="${TM_REPO}/docs/demo/social-preview.html"
OUT="${TM_REPO}/docs/assets/social-preview.png"
[[ -f "$HTML" ]] || {
    printf 'generate-social-preview.sh: error: template not found: %s\n' "$HTML" >&2
    exit 1
}

# Prefer an explicit CHROME_BIN, then common binary names, then macOS Chrome.
find_chrome() {
    if [[ -n "${CHROME_BIN:-}" ]]; then
        printf '%s' "$CHROME_BIN"
        return 0
    fi
    local c
    for c in google-chrome google-chrome-stable chromium chromium-browser; do
        if command -v "$c" >/dev/null 2>&1; then
            command -v "$c"
            return 0
        fi
    done
    c="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    if [[ -x "$c" ]]; then
        printf '%s' "$c"
        return 0
    fi
    return 1
}

CHROME="$(find_chrome)" || {
    printf 'generate-social-preview.sh: error: Chrome or Chromium not found (set CHROME_BIN)\n' >&2
    exit 1
}

# file:// URL: encode characters that would change how the path is parsed.
# '%' must be encoded first so later replacements are not double-encoded.
html_url="file://${HTML}"
html_url="${html_url//%/%25}"
html_url="${html_url//#/%23}"
html_url="${html_url//\?/%3F}"
html_url="${html_url// /%20}"

TMPDIR_OUT="$(mktemp -d "${TMPDIR:-/tmp}/tm-social-preview.XXXXXX")"
trap 'rm -rf "$TMPDIR_OUT"' EXIT
TMP_PNG="${TMPDIR_OUT}/social-preview.png"

# --no-sandbox is required in some containers; --force-device-scale-factor=1
# keeps the screenshot at exactly 1280×640.
"$CHROME" \
    --headless=new \
    --disable-gpu \
    --no-sandbox \
    --hide-scrollbars \
    --force-device-scale-factor=1 \
    --window-size=1280,640 \
    --screenshot="$TMP_PNG" \
    "$html_url" 2>"${TMPDIR_OUT}/chrome.log" || {
    printf 'generate-social-preview.sh: error: Chrome failed to capture the preview\n' >&2
    cat "${TMPDIR_OUT}/chrome.log" >&2 || true
    exit 1
}

[[ -f "$TMP_PNG" ]] || {
    printf 'generate-social-preview.sh: error: Chrome wrote no screenshot\n' >&2
    cat "${TMPDIR_OUT}/chrome.log" >&2 || true
    exit 1
}

# PNG IHDR width and height are two big-endian uint32 values at offset 16.
png_ihdr_size() {
    local hex
    hex="$(dd if="$1" bs=1 skip=16 count=8 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    [[ ${#hex} -eq 16 ]] || return 1
    printf '%s %s' "$((16#${hex:0:8}))" "$((16#${hex:8:8}))"
}

SIZE="$(png_ihdr_size "$TMP_PNG")" || {
    printf 'generate-social-preview.sh: error: not a PNG: %s\n' "$TMP_PNG" >&2
    exit 1
}
WIDTH="${SIZE% *}"
HEIGHT="${SIZE#* }"
if [[ "$WIDTH" -ne 1280 || "$HEIGHT" -ne 640 ]]; then
    printf 'generate-social-preview.sh: error: expected 1280×640, got %s×%s\n' "$WIDTH" "$HEIGHT" >&2
    exit 1
fi

BYTES="$(wc -c < "$TMP_PNG" | tr -d ' ')"
if [[ "$BYTES" -gt 1048576 ]]; then
    printf 'generate-social-preview.sh: error: image is larger than 1 MiB (%s bytes)\n' "$BYTES" >&2
    exit 1
fi

mkdir -p "$(dirname -- "$OUT")"
mv -f "$TMP_PNG" "$OUT"
printf 'wrote %s (%s×%s, %s bytes)\n' "$OUT" "$WIDTH" "$HEIGHT" "$BYTES"
ls -l "$OUT"
