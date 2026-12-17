# AGENTS.md

This file provides guidance to AI agentic LLM CLI tools when working with code in this repository.

## Project overview

- `tm-exclusions` is a Bash CLI (`tm_exclusions.sh`) for managing macOS Time Machine exclusions for regenerable developer data. User-visible strings live in `locales/{en,fr}.sh`, sourced at runtime.
- It is config-driven: built-in rules come from the resolved default config (`resolve_default_conf()` in `tm_exclusions.sh` — e.g. `config/default.conf` in a repo checkout, `.../share/tm-exclusions/default.conf` when installed, or `$TM_EXCLUSIONS_DEFAULT_CONF` when set); user rules come from `~/.config/tm_exclusions/custom.conf`.
- Behavior and docs must stay aligned: when implementation changes, update `README.md`, tests in `tests/`, and `docs/ARCHITECTURE.md` when architectural behavior changes.

## Maintainer docs

- **`MAINTAINERS.md`** — project members, roles, and access to sensitive resources.
- **`docs/DEPENDENCIES.md`** — how runtime and CI dependencies are selected, obtained, and tracked.
- **`docs/THREAT_MODEL.md`** — security assessment (actors, threats, mitigations).
- **`docs/PACKAGING.md`** — `make install` vs Homebrew, tap release automation.
- **`docs/I18N.md`** — English/French strings in `locales/{en,fr}.sh`, sourced at runtime.
- **`docs/DEV_TOOLING.md`** — `.cursor` / `AGENTS.md` vs archived `.claude/`.
- Root **`CLAUDE.md`** — stub for Claude Code; points here.

## Core development commands

- Show available make targets and manage the dev environment:
  - `make help`
  - `make version`
  - `make setup`
  - `make check-hooks`
- Run all checks:
  - `make check`
- Lint shell scripts:
  - `make lint`
- Optional documentation and workflow linters (not part of `make check`; each target fails with an install hint if the tool is missing, typically `brew install …`):
  - `make lint-workflows` (actionlint)
  - `make lint-docs` (markdownlint-cli2)
  - `make check-links` (lychee, network)
- Validate config file syntax (`type|target|reason`, `$HOME` usage, path traversal):
  - `make check-conf`
  - `bash scripts/check-conf.sh [file ...]` (defaults to `config/*.conf`; exit 1 on syntax errors)
- Verify locale key parity (`MSG_*` in `locales/en.sh` vs `locales/fr.sh`):
  - `make check-i18n`
  - `bash scripts/check-i18n.sh [en_file fr_file]` (reports `file:line` of keys missing from the other locale; exit 1 on mismatch)
- Run smoke tests:
  - `make test`
- Concise pass/fail summary (totals + only failed assertions):
  - `make test-summary`
- Run the smoke test script directly:
  - `bash tests/smoke.bats-like.sh`
- Scaffold a new category in `config/default.conf` (validated; `--dry-run` previews): `scripts/add-category.sh --name <Name> --add <type> <target> <reason> [--add …]`; see `CONTRIBUTING.md`.
- Install locally:
  - `make install`
- Uninstall:
  - `make uninstall`
- Run CLI without installing:
  - `bash tm_exclusions.sh --help`
  - `bash tm_exclusions.sh --dry-run`

## Single-test / focused validation workflow

- There is no native per-test selector in `tests/smoke.bats-like.sh` (it runs end-to-end smoke checks).
- For focused validation of one behavior, run the CLI command for that behavior directly (example: `bash tm_exclusions.sh --lang fr --help`) and/or execute a small isolated scenario with a temporary `HOME`.

## Architecture map (big picture)

- Entrypoint: `main()` in `tm_exclusions.sh`.
  - Pre-scans args for early language/quiet behavior.
  - Parses args into mode (`apply`, `dry-run`, `report-only`, `uninstall`) or config subcommands (`--init`, `--add`, `--list`, `--edit`).
  - Runs environment detection (`tmutil` availability, macOS check).
  - Loads merged config.
  - Applies static path processing, then dynamic pattern scanning.
  - Generates and persists a report (default `~/.config/tm_exclusions/last_report.txt`; overridable via `setting|report_path`, `TM_EXCLUSIONS_REPORT`, and optional Desktop copy).
- Processing model:
  - Static rules (`path`) are handled directly.
  - Dynamic rules (`pattern`) are discovered with one consolidated `find "$HOME" -maxdepth <N> -type d \( -name <p1> -o -name <p2> … \)`. The depth defaults to 6 and can be overridden with `--scan-depth <N>`.
  - Prune rules (`prune`) do not create Time Machine exclusions. They are never excluded and nothing below them is scanned: the `find` expression stops at each existing prune zone (`-path <zone> -print -prune`, all modes), and the same prefix filter still runs on matches afterward. Static `path` rules and unguarded pattern matches prune the traversal too (outside `--uninstall`); see "Scan pruning layers" in `docs/ARCHITECTURE.md`. `TM_EXCLUSIONS_NO_SCAN_PRUNE=1` restores the full traversal.
- `tmutil` integration:
  - All Time Machine operations are wrapped via `tm_is_excluded`, `tm_add_exclusion`, `tm_remove_exclusion`.
  - On non-macOS or when `tmutil` is unavailable, wrappers simulate behavior so tests can run without mutating Time Machine state.
- Idempotency:
  - Apply mode checks existing exclusion status before adding.
  - Uninstall mode safely removes matched exclusions and supports `--force` for paths that no longer exist.

## Constraints and repo-specific rules

- Bash compatibility target is Bash 3.2+ (stock macOS). Avoid Bash 4+ features.
- Keep quoting strict and portable shell style consistent with current script.
- Config file format is `type|target|reason`; supported types are `path`, `pattern`, `pattern-if`, `prune`, `keep`, and `setting`.
  - `pattern-if` targets use `marker-glob/directory-glob`; a matching regular file must sit beside the candidate directory.
  - `path` / `pattern` / `prune` create exclusions and filters; `keep` protects a path from ever being excluded (including by a parent rule), and `setting` configures tool behavior.
  - Raw `keep` targets must be `/...`, `~`, `~/...`, `$HOME`, or `$HOME/...` before expansion; see `parse_config_file` in `tm_exclusions.sh`.
  - Keep `config/default.conf`'s format header, the README, and this list in sync when a new type is added.
- Conventional Commits with leading emoji are enforced by local hooks in `.githooks/`.
  - Ensure hooks are active via `make setup` (also auto-bootstrapped by the Makefile).
- `.githooks/pre-commit` checks only staged files: ShellCheck on `*.sh` (`bash -n` on `locales/*.sh`), `scripts/check-conf.sh` on `*.conf`, and a non-blocking `make check-i18n` reminder when one locale is staged without the other. It lints the staged (index) content. Missing `shellcheck` warns but does not block. Bypass with `git commit --no-verify`; any `make` call re-sets `core.hooksPath` (skip the bootstrap with `TM_EXCLUSIONS_NO_HOOKS=1`); covered by `tests/test_pre_commit.sh`.

## Agent skills

### Issue tracker

Issues and specs live in GitHub Issues (`qveys/tm-exclusions`, via `gh`). See `docs/agents/issue-tracker.md`.

### Triage labels

The five triage roles map to `🚦 Status: Needs Triage`, `🚦 Status: Needs Info`, `🧷 Meta: Ready for Agent`, `🧷 Meta: Ready for Human`, and `🚦 Status: Won't Fix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `GLOSSARY.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.
