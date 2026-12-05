# Threat model

This is the project's security assessment: the most likely and most impactful problems that could arise in `tm-exclusions`, what already mitigates them, and what remains. It should be updated when features or trust boundaries change.

Last reviewed: 2026-12-05.

The CLI's behaviour is described in [`ARCHITECTURE.md`](ARCHITECTURE.md). How to report a vulnerability is in [`SECURITY.md`](../SECURITY.md).

## System

`tm-exclusions` is a Bash CLI that manages macOS Time Machine exclusions for regenerable developer data. It reads a built-in catalog (`default.conf`), optional user files (`~/.config/tm_exclusions/custom.conf` and `TM_EXCLUSIONS_EXTRA_CONF`), and environment variables, then calls `tmutil` (and sometimes `sudo tmutil … -p`) to add or remove exclusions. It is distributed as a script (Homebrew or `make install`); there is no network service and no persistent privileged daemon.

## Actors

- **The user** on their Mac, who runs the tool, edits configuration, and may enter a sudo password.
- **The maintainer** ([@qveys](https://github.com/qveys)), who merges changes, publishes tags, and holds repository secrets. See [`MAINTAINERS.md`](../MAINTAINERS.md).
- **External contributors**, who open pull requests from forks and have no write access.
- **GitHub Actions** runners, the **Housekeeper GitHub App**, and **Dependabot**, which operate on the repository and, for releases, on the [qveys/homebrew-tools](https://github.com/qveys/homebrew-tools) tap.
- **Review bots** (CodeRabbit, GitHub Copilot code review), which comment on pull requests but cannot merge.
- **Homebrew users**, who install a formula that points at a GitHub release tarball.
- **macOS Time Machine / `tmutil`**, treated as a trusted platform component.

## Assets

- The user's Time Machine backups (data that should still be restoreable).
- The Time Machine exclusion state on the machine (extended attributes and privileged fixed-path exclusions).
- User configuration and environment overrides.
- The source repository, signed `v*` tags, and GitHub Releases.
- The official Homebrew formula (URL, version, and SHA-256 of the tarball).
- Actions secrets (`HOUSEKEEPER_PRIVATE_KEY`, `HOMEBREW_TOKEN`) and the maintainer's GitHub account.
- The documentation site at <https://qveys.github.io/tm-exclusions/>.

## Trust boundaries

- The built-in catalog and locale files shipped with the install versus user-supplied config and environment variables.
- The dynamic scan, which only walks `$HOME` (depth 6), versus static `path` rules, which may target locations outside `$HOME` (for example `/private/var/folders` or `/Library/Developer/CoreSimulator`).
- Untrusted pull request content versus workflows that can write to the repository, create releases, or update the Homebrew tap.
- This repository versus the separate tap repository that Homebrew users actually install from.
- The tool versus `tmutil` and macOS, which ultimately apply exclusions.

## Threats and mitigations

### Config injection

A crafted config line, environment variable, or CLI argument could be turned into a shell command (for example by `eval` or an unquoted `tmutil` invocation).

**Mitigations that exist today:**

- Config files are pipe-delimited data (`type|target|reason`). They are parsed, not executed. The script does not `source` or `eval` config files (locale files are `source`d from the packaged `locales/` tree; `TM_EXCLUSIONS_LOCALES_DIR` is ignored when the process is running as root).
- Only a leading `$HOME` or `~` is expanded in path-style targets. `scripts/check-conf.sh` rejects other `$` variables and unknown entry types; that check runs in `make check`, in CI, and on staged `.conf` files in the pre-commit hook.
- Paths are passed to `tmutil` and `sudo tmutil` as quoted arguments, not interpolated into a shell string.
- Category markers strip control characters and `|` so they cannot break internal delimiters.
- The dynamic scan skips paths that contain newlines.

### sudo / tmutil misuse

A rule or a bug could cause the tool to run `sudo tmutil` more broadly than intended, or to feed attacker-controlled data into a privileged command.

**Mitigations that exist today:**

- Privileged `sudo tmutil … -p` is used only when the path is outside `$HOME` and the user cannot write it (or when setting a non-privileged attribute fails, for example because of an ACL or SIP). User-writable paths, including some locations outside `$HOME` such as `/opt/homebrew/Cellar`, use unprivileged `tmutil addexclusion`.
- `--dry-run` only calls `sudo -n` and never prompts. Non-interactive runs without a cached sudo credential record the path as privilege-blocked and do not prompt.
- In an interactive apply, the sudo password is requested at most once; a failed prompt blocks later privileged paths without asking again.
- `make install` does not wrap the payload in `sudo sh -c`.

### Path traversal outside `$HOME`

A `..` segment, a symlink, or a typo could exclude (or protect) a different tree than the one the rule names, including locations outside `$HOME`.

**Mitigations that exist today:**

- `scripts/check-conf.sh` requires path, prune, and keep targets to start with `/`, `~`, or `$HOME`, and rejects `..` components. Shipped catalog files are checked in CI.
- `keep` rules are compared on physical paths so a symlink or a `..` spelling cannot slip an exclusion past a protected target. A `keep` also blocks exclusion of an ancestor (excluding the parent would defeat the keep).
- The dynamic `pattern` scan is `find "$HOME" -maxdepth 6`. Patterns in the catalog are directory names; `check-conf.sh` rejects a `/` in a pattern.
- `normalize_path()` resolves `.` and `..` and, when the prefix exists, the physical directory.

Static `path` rules **may** target locations outside `$HOME`. That is intentional (system caches). It is not a sandbox that confines every exclusion to `$HOME`.

### Excluding data the user still needs (silent backup loss)

The most likely serious failure is operational: the tool excludes unique or hard-to-replace files, and the user only discovers it when restoring a backup.

**Mitigations that exist today:**

- The default catalog is aimed at regenerable caches and build artifacts. Rules that may hold unique data are left commented as opt-in (for example Xcode archives, Simulator device containers, and optional VM/disk image discovery, which is off by default).
- `--dry-run` and report-only mode preview what would change. The README asks users to preview before applying.
- Users can add `keep` rules in `custom.conf` to protect a path and its descendants. `check_keeps()` reports if a kept path is already excluded.
- `--uninstall` removes exclusions that match the current rules and discovered patterns, and also drops a few retired catalog parents left behind by older versions.

### Supply chain of the release and the Homebrew formula

A trojaned tag, release tarball, or tap formula could ship a malicious script to Homebrew users.

**Mitigations that exist today:**

- `v*` tags must be signed. The tag ruleset also blocks updates, deletions, and force-pushes. Only the maintainer can bypass that ruleset.
- The release workflow downloads the GitHub archive for the tag, computes its SHA-256, and writes the URL, checksum, and version into [qveys/homebrew-tools](https://github.com/qveys/homebrew-tools). The in-repo formula carries the same checksum for the last published tarball.
- The tap is updated with a short-lived Housekeeper App token scoped to that repository when the App is installed there. `HOMEBREW_TOKEN` is only a fallback. The job fails if no token is available, rather than leaving a stale formula unnoticed.
- GitHub Actions used in that workflow are pinned to a commit SHA. See [`DEPENDENCIES.md`](DEPENDENCIES.md) and [`PACKAGING.md`](PACKAGING.md).

### CI workflow injection

Untrusted pull request titles, branch names, or workflow changes could run unexpected commands or steal credentials.

**Mitigations that exist today:**

- Pull request workflows use the `pull_request` event, not `pull_request_target`, so a fork PR gets a read-only token and does not receive repository secrets.
- The default `GITHUB_TOKEN` permission is read-only. Workflows declare `permissions:` at the top and grant write scopes only to the jobs that need them.
- Actions from forks by external contributors require manual approval before they run. Allowed actions are limited to a selected list, and SHA pinning is required.
- Untrusted strings are not interpolated into `run:` scripts for labelling or title normalisation; those steps use `actions/github-script`.
- Workflows are checked by actionlint, CodeQL (including GitHub Actions), and OpenSSF Scorecard.

### Malicious pull requests

A contributor could try to merge a change that weakens the catalog, the CLI, or CI.

**Mitigations that exist today:**

- Only the maintainer can merge to `master`. There is no bypass on that ruleset. Commits must be signed, history must be linear, and merge is squash-only.
- Required status checks include ShellCheck, smoke tests, actionlint, markdownlint, dependency review, and CodeRabbit. Review threads must be resolved. Secret scanning and push protection are enabled.
- The ShellCheck, smoke test, and dependency-review jobs run only when the pull request head is in this repository, so a fork PR does not execute the test suite or dependency review in CI.

## Residual risks

- **A user-supplied rule is honoured.** A malicious or mistaken `custom.conf`, extra config file, or `TM_EXCLUSIONS_DEFAULT_CONF` override can exclude any path the process is allowed to change, including privileged fixed-path exclusions when sudo is available. The tool cannot tell unique data from regenerable data beyond the catalog and `keep` rules the user maintains.
- **`keep` cannot undo a parent exclusion.** Time Machine will not include a child of an excluded parent. Damage may only be obvious at restore time.
- **Runtime parsing is not identical to `check-conf.sh`.** The shipped catalog is validated in CI, but a hand-edited user config is not forced through that script before a run.
- **No second human is required to merge.** The `master` ruleset requires zero approving reviews. A compromised maintainer account can merge and, with the tag ruleset bypass, publish a tag. A compromised `HOUSEKEEPER_PRIVATE_KEY` or `HOMEBREW_TOKEN` can update the Homebrew tap on the next release job.
- **GitHub Releases themselves are not attested.** Trust in a binary distribution rests on the signed tag and on the SHA-256 recorded in the Homebrew formula, not on a signed release manifest or provenance attestation.
- **Fork pull requests are not fully tested in CI.** Smoke tests, ShellCheck, and dependency review are skipped for heads outside this repository. The maintainer should run `make check` locally before merging a fork. Dependency review is also configured with `continue-on-error: true`.
- **Auto Patch is disabled.** [`.github/workflows/auto-patch.yml`](../.github/workflows/auto-patch.yml) is present but disabled. Re-enabling it would again allow CI, using the Housekeeper App, to bump the version and push a tag without a release pull request. The `master` ruleset currently has no bypass actor, so that workflow cannot push to `master` as it stands.

`tmutil` itself, macOS, and issues that cannot be reproduced on a stock macOS install are out of scope, as in [`SECURITY.md`](../SECURITY.md).
