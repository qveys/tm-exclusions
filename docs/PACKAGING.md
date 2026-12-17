# Packaging and distribution

## Makefile install (source checkout)

Default layout (see `Makefile`):

| Artifact | Path |
|----------|------|
| CLI | `$(PREFIX)/tm-exclusions` — `PREFIX` defaults to `$(brew --prefix)/bin` when that directory is writable, otherwise `/usr/local/bin` |
| Built-in rules | `$(SHARE_DIR)/default.conf` with `SHARE_DIR` = `$(abspath $(PREFIX)/../share/tm-exclusions)` |
| Locale strings | `$(SHARE_DIR)/locales/en.sh` and `$(SHARE_DIR)/locales/fr.sh` |
| Zsh completion | `$(ZSH_COMPLETION_DIR)/_tm-exclusions`, defaulting to `$(abspath $(PREFIX)/../share/zsh/site-functions)` |

`make install` / `make uninstall` never wrap the payload in `sudo sh -c` (sudoers often allows `sudo -v` but not `/bin/sh -c …`). Elevation order: write as the current user when `PREFIX` and `SHARE_DIR` are writable; else `sudo /usr/bin/install` (or `/bin/rm`) per file; else a macOS admin dialog via `osascript` (`do shell script … with administrator privileges`). Override with `PREFIX=…`, `SUDO=` (skip elevation), or `SUDO=sudo` (force).

`tm_exclusions.sh` resolves the default rules via `resolve_default_conf()`: optional **`TM_EXCLUSIONS_DEFAULT_CONF`** override first; else `config/default.conf` (repo), `../share/tm-exclusions/default.conf` (next to the binary), then `/usr/local/share/tm-exclusions/default.conf`, `/opt/homebrew/share/tm-exclusions/default.conf`, and `/usr/share/tm-exclusions/default.conf`.

Locale files are resolved by `resolve_locales_dir()`: **`TM_EXCLUSIONS_LOCALES_DIR`** when set (ignored under `EUID` 0, so `sudo -E` cannot redirect a `source`d path); else `<script_dir>/locales/` (repo checkout; `<script_dir>` is the directory of the resolved script, file symlinks followed), `<script_dir>/../share/tm-exclusions/locales/` (next to the binary), then the `/usr/local`, `/opt/homebrew` and `/usr` share roots. There is no embedded fallback: a missing locale file is a fatal error.

The displayed version (`--version`, report header) is `VERSION` plus build info from `git describe --match v<VERSION>` only when the resolved script (file symlinks followed) sits in a checkout of this repository: a `.git` file or directory, `locales/en.sh` and `config/default.conf` next to it. Examples: `1.4.1+5 (9171049, dirty)` (commits since the `v1.4.1` tag), `1.4.1 (9171049, untagged)` when that tag is not reachable. The `make install` and Homebrew layouts have no `.git` next to the resolved script (the Homebrew `bin/` link resolves to the keg in the Cellar), so they print the plain `VERSION`, and so does a machine without `git` or a failed `git describe`. The two git calls (`describe`, then `status --porcelain --untracked-files=no` for the dirty flag) run with `--no-optional-locks` and never rewrite `.git/index`; git's own optional features (split index, fsmonitor) may still touch other files under `.git` (for example `.git/sharedindex.*` with `core.splitIndex=true`, or the `.git/fsmonitor--daemon` cookies with `core.fsmonitor=true`); a failed `status` (corrupt index) also gives the plain `VERSION`. `make version`, `make release` and `make tag` read the `readonly VERSION="X.Y.Z"` line, which stays plain.

## Zsh completion

Homebrew installs the definition from releases that ship it into
`$(brew --prefix)/share/zsh/site-functions/_tm-exclusions`. Source installs use
the directory in the table above. If you override `ZSH_COMPLETION_DIR`, pass the
same value to `make uninstall`. Uninstall removes only this command's definition
from the shared completion directory.

If the directory is already on `fpath`, start a fresh zsh session with completion
initialized. Otherwise add the directory before your existing `compinit` call in
`~/.zshrc`. For example, with the default `/usr/local` source install:

```zsh
fpath=(/usr/local/share/zsh/site-functions "${fpath[@]}")
autoload -Uz compinit
compinit
```

With a cached completion setup, refresh it with `compinit -D`. Try
`tm-exclusions --` followed by Tab.

## Homebrew

### From this repository (development)

On macOS, with [Homebrew](https://brew.sh/) installed:

```bash
brew install --formula ./Formula/tm-exclusions.rb
```

The local formula is mainly a development install fixture. Its `url`, `sha256` and `version` always describe the **last published tarball** and are refreshed **after** a tag is pushed, never during the release PR — a release's `sha256` only exists once the tarball does. Release tooling therefore never touches it: neither `make release` nor `.github/workflows/auto-patch.yml` bumps its `version`. Refresh it in a follow-up PR once the tag is out:

```bash
t="$(mktemp)" && \
  curl -sSL --fail -o "$t" https://github.com/qveys/tm-exclusions/archive/refs/tags/vX.Y.Z.tar.gz && \
  shasum -a 256 "$t"   # paste into sha256, and bump url + version to vX.Y.Z
```

`--fail` and the `&&` chain matter: without them a 404 page gets hashed into a plausible-looking checksum, which is the exact failure this procedure exists to avoid. `mktemp` avoids hashing a stale download.

`tests/test_release_logic.sh` fails the build when `version` and the tag in `url` disagree. It cannot check `sha256` (no network in the test suite), so verify it with the command above — a wrong checksum makes `brew install --formula ./Formula/tm-exclusions.rb` fail outright, and one went unnoticed for several releases.

### From the tap (`qveys/homebrew-tools`)

When the changelog has no release notes, initial publication uses GitHub-generated notes. Re-running the workflow preserves the existing release body and proceeds to the tap update.

After a **`v*`** tag is pushed, `.github/workflows/release.yml` creates/updates the GitHub Release (injecting release notes extracted directly from `CHANGELOG.md`) and updates **`Formula/tm-exclusions.rb`** in **`qveys/homebrew-tools`** using a token **minted per job by the Housekeeper App** for that repository only (`owner: qveys`, `repositories: homebrew-tools`, `Contents: write`). Nothing long-lived is stored: the token expires with the job.

The Housekeeper App is installed on `qveys/homebrew-tools`. The workflow identifies it with its public Client ID (`Iv23lit6RUopXahrI5WB`, overridable via the `HOUSEKEEPER_CLIENT_ID` repository variable) and a per-job token minted from `HOUSEKEEPER_PRIVATE_KEY`. There is no PAT fallback. If the App cannot mint a token, the job fails with an `::error::` annotation instead of silently leaving the tap on the previous version.

Then:

```bash
brew tap qveys/tools
brew install tm-exclusions
```

(Confirm the tap name in [qveys/homebrew-tools](https://github.com/qveys/homebrew-tools) if it differs.)

### Tap formula sync

The release job (`.github/workflows/release.yml`) **fully replaces** `Formula/tm-exclusions.rb` in the tap with this repo’s copy at the released tag, then patches the `url`, `sha256`, and `version` lines. The install stanza therefore always matches what the release tarball actually ships — no manual sync required when the install layout changes. If the tag being processed is **older** than the version already on the tap (for example when backfilling attested assets on an earlier release), the job leaves the tap unchanged so Homebrew does not roll back.

To refresh attested assets on an already-published tag without cutting a new release, re-run the workflow: **Actions → Release → Run workflow** (select `master` as the branch — older tags predate the `workflow_dispatch` trigger) **→ tag: `vX.Y.Z`**. That re-run rebuilds and re-uploads the attested source archive, `SHA256SUMS`, and the Sigstore bundle for that tag (existing release notes are left unchanged) and does not move the tap backwards. To refresh the current Homebrew formula, re-run the **current** tag, or publish a newer one.

## Attested release assets

The release workflow attaches three extra assets, separate from the Homebrew tarball:

| Asset | Role |
|-------|------|
| `tm-exclusions-<tag>.tar.gz` | Deterministic `git archive` of the tagged commit (`gzip -n`, so the hash does not depend on the build time) |
| `SHA256SUMS` | SHA-256 of that archive |
| `tm-exclusions-<tag>.tar.gz.intoto.jsonl` | Sigstore bundle of the GitHub artifact attestation (SLSA build provenance) |

The Homebrew formula **keeps** pointing at GitHub's auto-generated archive (`https://github.com/qveys/tm-exclusions/archive/refs/tags/vX.Y.Z.tar.gz`). That file is produced by GitHub from the tag and is a different byte stream from the `git archive` asset, so their checksums must not be mixed up.

How to verify a download is documented in [`SECURITY.md`](../SECURITY.md#verifying-a-release). `make release` and `make tag` stay the same: after this change, the next `make tag` is enough for a new release to get the attested assets. To backfill recent already-published tags (OpenSSF Scorecard looks at the last five releases), re-run the Release workflow on each tag as described above. Those backfill runs do not roll the Homebrew formula back to an older version.

## Release cadence and automation

- **Manual releases (Major / Minor / deliberate Patch)**: run `make release VERSION=x.y.z` to cut a release PR with checked changelog notes, merge on GitHub, then run `make tag VERSION=x.y.z` to push the signed tag. Both steps need a signing key: `make release` creates the bump commit with `git commit -S` and refuses to start when `user.signingkey` is unset (SSH or GPG signing, whichever `gpg.format` selects), because GitHub rejects unsigned commits on the protected branches.
- **Automated patch releases (Cadence of 5 PRs)**: `.github/workflows/auto-patch.yml` runs after every push to `master`. If $\ge 5$ PRs have been merged since the last release tag without an intermediate manual release, it automatically applies the patch release directly on `master` (bumps `VERSION`, rolls `CHANGELOG.md`, tags `vX.Y.(Z+1)` and publishes to GitHub and Homebrew) without requiring an intermediate PR. Inspect status locally at any time with `make auto-patch DRY_RUN=1`.

## Relationship to epic #34

Homebrew ships the **current 1.x** CLI. Broader behavior parity with the archived 2.x script is tracked in GitHub issue **#34**; packaging does not wait on that epic. Release PRs keep `tm_exclusions.sh` `VERSION` and `CHANGELOG.md` in sync; `Formula/tm-exclusions.rb` in this repo stays on the last published tarball (see above) and the Homebrew tap formula is updated by release automation after the tag is pushed.
