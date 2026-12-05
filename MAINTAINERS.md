# Maintainers

This file lists the people who have access to sensitive project resources, and describes their roles.

## Current maintainers

| Name | GitHub | Role |
|------|--------|------|
| Quentin Veys | [@qveys](https://github.com/qveys) | Sole maintainer |

Quentin is also the only GitHub collaborator on this repository (admin). There are no teams.

## Sensitive resources

The maintainer has access to:

- **Repository administration** on [qveys/tm-exclusions](https://github.com/qveys/tm-exclusions), including settings, collaborators, and security advisories.
- **Repository rulesets**:
  - `master` — required pull requests (squash only), signed commits, linear history, required status checks, CodeQL, and Copilot code review. Branch deletion, force-pushes, and direct creation of `master` are blocked. This ruleset has **no bypass actors**.
  - `release/*` — signed commits, linear history, no deletion or force-pushes. [@qveys](https://github.com/qveys) can bypass it.
  - tags `v*` — signed tags, no update, deletion, or force-pushes. [@qveys](https://github.com/qveys) can bypass it.
- **GitHub Actions secrets** on this repository: `HOUSEKEEPER_PRIVATE_KEY` (private key of the Housekeeper GitHub App). The App is identified by its public Client ID (`Iv23lit6RUopXahrI5WB`), overridable via the `HOUSEKEEPER_CLIENT_ID` repository variable. Handling, rotation, and the rule that secrets never enter the repository are in [`SECURITY.md`](SECURITY.md#secrets).
- **The Housekeeper GitHub App** (Client ID `Iv23lit6RUopXahrI5WB`). [`.github/workflows/release.yml`](.github/workflows/release.yml) mints a short-lived token with `contents: write` on this repository, and a second token scoped to [qveys/homebrew-tools](https://github.com/qveys/homebrew-tools) to update the official Homebrew formula after a `v*` tag (no PAT fallback). [`.github/workflows/auto-patch.yml`](.github/workflows/auto-patch.yml) can use the same App; that workflow is currently disabled.
- **The official Homebrew tap** [qveys/homebrew-tools](https://github.com/qveys/homebrew-tools), which ships `Formula/tm-exclusions.rb` to users who `brew tap qveys/tools` and `brew install tm-exclusions`.
- **GitHub Pages**. The project site is <https://qveys.github.io/tm-exclusions/>, built from this repository by [`.github/workflows/pages.yml`](.github/workflows/pages.yml) and deployed to the `github-pages` environment. There is no custom domain.

## Roles and responsibilities

### Maintainer

- Decides what is merged to `master` (squash merges only) and when to cut a release (`make release` then `make tag`).
- Keeps rulesets, Actions permissions, secrets, and the Housekeeper App installation accurate.
- Reviews security reports as described in [`SECURITY.md`](SECURITY.md) and publishes fixed versions.
- Updates this file when access or roles change.

### Contributors

Anyone may open a pull request from a fork. Contributors do not have write access, cannot manage secrets or rulesets, and cannot publish releases. Pull requests from external contributors need a maintainer to approve GitHub Actions before workflows run. See [`CONTRIBUTING.md`](CONTRIBUTING.md) for how to propose a change.

### Automated bots

These accounts or apps help with reviews and maintenance. They are not maintainers and do not receive a human vote:

- **Dependabot** — weekly version-update pull requests for GitHub Actions pins and for the markdownlint toolchain in [`.github/tools/markdownlint`](.github/tools/markdownlint). Dependabot security updates are also enabled. See [`docs/DEPENDENCIES.md`](docs/DEPENDENCIES.md).
- **CodeRabbit** — automated pull request review. The `CodeRabbit` check is required on `master`.
- **GitHub Copilot code review** — enabled by the `master` ruleset (draft pull requests are not reviewed automatically).
- **Housekeeper GitHub App** — used by the release workflow (and the disabled auto-patch workflow) to mint short-lived tokens, as described above. It is not a bypass actor on the `master` ruleset.

Other repository automation (issue/PR triage, stale labels, Scorecard, CodeQL) runs as GitHub Actions with the permissions declared in [`.github/workflows/`](.github/workflows/).

## Granting write access

Before anyone is given write access, admin access, or access to secrets or ruleset bypass, the current maintainer does all of the following:

1. **Reviews contribution history** — a record of sustained, good-quality pull requests to this project, not a single change.
2. **Verifies identity** — confirms that the GitHub account is the person the maintainer has been working with, using that contribution history and, if needed, a side channel (for example email already used on signed-off commits).
3. **Requires two-factor authentication** on that GitHub account.
4. **Grants least privilege** — write access before admin; repository secrets and ruleset bypass only if the role cannot work without them.
5. **Records the change** in this file (name, GitHub handle, and the access granted).

Opening a pull request from a fork does not require this process.

## Becoming a maintainer

The project currently has a single maintainer. A new maintainer is added only when [@qveys](https://github.com/qveys) has completed the checks above, invites them as a collaborator, grants the access they need, and records them in this file. There is no other path to repository admin, secrets, or ruleset bypass.
