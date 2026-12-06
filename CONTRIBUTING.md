# Contributing

Thanks for considering a contribution. This is a small Bash project — keep PRs focused, scripts portable, and changes well-tested.

Project members, their roles, and who has access to sensitive resources are listed in [`MAINTAINERS.md`](MAINTAINERS.md).

## Quick start

```bash
git clone https://github.com/qveys/tm-exclusions.git
cd tm-exclusions
make setup    # install local git hooks (Conventional Commits, staged-file lint, etc.)
make check    # lint + smoke tests
```

See [`AGENTS.md`](AGENTS.md) for the full architecture, build commands, and Bash 3.2 constraints.

## Ground rules

- **Bash 3.2 compatibility only.** macOS ships Bash 3.2. No associative arrays, no `mapfile`/`readarray`, no `${var,,}`. `make lint` enforces this with ShellCheck.
- **No external runtime dependencies.** The CLI must work on a stock macOS install. How those requirements, the Homebrew formula, and CI tools are selected, obtained, and tracked is described in [`docs/DEPENDENCIES.md`](docs/DEPENDENCIES.md).
- **`--dry-run` first.** Any change to `tmutil` calls must be testable in dry-run mode.
- **Keep tests deterministic.** `tests/smoke.bats-like.sh` runs against `--dry-run`; it must not require sudo or real `tmutil` state.
- **Never load a script with `source <(…)` in tests** (silent false green under Bash 3.2: it returns 0 without defining anything). Write it to a temporary file with `write_functions_file`, `source` that file, then call `require_functions` (both in `tests/test_helpers.sh`); `test_summary` fails a suite that ran no assertion.
- **Tests run under the pinned `/bin/bash`.** That is Bash 3.2 on macOS, which is what the project targets; on Linux `/bin/bash` is the system bash, so Linux CI does not check 3.2. The Makefile pins `TEST_BASH` to `/bin/bash` and exports a `bash` symlink to it first in `PATH` (`TEST_SHIM_DIR`, also set up by `tests/test_helpers.sh` for direct suite runs), so every `bash` the suites or their children start uses it — including `env`, shebangs and hook internals. Each suite prints its own shell version and the shim target (`test shell: …; test interpreter: …`) on stderr. Tests that rebuild `PATH` from scratch must keep `${TEST_SHIM_DIR}` first.

## Tests

Run the suites locally with `make test`. Run the full gate with `make check` (ShellCheck, config validation, locale parity, website texts, then the same suites). `make test-summary` runs the same suites quietly and prints only the totals and the failures.

`make test` runs every file under `tests/` that the Makefile lists, in this order: the main smoke suite (`tests/smoke.bats-like.sh`), then dedicated suites for safety, release logic, the config validator, locale parity, the website build, the test shim, category sections, the dynamic scan and its pruning, `test-summary`, the apps and PATH inventories, the pre-commit hook, the end-of-run banner, category scaffolding, the loader guard, temporary-file signal handling, the optional tmux interface, status prefetch, traces, `$HOME` edge cases, uninstall edge cases, and version display. Some suites skip parts when a tool is missing (for example tmux). They run against `--dry-run` or in-process helpers; they must not need sudo or a real Time Machine volume. Ground rules for writing tests are above.

### Continuous integration

On every push to `master`, and on every pull request whose head branch is in this repository, [`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs **ShellCheck** (`make lint`) and **Smoke tests** (`make test`). Both checks are required on `master`. actionlint, markdownlint, and dependency review run in their own workflows.

Pull requests from forks do not run ShellCheck, the smoke suites, or dependency review in CI (those jobs only start when the head branch is in this repository). The maintainer should run `make check` locally before merging a fork.

### Reading the results

Each suite prints `PASS` or `FAIL` per assertion, then a `Tests run / Passed / Failed` summary. A single failed assertion makes the suite — and `make test` / `make check` — exit non-zero. In GitHub Actions, open the **Smoke tests** job and read the same summaries in the log; a red required check means the pull request cannot be merged until it is green (or the change is dropped).

### What must be tested

Every **bug fix** and every **feature or behaviour change** must add or update tests in `tests/`. A behaviour change (a major change for this rule) is any change that alters command-line flags, exit codes, config format, which paths are excluded or scanned, privilege or `sudo` behaviour, install or uninstall, or release packaging. Documentation-only, typo, and comment-only changes do not need new tests.

### Timing

On the reference Apple M4 Pro, aim for a median below three minutes for `make test` with Bash 5 on PATH, Python 3 and tmux installed. Run `time make test` three times in succession and compare the assertion totals printed by each suite. Record the shell version and any reported skips so the runs exercise the same cases.

Use `time bash tests/test_tmux_ui.sh` to measure a single suite. The tmux fixture waits for session closure on its private socket. The Homebrew smoke scenarios run real directory discovery and disk measurement on tiny application bundles. Keep a fresh capture for each CLI scenario and reuse it for all assertions on that invocation.

## Pre-commit checks

`make setup` also activates the [`pre-commit`](.githooks/pre-commit) hook: staged `.sh` files are checked with ShellCheck, staged `.conf` files with `scripts/check-conf.sh`, and editing one locale file without the other prints a reminder (`make check-i18n`). It only inspects staged files (their **staged content**, so a partially staged file is judged on what will be committed), so it is fast; `make check` remains the full gate.

Skip it for one commit with `git commit --no-verify`. There is no one-line permanent opt-out: any `make` invocation (even `make help`) sets `core.hooksPath` back to `.githooks` — reporting on stderr a different local value it replaces — and the fallback hooks installed by `make setup` in `.git/hooks` restore it on the next commit, checkout or merge, so `git config --unset core.hooksPath` only lasts until then. `TM_EXCLUSIONS_NO_HOOKS=1 make …` skips the automatic `make` bootstrap (an explicit `make setup` still installs the hooks); to disable the hooks for a clone, unset `core.hooksPath`, export `TM_EXCLUSIONS_NO_HOOKS=1` and delete the fallbacks in `$(git rev-parse --git-common-dir)/hooks`.

## Optional documentation and workflow checks

These are **not** part of `make check`, so a contributor without the tools can still run the full local gate. CI runs them after installing pinned binaries: actionlint and markdownlint in [`.github/workflows/lint.yml`](.github/workflows/lint.yml) (markdownlint-cli2 via `npm ci` and the lockfile in [`.github/tools/markdownlint`](.github/tools/markdownlint)), and lychee in [`.github/workflows/links.yml`](.github/workflows/links.yml). If you have the tools, run them before a documentation or workflow change:

```bash
make lint-workflows   # actionlint — brew install actionlint
make lint-docs        # markdownlint-cli2 — brew install markdownlint-cli2
make check-links      # lychee (network) — brew install lychee
```

`make check-links` uses `lychee.toml` (429 is accepted so badge CDNs do not flake). If `GITHUB_TOKEN` is unset, the target reuses `gh auth token` when the GitHub CLI is logged in, which avoids rate limits on `github.com` links. A `.lycheecache` file is written in the checkout (gitignored) to speed up later runs.

## Adding an exclusion category

```bash
scripts/add-category.sh --dry-run --name "Deno" \
  --add path '$HOME/.deno/cache' 'Deno cache — re-downloaded' \
  --add pattern '.deno' 'Deno project cache'
```

Drop `--dry-run` to write it (run without `--name`/`--add` in a terminal to be prompted). The script validates the fields (`path`, `pattern`, `prune` or `keep`; no empty value, `|` or newline), refuses an existing category or rule, inserts the `#@Name` section into `config/default.conf` following its layout (`path`/`keep` before the pattern banner, `pattern` before the prune banner, `prune` at the end), and replaces the files only if `scripts/check-conf.sh`, `scripts/check-i18n.sh` and the checks below pass. A leading `~` is written as `$HOME`. Category names are not localized: the CLI prints the `#@` label as written (only "Uncategorized" is translated), so no `locales/*.sh` key is written. The script also bumps `EXPECTED_CATEGORY_COUNT` in `tests/smoke.bats-like.sh` (the single source of the category count) and, unless `--skip-tests` is given, runs `make check` (lint + tests) on a copy of the repository (next to the checkout, or under `$HOME` when the checkout itself is under `TMPDIR` or `/var/folders`) before touching any real file; the two real files are then overwritten in place and restored if anything fails, so they are both updated or both untouched; with `--skip-tests`, run `make check` yourself. Only one run may edit a tree at a time (`.add-category.lock`, taken through an `O_EXCL` guard file because some `mkdir` implementations, e.g. uutils coreutils, are not exclusive under a race). `config/default.conf` and the smoke test must be regular files (symbolic links are refused). Known limit: a signal in the few microseconds between creating the lock and recording its ownership, or a SIGKILL during the final restore, can leave a stale `.add-category.lock` or `.add-category.lock.guard` or an unrestored file; remove them by hand and check `git status`.

## Editing the website

The site at <https://qveys.github.io/tm-exclusions/> is generated: there is **one HTML template** and **one text file per language**, so the pages cannot drift apart.

| File | Role |
|---|---|
| `site/src/index.template.html` | Page structure, shared by every language (numbers, commands and technology names live here) |
| `site/i18n/<code>.lang` | All the text of one language, one `key=value` per line (`fr.lang` is the default, served at `/`; `en.lang` is served at `/en/`) |
| `site/styles.css`, `site/.nojekyll` | Copied as they are |
| `docs/assets/` | Static assets copied into `_site/assets/` (the terminal demo GIF and the social preview image) |
| `docs/demo/` | Sources and notes to regenerate `docs/assets/demo.gif` (`docs/demo/generate.sh`) and `docs/assets/social-preview.png` (`docs/demo/generate-social-preview.sh`) |
| `scripts/build-site.sh` | Builds `_site/` (git-ignored); Bash and awk only, no other dependency |

- **Change a text**: edit the key in the language file(s) and rebuild with `scripts/build-site.sh`, then open `_site/index.html`. Titles, meta and Open Graph descriptions, `aria-label`s and the language switch come from the same files. Lines starting with `#` are comments. A value is one line; `**bold**`, `` `code` `` and `[text](url)` are the only markup, everything else is HTML-escaped. Write a non-breaking space as `\u00a0`.
- **Change the structure**: edit the template, using `{{key}}` (text with inline markup), `{{@key}}` (plain text, for attributes) or `{{$name}}` (generated blocks: `lang`, `canonical`, `stylesheet`, `asset_prefix`, `hreflang_links`, `og_locale_alternates`, `lang_links`, `og_image`, `version_count`).
- **Add a language**: copy `site/i18n/en.lang` to `site/i18n/<code>.lang` (a code such as `nl` or `pt-br`), translate the values, and set `meta.lang_name` (the name shown in the switch, in its own language) and `meta.og_locale` (for example `nl_BE`). The page is published at `/<code>/` and every page gets the link and the `hreflang` alternate automatically.
- **Check without building**: `make check-site` (or `scripts/build-site.sh --check`). It fails when a language file lacks a key that another defines, when the template uses an unknown key or leaves one unused, or when a value is malformed. `make test` runs it too, so CI enforces it.
- **Release numbers** (`{tag}`, `{version_list}`, `{version_count}`) are filled at build time from the repository's SemVer tags (`vX.Y.Z`). Do not hard-code them in the language files. A new GitHub Release republishes the site (the Pages workflow also runs on `release: published`). Locally, `git fetch --tags` so the build sees every release; `TM_SITE_VERSION` and `TM_SITE_VERSION_LIST` override the values for tests.

The Pages workflow runs `scripts/build-site.sh` and publishes `_site/`. The `github-pages` environment must allow both the `master` branch and tags matching `v*`. On a release event, GitHub checks the event ref (the tag), not the branch that `actions/checkout` uses to build the site. With selected branch and tag restrictions, the deploy job is rejected if no tag rule matches the release tag, and the site stays unchanged.

## Commit style

Conventional Commits with a leading emoji, enforced by the local [`commit-msg`](.githooks/commit-msg) hook (active when `core.hooksPath = .githooks`, set up by `make setup`). Examples:

```text
✨ feat(config): expand default catalog to N rules
🐛 fix(scan): handle paths with spaces under $HOME
📝 docs: clarify uninstall semantics
🔧 chore(ci): bump actions/checkout to v5
```

All commits to `master` must be **GPG-signed** (enforced by repository ruleset). Configure once:

```bash
git config --global user.signingkey <YOUR_KEY_ID>
git config --global commit.gpgsign true
git config --global tag.gpgsign true
```

## Developer Certificate of Origin

By contributing, you certify that you have the right to submit the work and that you agree to the [Developer Certificate of Origin](https://developercertificate.org/). Please sign off every commit:

```bash
git commit -s
```

That adds a `Signed-off-by: Your Name <email>` trailer. It is separate from the GPG (or SSH) signature required on `master`.

## Pull requests

1. Fork and branch from `master` (`feat/<topic>`, `fix/<topic>`, `chore/<topic>`).
2. Run `make check` before pushing. Sign off your commits with `git commit -s` (see [Developer Certificate of Origin](#developer-certificate-of-origin)). Add or update tests when the change is a bug fix or a behaviour change (see [Tests](#tests)).
3. Open the PR against `master`. The PR template walks you through the checklist.
4. CI must be green: ShellCheck and smoke tests ([`ci.yml`](.github/workflows/ci.yml)), actionlint and markdownlint ([`lint.yml`](.github/workflows/lint.yml)), dependency review, and label/title normalization. The lychee link check ([`links.yml`](.github/workflows/links.yml)) runs on pull requests that touch documentation (and once a week on `master`).
5. Squash merges only.

## Releasing (maintainer)

```bash
make release VERSION=x.y.z   # opens release PR
# after merge:
make tag VERSION=x.y.z       # pushes signed tag, triggers release.yml
```

The `tag` ruleset enforces signed annotated tags. `make tag` fails fast if `user.signingkey` is unset.

The release workflow also attaches a deterministic source archive (`tm-exclusions-<tag>.tar.gz`), a `SHA256SUMS` file, and a Sigstore provenance bundle (`*.intoto.jsonl`). The Homebrew formula still uses GitHub's auto-generated tag archive; that URL does not change. See [Verifying a release](SECURITY.md#verifying-a-release) and [`docs/PACKAGING.md`](docs/PACKAGING.md).

## Reporting issues

- Bugs → use the **Bug report** issue template.
- Feature requests → use the **Feature request** issue template.
- Security → see [`SECURITY.md`](SECURITY.md). Do not open a public issue.
