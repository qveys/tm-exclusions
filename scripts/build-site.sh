#!/usr/bin/env bash
# scripts/build-site.sh
#
# Builds the static website from one HTML template and one text file per
# language, so the pages cannot drift apart:
#
#   site/src/index.template.html   the page structure (language-neutral)
#   site/i18n/<code>.lang          the texts of one language, key=value lines
#   site/styles.css, .nojekyll     copied as they are (every top-level file)
#   docs/assets/*                  copied into _site/assets/
#
# Output (default _site/): the default language (fr) at index.html, every
# other language at <code>/index.html, plus the copied static files and
# docs/assets/ (as assets/).
#
# Template placeholders:
#   {{key}}    text from the language file; inline markup **bold**, `code`
#              and [text](url) is converted, everything else is HTML-escaped
#   {{@key}}   plain text from the language file, HTML-escaped (attributes)
#   {{$name}}  generated block: lang, canonical, stylesheet, hreflang_links,
#              og_locale_alternates, lang_links, asset_prefix, og_image,
#              version_count
#
# Language values may include {tag}, {version_list} and {version_count},
# filled at build time from the repository's SemVer tags (vX.Y.Z), so a
# new GitHub Release updates the site without editing the text files.
# Overrides: TM_SITE_VERSION, TM_SITE_VERSION_LIST (tests, unusual checkouts).
#
# The build fails when the language files do not define exactly the same
# keys, when the template uses an unknown key or leaves one unused, or when a
# value is malformed. It only needs Bash 3.2+ and POSIX awk, like the rest of
# the project.
#
# Exit status: 0 = built / consistent, 1 = consistency or build error,
#              2 = usage error.
set -euo pipefail

ROOT="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}/.." >/dev/null 2>&1 && pwd
)"

DEFAULT_LANG="fr"
BASE_URL="https://qveys.github.io/tm-exclusions/"
SITE_DIR="${TM_SITE_DIR:-${ROOT}/site}"
OUT_DIR="${ROOT}/_site"
CHECK_ONLY=0
CUSTOM_OUT=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--check] [--out DIR] [--base-url URL]

Build the static website from site/src/index.template.html and the text
files site/i18n/<code>.lang into _site/ (default language: ${DEFAULT_LANG}).

  --check          validate and render into a temporary directory, write nothing
  --out DIR        output directory (must not exist or be empty)
  --base-url URL   public URL of the site root (default ${BASE_URL})
  -h, --help       show this help

Environment:
  TM_SITE_DIR           overrides the source directory (default site/)
  TM_SITE_VERSION       overrides the current release tag (vX.Y.Z)
  TM_SITE_VERSION_LIST  overrides the published-version list (comma-separated,
                        no leading v, for example "1.0.0, 1.4.2")
Exit status: 0 OK, 1 consistency or build error, 2 usage error.
EOF
}

die() { printf 'build-site: error: %s\n' "$*" >&2; exit 1; }

# Copy regular files from <src> into <dst>. Unlike `find -exec cp ... \;`,
# a failed cp fails the build (find would still exit 0). Hidden names such as
# .nojekyll are included; symlinks and directories are skipped.
copy_regular_files() { # <src-dir> <dst-dir>
    local src="$1" dst="$2" f dest
    [[ -d "$src" ]] || die "copy source missing: ${src}"
    mkdir -p "$dst" || die "cannot create ${dst}"
    for f in "$src"/* "$src"/.[!.]* "$src"/..?*; do
        [[ -f "$f" && ! -L "$f" ]] || continue
        dest="${dst}/$(basename -- "$f")"
        cp "$f" "$dest" || die "copy failed: ${f}"
        [[ -f "$dest" ]] || die "copied file missing: ${dest}"
    done
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check) CHECK_ONLY=1 ;;
        --out)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            OUT_DIR="$2"; CUSTOM_OUT=1; shift ;;
        --base-url)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            BASE_URL="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
case "$BASE_URL" in */) ;; *) BASE_URL="${BASE_URL}/" ;; esac

TEMPLATE="${SITE_DIR}/src/index.template.html"
I18N_DIR="${SITE_DIR}/i18n"
[[ -f "$TEMPLATE" ]] || die "template not found: ${TEMPLATE}"
[[ -d "$I18N_DIR" ]] || die "language directory not found: ${I18N_DIR}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Builtin {{$name}} blocks the script generates itself.
BUILTINS="lang canonical stylesheet asset_prefix hreflang_links og_locale_alternates lang_links og_image version_count"
# Keys read by the script itself, so the template does not have to use them.
SCRIPT_KEYS="meta.lang_name meta.og_locale"

# --- Language discovery -----------------------------------------------------
LANGS=()
for f in "${I18N_DIR}"/*.lang; do
    [[ -f "$f" ]] || continue
    code="$(basename "$f" .lang)"
    [[ "$code" =~ ^[a-z]{2,3}(-[A-Za-z0-9]+)?$ ]] \
        || die "${f}: file name must be a language code such as fr or pt-br"
    LANGS+=("$code")
done
[[ ${#LANGS[@]} -gt 0 ]] || die "no language file in ${I18N_DIR}"
[[ -f "${I18N_DIR}/${DEFAULT_LANG}.lang" ]] \
    || die "default language file missing: ${I18N_DIR}/${DEFAULT_LANG}.lang"
# Default language first, the others in alphabetical order (stable output).
SORTED_LANGS=("$DEFAULT_LANG")
for code in "${LANGS[@]}"; do
    [[ "$code" == "$DEFAULT_LANG" ]] || SORTED_LANGS+=("$code")
done
LANGS=("${SORTED_LANGS[@]}")

# Format check of one language file; writes its sorted key list.
# Rules: blank lines and lines starting with # are ignored; every other line is
# key=value with key in [a-z0-9][a-z0-9._-]*, a non-empty value, no trailing
# space, no carriage return, no duplicate key.
lint_lang_file() { # <file> <keys-out>
    local f="$1" keys="$2" rc=0
    awk -v file="$f" '
        /^[[:space:]]*(#|$)/ { next }
        {
            if ($0 ~ /\r/) { err(NR, "carriage return (use LF line endings)"); next }
            eq = index($0, "=")
            if (eq == 0) { err(NR, "expected key=value"); next }
            key = substr($0, 1, eq - 1); val = substr($0, eq + 1)
            if (key !~ /^[a-z0-9][a-z0-9._-]*$/) { err(NR, "invalid key \"" key "\""); next }
            if (val == "")            { err(NR, "empty value for " key); next }
            if (val ~ /[[:space:]]$/) { err(NR, "trailing space in value of " key); next }
            if (key in seen)          { err(NR, "duplicate key " key " (first on line " seen[key] ")"); next }
            seen[key] = NR
            print key
        }
        function err(n, msg) { printf "%s:%d: error: %s\n", file, n, msg > "/dev/stderr"; bad = 1 }
        END { exit bad }
    ' "$f" > "${keys}.raw" || rc=$?
    [[ $rc -eq 0 ]] || return 1
    LC_ALL=C sort "${keys}.raw" > "$keys"
}

# Value of one key in one language file (first "=" splits).
lang_value() { # <file> <key>
    awk -v k="$2" '
        /^[[:space:]]*(#|$)/ { next }
        { eq = index($0, "="); if (substr($0, 1, eq - 1) == k) { print substr($0, eq + 1); exit } }
    ' "$1"
}

# Same escaping as the renderer's plain(): HTML-escape, and \u00a0 -> &nbsp;.
html_plain() {
    printf '%s' "$1" | awk '
        {
            s = $0
            gsub(/\\u00a0/, "\001", s)
            gsub(/&/, "\\&amp;", s)
            gsub(/</, "\\&lt;", s)
            gsub(/>/, "\\&gt;", s)
            gsub(/"/, "\\&quot;", s)
            gsub(/\001/, "\\&nbsp;", s)
            printf "%s", s
        }
    '
}

# --- Consistency checks -----------------------------------------------------
ERRORS=0
for code in "${LANGS[@]}"; do
    lint_lang_file "${I18N_DIR}/${code}.lang" "${TMP}/keys.${code}" || ERRORS=1
done
[[ $ERRORS -eq 0 ]] || exit 1

for code in "${LANGS[@]}"; do
    [[ "$code" == "$DEFAULT_LANG" ]] && continue
    missing="$(LC_ALL=C comm -23 "${TMP}/keys.${DEFAULT_LANG}" "${TMP}/keys.${code}")"
    extra="$(LC_ALL=C comm -13 "${TMP}/keys.${DEFAULT_LANG}" "${TMP}/keys.${code}")"
    while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        printf '%s: error: key %s is missing (defined in %s.lang)\n' \
            "${I18N_DIR}/${code}.lang" "$k" "$DEFAULT_LANG" >&2
        ERRORS=1
    done <<< "$missing"
    while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        printf '%s: error: key %s is not defined in %s.lang\n' \
            "${I18N_DIR}/${code}.lang" "$k" "$DEFAULT_LANG" >&2
        ERRORS=1
    done <<< "$extra"
done

# Placeholders used by the template.
{ grep -o '{{[^}]*}}' "$TEMPLATE" || true; } | sed 's/^{{//; s/}}$//' | LC_ALL=C sort -u > "${TMP}/placeholders"
: > "${TMP}/used.keys"
while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    case "$p" in
        '$'*)
            name="${p#\$}"
            case " ${BUILTINS} " in
                *" ${name} "*) ;;
                *) printf '%s: error: unknown builtin {{$%s}}\n' "$TEMPLATE" "$name" >&2; ERRORS=1 ;;
            esac ;;
        *)
            printf '%s\n' "${p#@}" >> "${TMP}/used.keys" ;;
    esac
done < "${TMP}/placeholders"
LC_ALL=C sort -u "${TMP}/used.keys" -o "${TMP}/used.keys"

while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    printf '%s: error: template uses key %s, which %s.lang does not define\n' \
        "$TEMPLATE" "$k" "$DEFAULT_LANG" >&2
    ERRORS=1
done <<< "$(LC_ALL=C comm -23 "${TMP}/used.keys" "${TMP}/keys.${DEFAULT_LANG}")"

for k in $SCRIPT_KEYS; do printf '%s\n' "$k" >> "${TMP}/used.keys"; done
LC_ALL=C sort -u "${TMP}/used.keys" -o "${TMP}/used.keys"
while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    printf '%s: error: key %s is never used by the template\n' \
        "${I18N_DIR}/${DEFAULT_LANG}.lang" "$k" >&2
    ERRORS=1
done <<< "$(LC_ALL=C comm -13 "${TMP}/used.keys" "${TMP}/keys.${DEFAULT_LANG}")"

for code in "${LANGS[@]}"; do
    for k in $SCRIPT_KEYS; do
        grep -qx "$k" "${TMP}/keys.${code}" \
            || { printf '%s: error: required key %s is missing\n' "${I18N_DIR}/${code}.lang" "$k" >&2; ERRORS=1; }
    done
done
# Template delimiter syntax: every {{ ... }} must be well-formed (no nesting,
# closed on the same line). Translations may contain a literal '{{'.
awk -v file="$TEMPLATE" '
{
    line = $0
    while (match(line, /\{\{/)) {
        rest = substr(line, RSTART + 2)
        if (!match(rest, /^[^}]*\}\}/)) {
            printf "%s:%d: error: unclosed placeholder\n", file, NR > "/dev/stderr"
            bad = 1
            break
        }
        line = substr(line, 1, RSTART - 1) substr(rest, RSTART + RLENGTH)
    }
    if (line ~ /\}\}/) {
        printf "%s:%d: error: stray placeholder closer\n", file, NR > "/dev/stderr"
        bad = 1
    }
}
END { exit bad }
' "$TEMPLATE" || ERRORS=1

[[ $ERRORS -eq 0 ]] || exit 1

# --- Release versions (from SemVer tags, unless overridden) -----------------
# The site always shows the latest published vX.Y.Z tag, plus the full list
# and its count. Language files stay free of hard-coded release numbers.

collect_semver_tags() {
    local raw filtered
    raw="$(git -C "$ROOT" tag -l 'v[0-9]*' 2>/dev/null)" || raw=""
    [[ -n "$raw" ]] || return 1
    # pipefail is on: grep exits 1 when no tag matches, so tolerate that.
    filtered="$(printf '%s\n' "$raw" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V || true)"
    [[ -n "$filtered" ]] || return 1
    printf '%s\n' "$filtered"
}

join_lines() { # stdin: one item per line -> "a, b, c"
    local first=1 line out=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" ]] || continue
        if [[ $first -eq 1 ]]; then
            out="$line"
            first=0
        else
            out="${out}, ${line}"
        fi
    done
    printf '%s' "$out"
}

count_lines() { # stdin: one item per line
    local n=0 line
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" ]] || continue
        n=$((n + 1))
    done
    printf '%s' "$n"
}

normalize_tag() { # <value> -> vX.Y.Z or empty
    local t="$1"
    [[ -n "$t" ]] || return 1
    case "$t" in
        v*) ;;
        *) t="v${t}" ;;
    esac
    [[ "$t" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s' "$t"
}

resolve_site_versions() {
    local tags script_ver
    SITE_TAG=""
    SITE_VERSION=""
    SITE_VERSION_LIST=""
    SITE_VERSION_COUNT=""

    if [[ -n "${TM_SITE_VERSION:-}" ]]; then
        SITE_TAG="$(normalize_tag "$TM_SITE_VERSION")" \
            || die "TM_SITE_VERSION must be vX.Y.Z (got: ${TM_SITE_VERSION})"
    elif tags="$(collect_semver_tags)"; then
        SITE_TAG="$(printf '%s\n' "$tags" | tail -n 1)"
    else
        script_ver="$(sed -n 's/^readonly VERSION="\([^"]*\)"/\1/p' "${ROOT}/tm_exclusions.sh")"
        [[ -n "$script_ver" ]] \
            || die "could not determine the current version (no SemVer tags and no VERSION in tm_exclusions.sh)"
        SITE_TAG="$(normalize_tag "$script_ver")" \
            || die "VERSION in tm_exclusions.sh must be X.Y.Z (got: ${script_ver})"
        printf 'build-site: warning: no SemVer tags found; using VERSION from tm_exclusions.sh (%s). Fetch tags for the full release list (git fetch --tags).\n' "$SITE_TAG" >&2
    fi
    SITE_VERSION="${SITE_TAG#v}"

    if [[ -n "${TM_SITE_VERSION_LIST:-}" ]]; then
        SITE_VERSION_LIST="$TM_SITE_VERSION_LIST"
        # Count comma-separated items, allowing optional spaces.
        SITE_VERSION_COUNT="$(printf '%s\n' "$SITE_VERSION_LIST" | awk -F ',' '{ n=0; for (i=1;i<=NF;i++) { v=$i; gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); if (v != "") n++ } print n }')"
        [[ "$SITE_VERSION_COUNT" -ge 1 ]] \
            || die "TM_SITE_VERSION_LIST must list at least one version"
    elif tags="$(collect_semver_tags)"; then
        SITE_VERSION_LIST="$(printf '%s\n' "$tags" | sed 's/^v//' | join_lines)"
        SITE_VERSION_COUNT="$(printf '%s\n' "$tags" | count_lines)"
    else
        SITE_VERSION_LIST="$SITE_VERSION"
        SITE_VERSION_COUNT="1"
    fi
}

# Substitute {tag}, {version_list} and {version_count} in language values.
# Lint already ran on the originals; the filled copies are what the renderer
# reads, so a typo in a placeholder name is left as-is only if it is not one
# of these three (they are replaced unconditionally).
fill_version_placeholders() { # <src> <dst>
    awk -v tag="$SITE_TAG" -v list="$SITE_VERSION_LIST" -v count="$SITE_VERSION_COUNT" '
        /^[[:space:]]*(#|$)/ { print; next }
        {
            eq = index($0, "=")
            key = substr($0, 1, eq - 1)
            val = substr($0, eq + 1)
            gsub(/\{tag\}/, tag, val)
            gsub(/\{version_list\}/, list, val)
            gsub(/\{version_count\}/, count, val)
            print key "=" val
        }
    ' "$1" > "$2" || die "cannot write filled language file ${2}"
}

resolve_site_versions
[[ -n "$SITE_TAG" && -n "$SITE_VERSION_LIST" && -n "$SITE_VERSION_COUNT" ]] \
    || die "internal error: release version was not resolved"
for code in "${LANGS[@]}"; do
    fill_version_placeholders "${I18N_DIR}/${code}.lang" "${TMP}/${code}.lang"
done

# --- Renderer ---------------------------------------------------------------
cat > "${TMP}/render.awk" <<'AWK'
# Reads a language file, then the template, and writes the page to stdout.
# Generated blocks come from the environment (T_LANG, T_CANONICAL, ...).
function esc(s) {
    gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s)
    gsub(/>/, "\\&gt;", s);  gsub(/"/, "\\&quot;", s)
    return s
}
function plain(s) {
    gsub(/\\u00a0/, "\001", s)
    s = esc(s)
    gsub(/\001/, "\\&nbsp;", s)
    return s
}
function rich(key, s,    pre, post, idx, m, t, u, n, i, token, codes) {
    s = plain(s)
    # Hold code spans aside so **bold** and [links](url) inside them stay literal.
    n = 0
    while (match(s, /`[^`]+`/)) {
        pre = substr(s, 1, RSTART - 1); m = substr(s, RSTART + 1, RLENGTH - 2); post = substr(s, RSTART + RLENGTH)
        n++; codes[n] = m
        s = pre "\002" n "\003" post
    }
    while (match(s, /\*\*[^*]+\*\*/)) {
        pre = substr(s, 1, RSTART - 1); m = substr(s, RSTART + 2, RLENGTH - 4); post = substr(s, RSTART + RLENGTH)
        s = pre "<strong>" m "</strong>" post
    }
    while (match(s, /\[[^]]+\]\([^)]+\)/)) {
        pre = substr(s, 1, RSTART - 1); m = substr(s, RSTART, RLENGTH); post = substr(s, RSTART + RLENGTH)
        idx = index(m, "](")
        t = substr(m, 2, idx - 2); u = substr(m, idx + 2, length(m) - idx - 2)
        s = pre "<a href=\"" u "\">" t "</a>" post
    }
    if (s ~ /\*\*/ || s ~ /`/ || s ~ /\[[^]]*\]\(/) {
        printf "%s: error: unbalanced inline markup in %s\n", FILENAME, key > "/dev/stderr"; bad = 1
    }
    for (i = 1; i <= n; i++) {
        token = "\002" i "\003"
        idx = index(s, token)
        if (idx)
            s = substr(s, 1, idx - 1) "<code>" codes[i] "</code>" substr(s, idx + length(token))
    }
    return s
}
function block(text, indent,    n, parts, i, out) {
    n = split(text, parts, "\n"); out = parts[1]
    for (i = 2; i <= n; i++) out = out "\n" indent parts[i]
    return out
}
function builtin(name, indent) {
    if (name == "lang") return ENVIRON["T_LANG"]
    if (name == "canonical") return ENVIRON["T_CANONICAL"]
    if (name == "stylesheet") return ENVIRON["T_STYLESHEET"]
    if (name == "asset_prefix") return ENVIRON["T_ASSET_PREFIX"]
    if (name == "hreflang_links") return block(ENVIRON["T_HREFLANG_LINKS"], indent)
    if (name == "og_locale_alternates") return block(ENVIRON["T_OG_ALTERNATES"], indent)
    if (name == "lang_links") return block(ENVIRON["T_LANG_LINKS"], indent)
    if (name == "og_image") return ENVIRON["T_OG_IMAGE"]
    if (name == "version_count") return ENVIRON["T_VERSION_COUNT"]
    printf "%s: error: unknown builtin %s\n", FILENAME, name > "/dev/stderr"; bad = 1
    return ""
}
NR == FNR {
    if ($0 ~ /^[[:space:]]*(#|$)/) next
    eq = index($0, "="); T[substr($0, 1, eq - 1)] = substr($0, eq + 1)
    next
}
{
    line = $0; res = ""
    match(line, /^[[:space:]]*/); indent = substr(line, 1, RLENGTH)
    while (match(line, /\{\{[^}]*\}\}/)) {
        name = substr(line, RSTART + 2, RLENGTH - 4)
        res = res substr(line, 1, RSTART - 1)
        line = substr(line, RSTART + RLENGTH)
        c = substr(name, 1, 1)
        if (c == "$") res = res builtin(substr(name, 2), indent)
        else {
            raw = (c == "@") ? substr(name, 2) : name
            if (!(raw in T)) { printf "%s:%d: error: no text for key %s\n", FILENAME, FNR, raw > "/dev/stderr"; bad = 1 }
            else res = res ((c == "@") ? plain(T[raw]) : rich(raw, T[raw]))
        }
    }
    print res line
}
END { exit bad }
AWK

# Relative href from the page of <from> to the page of <to>.
rel_href() { # <from-code> <to-code>
    local from="$1" to="$2"
    if [[ "$from" == "$DEFAULT_LANG" ]]; then
        if [[ "$to" == "$DEFAULT_LANG" ]]; then printf './'; else printf '%s/' "$to"; fi
    elif [[ "$to" == "$from" ]]; then printf './'
    elif [[ "$to" == "$DEFAULT_LANG" ]]; then printf '../'
    else printf '../%s/' "$to"
    fi
}

page_url() { # <code>
    if [[ "$1" == "$DEFAULT_LANG" ]]; then printf '%s' "$BASE_URL"; else printf '%s%s/' "$BASE_URL" "$1"; fi
}

# Shared block that does not depend on the page being rendered.
HREFLANG_LINKS=""
for code in "${LANGS[@]}"; do
    HREFLANG_LINKS="${HREFLANG_LINKS}${HREFLANG_LINKS:+$'\n'}<link rel=\"alternate\" hreflang=\"${code}\" href=\"$(page_url "$code")\">"
done
HREFLANG_LINKS="${HREFLANG_LINKS}"$'\n'"<link rel=\"alternate\" hreflang=\"x-default\" href=\"$(page_url "$DEFAULT_LANG")\">"

render_page() { # <code> <output-file>
    local code="$1" out="$2" other og_alts="" links="" name stylesheet asset_prefix
    for other in "${LANGS[@]}"; do
        if [[ "$other" != "$code" ]]; then
            og_alts="${og_alts}${og_alts:+$'\n'}<meta property=\"og:locale:alternate\" content=\"$(html_plain "$(lang_value "${I18N_DIR}/${other}.lang" meta.og_locale)")\">"
        fi
        name="$(html_plain "$(lang_value "${I18N_DIR}/${other}.lang" meta.lang_name)")"
        links="${links}${links:+$'\n'}<a href=\"$(rel_href "$code" "$other")\" hreflang=\"${other}\" lang=\"${other}\""
        [[ "$other" == "$code" ]] && links="${links} aria-current=\"page\""
        links="${links}>${name}</a>"
    done
    if [[ "$code" == "$DEFAULT_LANG" ]]; then
        stylesheet="styles.css"
        asset_prefix=""
    else
        stylesheet="../styles.css"
        asset_prefix="../"
    fi
    mkdir -p "$(dirname -- "$out")"
    T_LANG="$code" T_CANONICAL="$(page_url "$code")" T_STYLESHEET="$stylesheet" \
    T_ASSET_PREFIX="$asset_prefix" \
    T_OG_IMAGE="${BASE_URL}assets/social-preview.png" \
    T_VERSION_COUNT="$SITE_VERSION_COUNT" \
    T_HREFLANG_LINKS="$HREFLANG_LINKS" T_OG_ALTERNATES="$og_alts" T_LANG_LINKS="$links" \
        awk -f "${TMP}/render.awk" "${TMP}/${code}.lang" "$TEMPLATE" > "$out" \
        || die "rendering ${code} failed"
}

# --- Output directory -------------------------------------------------------
if [[ $CHECK_ONLY -eq 1 ]]; then
    OUT_DIR="${TMP}/out"
elif [[ $CUSTOM_OUT -eq 0 ]]; then
    # Only the repository's own _site is ever wiped.
    rm -rf "${ROOT}/_site"
elif [[ -e "$OUT_DIR" ]] && { [[ ! -d "$OUT_DIR" ]] || [[ -n "$(ls -A "$OUT_DIR")" ]]; }; then
    die "--out ${OUT_DIR} exists and is not an empty directory; refusing to overwrite it"
fi
mkdir -p "$OUT_DIR"

for code in "${LANGS[@]}"; do
    if [[ "$code" == "$DEFAULT_LANG" ]]; then
        render_page "$code" "${OUT_DIR}/index.html"
    else
        render_page "$code" "${OUT_DIR}/${code}/index.html"
    fi
done

# Static files at the top of site/ (styles.css, .nojekyll, ...), copied as is.
copy_regular_files "$SITE_DIR" "$OUT_DIR"
[[ -f "${OUT_DIR}/styles.css" ]] || die "styles.css missing from ${SITE_DIR}"

# Shared assets (demo GIF, social preview, …) live in docs/assets/ so the
# README and the Open Graph image can use the same files. Copied into
# _site/assets/ for GitHub Pages.
ASSETS_SRC="${ROOT}/docs/assets"
[[ -s "${ASSETS_SRC}/demo.gif" ]] || die "demo GIF missing: ${ASSETS_SRC}/demo.gif"
[[ -s "${ASSETS_SRC}/still-dry-run.png" ]] || die "demo still missing: ${ASSETS_SRC}/still-dry-run.png"
[[ -s "${ASSETS_SRC}/social-preview.png" ]] || die "social preview missing: ${ASSETS_SRC}/social-preview.png"
copy_regular_files "$ASSETS_SRC" "${OUT_DIR}/assets"
for f in "${OUT_DIR}/assets"/* "${OUT_DIR}/assets"/.[!.]* "${OUT_DIR}/assets"/..?*; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    [[ -s "$f" ]] || die "copied asset empty: ${f}"
done

if [[ $CHECK_ONLY -eq 1 ]]; then
    printf 'site OK: %s languages (%s), %s keys each\n' \
        "${#LANGS[@]}" "${LANGS[*]}" "$(wc -l < "${TMP}/keys.${DEFAULT_LANG}" | tr -d ' ')"
else
    printf 'site built in %s: %s languages (%s)\n' "$OUT_DIR" "${#LANGS[@]}" "${LANGS[*]}"
fi
