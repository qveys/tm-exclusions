#!/usr/bin/env bash
# test_site_build.sh — Tests for scripts/build-site.sh (static site build and
# language-file consistency check)
#
# Run: bash tests/test_site_build.sh

set -euo pipefail

SITE_TEST_DIR="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "$source_dir" >/dev/null 2>&1 && pwd
)"
# shellcheck source=tests/test_helpers.sh
source "${SITE_TEST_DIR}/test_helpers.sh"

BUILD="${ROOT}/scripts/build-site.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "build-site.sh tests"
echo "========================================"

# Fresh copy of the real site sources, for the fixtures to damage.
fresh_site() { # <name>
    rm -rf "${WORK:?}/$1"
    mkdir -p "${WORK}/$1"
    cp -R "${ROOT}/site/." "${WORK}/$1/"
    printf '%s' "${WORK}/$1"
}

echo ""
echo "--- Repository site ---"
assert_exit_code 0 "--help exits 0" bash "$BUILD" --help
assert_exit_code 2 "unknown option exits 2" bash "$BUILD" --bogus
assert_exit_code 0 "the real site passes --check" bash "$BUILD" --check
assert_output_contains "site OK: 2 languages (fr en)" "--check reports the languages" bash "$BUILD" --check

OUT="${WORK}/out"
bash "$BUILD" --out "$OUT" >/dev/null 2>&1
assert_true "default language is built at the root" test -f "${OUT}/index.html"
assert_true "other languages are built in their own folder" test -f "${OUT}/en/index.html"
assert_true "styles.css is copied" test -f "${OUT}/styles.css"
assert_true ".nojekyll is copied" test -f "${OUT}/.nojekyll"
assert_true "demo.gif is copied into assets/" test -f "${OUT}/assets/demo.gif"
assert_true "still frame is copied into assets/" test -f "${OUT}/assets/still-dry-run.png"
assert_true "copied demo.gif is not empty" test -s "${OUT}/assets/demo.gif"
assert_true "copied still frame is not empty" test -s "${OUT}/assets/still-dry-run.png"
assert_file_contains "${OUT}/index.html" 'src="assets/demo.gif"' "root demo image path"
assert_file_contains "${OUT}/en/index.html" 'src="../assets/demo.gif"' "/en/ demo image path"
assert_file_contains "${OUT}/index.html" 'alt="Enregistrement animé' "French page has the French demo alt"
assert_file_contains "${OUT}/en/index.html" 'alt="Animated terminal recording of tm-exclusions' "English page has the English demo alt"
assert_file_contains "${OUT}/index.html" '<figcaption>' "French page has the demo caption"
assert_file_contains "${OUT}/index.html" '<details open>' "French demo can be hidden"
assert_file_contains "${OUT}/index.html" 'prefers-reduced-motion: reduce' "French demo offers a still frame when motion is reduced"
assert_file_contains "${OUT}/en/index.html" 'srcset="../assets/still-dry-run.png"' "/en/ still-frame path"
assert_file_contains "${OUT}/index.html" '<html lang="fr">' "root page is French"
assert_file_contains "${OUT}/en/index.html" '<html lang="en">' "/en/ page is English"
assert_file_contains "${OUT}/index.html" '<link rel="stylesheet" href="styles.css">' "root stylesheet path"
assert_file_contains "${OUT}/en/index.html" '<link rel="stylesheet" href="../styles.css">' "/en/ stylesheet path"
assert_file_contains "${OUT}/index.html" '<a href="en/" hreflang="en" lang="en">English</a>' "root page links to /en/"
assert_file_contains "${OUT}/en/index.html" '<a href="../" hreflang="fr" lang="fr">Français</a>' "/en/ page links back to /"
assert_file_contains "${OUT}/en/index.html" 'hreflang="en" lang="en" aria-current="page">English</a>' "current language is marked"
assert_file_contains "${OUT}/index.html" '<link rel="canonical" href="https://qveys.github.io/tm-exclusions/">' "root canonical"
assert_file_contains "${OUT}/en/index.html" '<link rel="canonical" href="https://qveys.github.io/tm-exclusions/en/">' "/en/ canonical"
assert_file_contains "${OUT}/en/index.html" 'hreflang="x-default" href="https://qveys.github.io/tm-exclusions/"' "x-default points to the default language"
assert_file_contains "${OUT}/index.html" '<meta property="og:locale:alternate" content="en_US">' "French page declares the English locale"
assert_true "social preview is copied into assets/" test -f "${OUT}/assets/social-preview.png"
assert_file_contains "${OUT}/index.html" '<meta property="og:image" content="https://qveys.github.io/tm-exclusions/assets/social-preview.png">' "French page has the social preview image"
assert_file_contains "${OUT}/en/index.html" '<meta property="og:image" content="https://qveys.github.io/tm-exclusions/assets/social-preview.png">' "English page has the same social preview image"
assert_file_contains "${OUT}/index.html" '<meta property="og:image:width" content="1280">' "og:image width is 1280"
assert_file_contains "${OUT}/index.html" '<meta property="og:image:height" content="640">' "og:image height is 640"
assert_file_contains "${OUT}/index.html" '<meta name="twitter:card" content="summary_large_image">' "Twitter large image card"
assert_file_contains "${OUT}/index.html" '<meta name="twitter:image" content="https://qveys.github.io/tm-exclusions/assets/social-preview.png">' "French Twitter image"
assert_file_contains "${OUT}/en/index.html" '<meta name="twitter:image" content="https://qveys.github.io/tm-exclusions/assets/social-preview.png">' "English Twitter image"
assert_file_contains "${OUT}/index.html" 'property="og:image:alt" content="Carte de partage de tm-exclusions' "French social image alt"
assert_file_contains "${OUT}/en/index.html" 'property="og:image:alt" content="Social preview of tm-exclusions' "English social image alt"
assert_file_lacks_regex "${OUT}/index.html" '\{\{|\}\}' "no placeholder left in the French page"
assert_file_lacks_regex "${OUT}/en/index.html" '\{\{|\}\}' "no placeholder left in the English page"

# Version numbers come from SemVer tags, not from the language files.
# When tags are missing (for example the tagless copy used by
# scripts/add-category.sh), follow the same fallback as the builder:
# VERSION from tm_exclusions.sh, a one-item list, count 1.
expected_tags="$(
    { git -C "$ROOT" tag -l 'v[0-9]*' 2>/dev/null || true; } \
        | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
        | sort -V || true
)"
if [[ -n "$expected_tags" ]]; then
    expected_tag="$(printf '%s\n' "$expected_tags" | tail -n 1)"
    expected_list="$(printf '%s\n' "$expected_tags" | sed 's/^v//' | awk '{ if (NR>1) printf ", "; printf "%s", $0 }')"
    expected_count="$(printf '%s\n' "$expected_tags" | grep -c .)"
else
    expected_version="$(sed -n 's/^readonly VERSION="\([^"]*\)"/\1/p' "${ROOT}/tm_exclusions.sh")"
    expected_tag="v${expected_version}"
    expected_list="$expected_version"
    expected_count="1"
fi
assert_true "the site build resolved a current version" test -n "$expected_tag"
assert_file_contains "${OUT}/index.html" "releases/tag/${expected_tag}" "French install line links to the latest release"
assert_file_contains "${OUT}/en/index.html" "releases/tag/${expected_tag}" "English install line links to the latest release"
assert_file_contains "${OUT}/index.html" "$expected_list" "French results list every published version"
assert_file_contains "${OUT}/en/index.html" "$expected_list" "English results list every published version"
assert_file_contains "${OUT}/index.html" "<strong>${expected_count}</strong>" "French results show the published-version count"
assert_file_contains "${OUT}/en/index.html" "<strong>${expected_count}</strong>" "English results show the published-version count"
assert_file_lacks_regex "${OUT}/index.html" '\{tag\}|\{version_list\}|\{version_count\}' "no version placeholder left in the French page"
assert_file_lacks_regex "${OUT}/en/index.html" '\{tag\}|\{version_list\}|\{version_count\}' "no version placeholder left in the English page"
assert_file_contains "${OUT}/index.html" 'href="https://github.com/qveys/tm-exclusions/issues/new/choose">Signaler un bug</a>' "French page has the bug-report link"
assert_file_contains "${OUT}/en/index.html" 'href="https://github.com/qveys/tm-exclusions/issues/new/choose">Report a bug</a>' "English page has the bug-report link"
assert_file_contains "${OUT}/index.html" 'href="https://github.com/qveys/tm-exclusions/blob/master/CONTRIBUTING.md">Contribuer</a>' "French page has the contributing link"
assert_file_contains "${OUT}/en/index.html" 'href="https://github.com/qveys/tm-exclusions/blob/master/CONTRIBUTING.md">Contributing</a>' "English page has the contributing link"
assert_file_contains "${OUT}/index.html" 'href="https://github.com/qveys/tm-exclusions/security/policy">Politique de sécurité</a>' "French page has the security-policy link"
assert_file_contains "${OUT}/en/index.html" 'href="https://github.com/qveys/tm-exclusions/security/policy">Security policy</a>' "English page has the security-policy link"
assert_file_contains "${OUT}/index.html" 'aria-label="Contribuer et signaler un problème"' "French footer nav has its label"
assert_file_contains "${OUT}/en/index.html" 'aria-label="Contribute and report issues"' "English footer nav has its label"
assert_exit_code 1 "--out refuses a non-empty directory" bash "$BUILD" --out "$OUT"

OUT_BASE="${WORK}/out-base"
bash "$BUILD" --out "$OUT_BASE" --base-url "https://example.test/tm/" >/dev/null 2>&1
assert_file_contains "${OUT_BASE}/index.html" '<meta property="og:image" content="https://example.test/tm/assets/social-preview.png">' "og:image follows --base-url"

echo ""
echo "--- Missing and extra keys ---"
S="$(fresh_site missing)"
grep -v '^hero\.eyebrow\.1=' "${S}/i18n/en.lang" > "${S}/i18n/en.tmp" && mv "${S}/i18n/en.tmp" "${S}/i18n/en.lang"
assert_exit_code 1 "a key missing in en.lang fails the build" env TM_SITE_DIR="$S" bash "$BUILD" --check
assert_output_contains "en.lang: error: key hero.eyebrow.1 is missing" "missing key is named" \
    env TM_SITE_DIR="$S" bash "$BUILD" --check

S="$(fresh_site extra)"
printf 'hero.unknown.9=Only in French\n' >> "${S}/i18n/fr.lang"
assert_exit_code 1 "a key missing in en.lang (extra in fr.lang) fails" env TM_SITE_DIR="$S" bash "$BUILD" --check

S="$(fresh_site extra_en)"
printf 'hero.unknown.9=Only in English\n' >> "${S}/i18n/en.lang"
assert_output_contains "key hero.unknown.9 is not defined in fr.lang" "extra key is named" \
    env TM_SITE_DIR="$S" bash "$BUILD" --check

S="$(fresh_site unused)"
printf 'hero.unused.9=x\n' >> "${S}/i18n/fr.lang"
printf 'hero.unused.9=x\n' >> "${S}/i18n/en.lang"
assert_output_contains "key hero.unused.9 is never used by the template" "unused key is reported" \
    env TM_SITE_DIR="$S" bash "$BUILD" --check

S="$(fresh_site undefined)"
sed 's|<h1>tm-exclusions</h1>|<h1>{{hero.nope}}</h1>|' "${S}/src/index.template.html" > "${S}/src/t.html" \
    && mv "${S}/src/t.html" "${S}/src/index.template.html"
assert_output_contains "template uses key hero.nope" "undefined template key is reported" \
    env TM_SITE_DIR="$S" bash "$BUILD" --check

echo ""
echo "--- Malformed language files ---"
S="$(fresh_site dup)"
printf 'skip.text=Again\n' >> "${S}/i18n/en.lang"
assert_output_contains "duplicate key skip.text" "duplicate key is reported" \
    env TM_SITE_DIR="$S" bash "$BUILD" --check

S="$(fresh_site noeq)"
printf 'this line has no separator\n' >> "${S}/i18n/fr.lang"
assert_output_contains "expected key=value" "line without = is reported" \
    env TM_SITE_DIR="$S" bash "$BUILD" --check

S="$(fresh_site empty)"
printf 'hero.empty.9=\n' >> "${S}/i18n/fr.lang"
assert_output_contains "empty value" "empty value is reported" \
    env TM_SITE_DIR="$S" bash "$BUILD" --check

S="$(fresh_site markup)"
sed 's|^skip.text=.*|skip.text=Broken **bold|' "${S}/i18n/fr.lang" > "${S}/i18n/t" && mv "${S}/i18n/t" "${S}/i18n/fr.lang"
assert_exit_code 1 "unbalanced inline markup fails the build" env TM_SITE_DIR="$S" bash "$BUILD" --check

echo ""
echo "--- Escaping and inline markup ---"
S="$(fresh_site escape)"
# shellcheck disable=SC2016 # the backticks are literal markup, not command substitution
sed 's|^skip.text=.*|skip.text=A <b>"x"</b> \& B **bold** `c<d` [t](https://e.x/?a=1\&b=2)\\u00a0!|' \
    "${S}/i18n/fr.lang" > "${S}/i18n/t" && mv "${S}/i18n/t" "${S}/i18n/fr.lang"
TM_SITE_DIR="$S" bash "$BUILD" --out "${WORK}/esc" >/dev/null 2>&1
assert_file_contains "${WORK}/esc/index.html" '>A &lt;b&gt;&quot;x&quot;&lt;/b&gt; &amp; B <strong>bold</strong> <code>c&lt;d</code> <a href="https://e.x/?a=1&amp;b=2">t</a>&nbsp;!</a>' \
    "values are escaped, markup and nbsp converted"

echo ""
echo "--- Adding a language ---"
S="$(fresh_site newlang)"
sed -e 's|^meta.lang_name=.*|meta.lang_name=Nederlands|' -e 's|^meta.og_locale=.*|meta.og_locale=nl_BE|' \
    "${S}/i18n/en.lang" > "${S}/i18n/nl.lang"
TM_SITE_DIR="$S" bash "$BUILD" --out "${WORK}/nl" >/dev/null 2>&1
assert_true "the new language gets its own page" test -f "${WORK}/nl/nl/index.html"
assert_file_contains "${WORK}/nl/nl/index.html" '<html lang="nl">' "new page has its language code"
assert_file_contains "${WORK}/nl/index.html" '<a href="nl/" hreflang="nl" lang="nl">Nederlands</a>' "French page links to the new language"
assert_file_contains "${WORK}/nl/en/index.html" '<a href="../nl/" hreflang="nl" lang="nl">Nederlands</a>' "English page links to the new language"
assert_file_contains "${WORK}/nl/nl/index.html" '<a href="../en/" hreflang="en" lang="en">English</a>' "new page links to English"
assert_file_contains "${WORK}/nl/index.html" 'hreflang="nl" href="https://qveys.github.io/tm-exclusions/nl/"' "hreflang alternate added"
assert_file_contains "${WORK}/nl/nl/index.html" '<meta property="og:locale" content="nl_BE">' "new page declares its locale"

S="$(fresh_site badcode)"
cp "${S}/i18n/en.lang" "${S}/i18n/English.lang"
assert_exit_code 1 "a file name that is not a language code fails" env TM_SITE_DIR="$S" bash "$BUILD" --check

echo ""
echo "--- Code spans stay literal; delimiters are checked on the template ---"
S="$(fresh_site codespan)"
# shellcheck disable=SC2016 # backticks and ** are literal markup
sed 's|^skip.text=.*|skip.text=See `**/*.log` and **use `x` here** plus `{{key}}`.|'     "${S}/i18n/fr.lang" > "${S}/i18n/t" && mv "${S}/i18n/t" "${S}/i18n/fr.lang"
TM_SITE_DIR="$S" bash "$BUILD" --out "${WORK}/code" >/dev/null 2>&1
assert_file_contains "${WORK}/code/index.html" '>See <code>**/*.log</code> and <strong>use <code>x</code> here</strong> plus <code>{{key}}</code>.</a>'     "code spans stay literal, including ** and {{, and bold may wrap a code span"

S="$(fresh_site langname)"
# Write \u00a0 with a shell single-quoted string: GNU sed and gawk would
# treat it as an escape and not leave the six-character sequence.
while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
        meta.lang_name=*) printf '%s\n' 'meta.lang_name=Fran\u00a0<ais>' ;;
        *) printf '%s\n' "$line" ;;
    esac
done < "${S}/i18n/fr.lang" > "${S}/i18n/t" && mv "${S}/i18n/t" "${S}/i18n/fr.lang"
TM_SITE_DIR="$S" bash "$BUILD" --out "${WORK}/langname-out" >/dev/null 2>&1
assert_file_contains "${WORK}/langname-out/en/index.html" 'lang="fr">Fran&nbsp;&lt;ais&gt;</a>'     "language names are escaped and \u00a0 becomes &nbsp;"

S="$(fresh_site unclosed)"
sed 's|<h1>tm-exclusions</h1>|<h1>{{unclosed</h1>|' "${S}/src/index.template.html" > "${S}/src/t.html"     && mv "${S}/src/t.html" "${S}/src/index.template.html"
assert_output_contains "unclosed placeholder" "an unclosed placeholder in the template fails"     env TM_SITE_DIR="$S" bash "$BUILD" --check

echo ""
echo "--- Version overrides ---"
S="$(fresh_site veroverride)"
TM_SITE_DIR="$S" TM_SITE_VERSION="v9.8.7" TM_SITE_VERSION_LIST="1.0.0, 9.8.7" \
    bash "$BUILD" --out "${WORK}/ver" >/dev/null 2>&1
assert_file_contains "${WORK}/ver/en/index.html" "releases/tag/v9.8.7" "TM_SITE_VERSION overrides the current tag"
assert_file_contains "${WORK}/ver/en/index.html" "1.0.0, 9.8.7" "TM_SITE_VERSION_LIST overrides the published list"
assert_file_contains "${WORK}/ver/en/index.html" "<strong>2</strong>" "overridden list sets the published-version count"
assert_file_lacks_regex "${WORK}/ver/en/index.html" 'v1\.4\.' "override hides the real release tags from the install and results lines"

S="$(fresh_site badver)"
assert_output_contains "TM_SITE_VERSION must be vX.Y.Z" "an invalid TM_SITE_VERSION fails" \
    env TM_SITE_DIR="$S" TM_SITE_VERSION="not-a-version" bash "$BUILD" --check

test_summary
