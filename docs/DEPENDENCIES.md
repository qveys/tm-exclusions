# Dependencies

This document describes how the project selects, obtains, and tracks its dependencies.

## Runtime

The CLI is a Bash script. It has **no language package manager and no third-party runtime libraries**.

It is meant to run on a stock macOS install with:

- macOS with Time Machine (`tmutil`)
- Bash 3.2 or later (the shell macOS ships)
- `sudo`, only when a rule targets a system path the user cannot write

The same rule is in [`CONTRIBUTING.md`](../CONTRIBUTING.md) and the pull request template: new external runtime dependencies are not accepted. The website build ([`scripts/build-site.sh`](../scripts/build-site.sh)) uses only Bash and awk. Optional developer tools (tmux, Python, a newer Bash for faster local tests) are not required to use or install the CLI.

Users get the script and its built-in catalog from:

- the official Homebrew tap: `brew tap qveys/tools` then `brew install tm-exclusions` ([qveys/homebrew-tools](https://github.com/qveys/homebrew-tools)), whose formula records the release tarball URL, version, and SHA-256; or
- a source checkout (`make install`, or `brew install --formula ./Formula/tm-exclusions.rb`).

The in-repo formula ([`Formula/tm-exclusions.rb`](../Formula/tm-exclusions.rb)) declares `depends_on :macos` only. After each `v*` tag, [`.github/workflows/release.yml`](../.github/workflows/release.yml) recomputes the tarball SHA-256 and updates the tap. Details are in [`PACKAGING.md`](PACKAGING.md).

## CI and development tools

CI does not pull runtime dependencies for the product. It installs tools used to lint, test, and scan the repository, with versions pinned:

- **GitHub Actions** in [`.github/workflows/`](../.github/workflows/) are pinned to a full commit SHA (the repository requires SHA pinning).
- **ShellCheck**, **actionlint**, and **lychee** are downloaded from their official GitHub releases; the workflow checks a SHA-256 checksum before installing the binary.
- **markdownlint-cli2** is installed with `npm ci --ignore-scripts` from the lockfile in [`.github/tools/markdownlint`](../.github/tools/markdownlint). When the runner does not already provide Node.js 22 or later, the workflow installs a pinned official Node.js binary, also verified by SHA-256.

These tools are not shipped to end users.

## Tracking

- **Dependabot version updates** ([`.github/dependabot.yml`](../.github/dependabot.yml)) open weekly pull requests on `master` for `github-actions` (workflow pins) and for the `npm` ecosystem in `.github/tools/markdownlint`.
- **Dependabot security updates** are enabled on the repository.
- **Dependency review** runs on pull requests whose head branch is in this repository ([`.github/workflows/security.yml`](../.github/workflows/security.yml)) and is a required status check on `master`. The merge and release rules for vulnerability severity are in [`SECURITY.md`](../SECURITY.md#dependency-vulnerabilities).
- **OpenSSF Scorecard** ([`.github/workflows/scorecard.yml`](../.github/workflows/scorecard.yml)) publishes supply-chain checks, including pinned dependencies. Results: <https://scorecard.dev/viewer/?uri=github.com/qveys/tm-exclusions>.

A new CI tool should follow the same pattern: pin a version (SHA and/or a verified checksum, or a lockfile) and, when it has a supported package ecosystem, add it to Dependabot.
