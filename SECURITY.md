# Security Policy

## Supported versions and support window

Only the **latest published minor** receives bug fixes and security updates. Those fixes land on `master` and in the next tagged release of that minor.

A release **stops receiving security updates as soon as the next minor is published**. For example, when `v1.5.0` is tagged, every `v1.4.x` release is no longer supported. There are no backported patches. Upgrade to the latest tagged version.

| Version | Bug fixes | Security updates |
|--------:|:---------:|:----------------:|
| Latest published minor | ✅ | ✅ |
| Previous minors | ❌ | ❌ |

General support (questions, bug reports that are not security reports) is through [GitHub issues](https://github.com/qveys/tm-exclusions/issues), on a best-effort basis. There is no guaranteed response time for those issues. Security reports follow the process below.

## Reporting a Vulnerability

**Do not open a public issue for security reports.**

Use GitHub's private vulnerability reporting:

1. Go to [Security advisories](https://github.com/qveys/tm-exclusions/security/advisories/new).
2. Fill in the form with reproduction steps and impact.
3. The maintainer is notified privately and will acknowledge within 7 days.

If GitHub's flow is unavailable, email `contact@quentinveys.be` with subject prefix `[tm-exclusions security]`.

## Scope

This project is a Bash CLI that calls `tmutil` to manage Time Machine exclusions on macOS. Reports of interest:

- Command injection via crafted config entries, env vars, or CLI arguments.
- Unintended privilege escalation (e.g. `sudo` invocation paths that read attacker-controlled data).
- Path traversal that causes exclusions outside `$HOME` / configured roots.
- Workflow injection in `.github/workflows/` (untrusted PR title/body landing in `run:` blocks).

Out of scope: behaviour of `tmutil` itself, macOS system-level issues, and theoretical issues without a reproducible exploit on a stock macOS install.

## Security assessment

A security assessment of the most likely and impactful threats, the attack surface (entry points and critical code paths), existing mitigations, and residual risks is in [`docs/THREAT_MODEL.md`](docs/THREAT_MODEL.md). Update that document when adding features or breaking changes.

## Secrets

Secrets belong only in GitHub Actions secrets for this repository. They must never be committed, written into workflow logs, or pasted into issues, pull requests, or chat.

The secret that exists today (name only) is:

- `HOUSEKEEPER_PRIVATE_KEY` — private key of the Housekeeper GitHub App, used to mint **short-lived** installation tokens for the release workflow (and for the disabled auto-patch workflow). The App is identified by its public Client ID (`Iv23lit6RUopXahrI5WB`), overridable via the `HOUSEKEEPER_CLIENT_ID` repository variable. The Homebrew tap is updated with that App token only; there is no PAT fallback. A leftover `HOMEBREW_TOKEN` or `HOUSEKEEPER_APP_ID` repository secret can be deleted.

Only the maintainer listed in [`MAINTAINERS.md`](MAINTAINERS.md) can read or change these secrets. Rotate every secret at least **once a year**, and **immediately** if a leak is suspected or if the set of maintainers changes.

GitHub **secret scanning** and **push protection** are enabled on the repository so that known secret formats are blocked from being pushed.

## Dependency vulnerabilities

Known vulnerabilities in repository and CI dependencies are tracked with Dependabot and reviewed on pull requests (see [`docs/DEPENDENCIES.md`](docs/DEPENDENCIES.md)).

- A pull request that introduces a **moderate or higher** known vulnerability is not merged. Dependency review (`fail-on-severity: moderate`) is a required status check on `master` for pull requests whose head is in this repository, and a failing check blocks the merge. The job does not run on pull requests from forks, so those still need a maintainer review of the dependency diff. **Low** severity findings do not fail the check.
- **Low** severity findings are tracked with Dependabot and fixed within **30 days**.
- A release is not cut while a **moderate or higher** finding remains open. Exceptions that are not exploitable in this project are recorded in the OpenVEX document below, not ignored silently.

The CLI itself has no third-party runtime libraries. Findings in CI-only tooling (for example the markdownlint install) do not ship in the Homebrew package or in what `make install` copies onto a user's machine.

## Static analysis

Pull requests and `master` are scanned with CodeQL (GitHub Actions workflows and Ruby; those are the languages GitHub Default Setup reports for this repository), **ShellCheck**, and **actionlint**.

- **High or critical** findings are fixed before merge.
- **Medium** findings are fixed within **30 days**.
- **Low** findings are handled on a best-effort basis.

A finding that is a false positive may be dismissed only with a **written justification**: the comment on the GitHub code-scanning alert, or a short comment next to a ShellCheck or actionlint suppression.

## Vulnerability publication and VEX

Once a fix is released, the project publishes what was wrong, which versions were affected, how to tell if you are affected, and how to remediate, in `CHANGELOG.md` and in a [GitHub Security Advisory](https://github.com/qveys/tm-exclusions/security/advisories), unless the reporter asks otherwise.

Machine-readable status for known findings that do not affect the released CLI is recorded in [`.vex/tm-exclusions.openvex.json`](.vex/tm-exclusions.openvex.json) (OpenVEX). That document currently states that [GHSA-238p-pmpm-9mq7](https://github.com/advisories/GHSA-238p-pmpm-9mq7) (KaTeX, a transitive dependency of the CI-only markdownlint toolchain) does not affect released assets.

## Disclosure

Coordinated disclosure preferred. Once a fix is released, credit goes in `CHANGELOG.md` and the GitHub Security Advisory unless you request otherwise.

## Verifying a release

Starting with the first release cut after this documentation landed, each GitHub Release attaches a deterministic source archive (`tm-exclusions-<tag>.tar.gz`), a `SHA256SUMS` checksum manifest, and a signed Sigstore provenance bundle (`*.intoto.jsonl`).

Verification uses two complementary checks:

- **Integrity:** `SHA256SUMS` lists the SHA-256 of the archive. `shasum` (or `sha256sum`) confirms the file was not altered after it was published.
- **Authenticity:** [GitHub Artifact Attestations](https://docs.github.com/en/actions/security-for-github-actions/using-artifact-attestations/using-artifact-attestations-to-establish-provenance-for-builds) bind that same file to a SLSA provenance statement, signed with Sigstore. The signing certificate is issued by GitHub's OIDC issuer (`https://token.actions.githubusercontent.com`) to the release workflow in this repository.

### Check the checksum

```bash
gh release download vX.Y.Z -R qveys/tm-exclusions \
  --pattern 'tm-exclusions-vX.Y.Z.tar.gz' --pattern SHA256SUMS
shasum -a 256 -c SHA256SUMS
```

Expected output (the file name matches the tag you downloaded):

```text
tm-exclusions-vX.Y.Z.tar.gz: OK
```

Confirm the archive is that version, not an older attested tarball renamed to the same file name:

```bash
tar -xOf tm-exclusions-vX.Y.Z.tar.gz tm-exclusions-vX.Y.Z/tm_exclusions.sh   | sed -n 's/^readonly VERSION="\([^"]*\)"/\1/p'
```

Expected output:

```text
X.Y.Z
```

### Check the provenance and the signer identity

Use GitHub CLI 2.102 or later (`gh attestation verify`). Pass `--signer-workflow` so verification accepts only attestations minted by this project's release workflow, not by any other workflow in the repository. Verify both the archive and `SHA256SUMS` (a replaced sums file would not have a valid attestation):

```bash
gh attestation verify tm-exclusions-vX.Y.Z.tar.gz \
  -R qveys/tm-exclusions \
  --signer-workflow qveys/tm-exclusions/.github/workflows/release.yml
gh attestation verify SHA256SUMS \
  -R qveys/tm-exclusions \
  --signer-workflow qveys/tm-exclusions/.github/workflows/release.yml
```

`--cert-oidc-issuer` defaults to `https://token.actions.githubusercontent.com` (GitHub Actions). You do not need to pass it unless you want to spell it out.

A successful run exits 0 and prints policy criteria similar to:

```text
Loaded digest sha256:<digest> for file://tm-exclusions-vX.Y.Z.tar.gz
Loaded 1 attestation from GitHub API

The following policy criteria will be enforced:
- Predicate type must match:................ https://slsa.dev/provenance/v1
- Source Repository URI must match:......... https://github.com/qveys/tm-exclusions
- Subject Alternative Name must match regex: ^https://github.com/qveys/tm-exclusions/.github/workflows/release.yml
- OIDC Issuer must match:................... https://token.actions.githubusercontent.com

✓ Verification succeeded!

The following 1 attestation matched the policy criteria
```

The digest must match the SHA-256 in `SHA256SUMS`. The expected signer identity is the workflow `.github/workflows/release.yml`.

Pin the git ref that **triggered** the workflow — this is not always the tag:

- For a release published by pushing the tag, add `--source-ref refs/tags/vX.Y.Z` (for example `refs/tags/v1.4.2`).
- For assets refreshed with **Actions → Release → Run workflow**, the attestation records the branch you launched from (usually `refs/heads/master`), even though the job checks out the tag. Use `--source-ref refs/heads/master` (or that branch). Do not pass `--source-ref refs/tags/vX.Y.Z` in that case: a genuine archive would fail. Identify the tag from the `VERSION` file in the archive and from the checksum file name, not from the source ref.

Example for a tag-push release:

```bash
gh attestation verify tm-exclusions-vX.Y.Z.tar.gz \
  -R qveys/tm-exclusions \
  --signer-workflow qveys/tm-exclusions/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z
gh attestation verify SHA256SUMS \
  -R qveys/tm-exclusions \
  --signer-workflow qveys/tm-exclusions/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z
```

To verify against the Sigstore bundle attached to the release, instead of the attestations API (useful if you are not logged in to `gh`), add the same `--source-ref` for the case above. The workflow attests the archive and `SHA256SUMS` together and uploads a single bundle named `tm-exclusions-vX.Y.Z.tar.gz.intoto.jsonl`; use that file for both subjects.

`gh release download` works on this public repository without a login since [GitHub CLI 2.96.0](https://github.com/cli/cli/releases/tag/v2.96.0). On an earlier `gh`, download the assets with `curl` instead:

```bash
base=https://github.com/qveys/tm-exclusions/releases/download/vX.Y.Z
curl -fsSL -O "$base/tm-exclusions-vX.Y.Z.tar.gz"
curl -fsSL -O "$base/SHA256SUMS"
curl -fsSL -O "$base/tm-exclusions-vX.Y.Z.tar.gz.intoto.jsonl"
```

With GitHub CLI 2.96.0 or later (or when you are already logged in):

```bash
gh release download vX.Y.Z -R qveys/tm-exclusions \
  --pattern 'tm-exclusions-vX.Y.Z.tar.gz.intoto.jsonl'
```

Then verify both subjects against that same bundle:

```bash
gh attestation verify tm-exclusions-vX.Y.Z.tar.gz \
  -R qveys/tm-exclusions \
  --signer-workflow qveys/tm-exclusions/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z \
  --bundle tm-exclusions-vX.Y.Z.tar.gz.intoto.jsonl
gh attestation verify SHA256SUMS \
  -R qveys/tm-exclusions \
  --signer-workflow qveys/tm-exclusions/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z \
  --bundle tm-exclusions-vX.Y.Z.tar.gz.intoto.jsonl
```

Any other exit status, or a signer workflow that is not `release.yml`, means the file should not be trusted.
