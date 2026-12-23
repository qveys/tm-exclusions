<p align="center">
  <img src="https://img.icons8.com/color/96/time-machine.png" alt="Time Machine" width="80"/>
</p>

<h1 align="center">🛡️ tm-exclusions</h1>

<p align="center">
  <strong>Exclude regenerable developer files from Time Machine backups — automatically.</strong><br/>
  A macOS exclusion manager for developer machines.
</p>

<p align="center">
  <a href="https://github.com/qveys/tm-exclusions/actions/workflows/ci.yml"><img src="https://img.shields.io/github/check-runs/qveys/tm-exclusions/master?style=flat-square&nameFilter=Smoke%20tests&label=tests" alt="Tests"/></a>
  <a href="https://github.com/qveys/tm-exclusions/actions/workflows/ci.yml"><img src="https://img.shields.io/github/check-runs/qveys/tm-exclusions/master?style=flat-square&nameFilter=ShellCheck&label=shellcheck" alt="ShellCheck"/></a>
  <img src="https://img.shields.io/badge/bash-3.2%2B-green?style=flat-square&logo=gnubash&logoColor=white" alt="Bash 3.2+"/>
  <img src="https://img.shields.io/badge/macOS-compatible-black?style=flat-square&logo=apple&logoColor=white" alt="macOS"/>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/qveys/tm-exclusions?style=flat-square" alt="License"/></a>
  <a href="https://scorecard.dev/viewer/?uri=github.com/qveys/tm-exclusions"><img src="https://api.scorecard.dev/projects/github.com/qveys/tm-exclusions/badge" alt="OpenSSF Scorecard"/></a>
  <a href="https://www.bestpractices.dev/projects/17518"><img src="https://www.bestpractices.dev/projects/17518/badge" alt="OpenSSF Best Practices"/></a>
</p>

<details open>
<summary>Animated terminal demo (hide or show)</summary>
<p align="center">
  <img src="docs/assets/demo.gif" alt="Animated terminal recording of tm-exclusions: a dry-run would exclude 16 regenerable paths and keep 4.4G out of Time Machine backups, then a real run marks them as excluded." width="800"/>
</p>
</details>

---

## 🤔 Why?

Developer caches and downloaded dependencies can occupy many GB in backups.
The default catalog targets regenerable content. Mixed data directories, VM disks,
archives and agent sessions require an explicit choice because they can hold unique data.

- **Static exclusion rules** for known cache/artifact paths across multiple ecosystems
- **Dynamic scanning** to discover `node_modules`, `.venv`, `__pycache__`, and other regenerable directories
- **Prune support** to skip scanning irrelevant trees — `find` never descends into prune zones, known static exclusions or below matched directories (multi-layer scan pruning)
- **Dry-run mode** to preview changes without applying them
- **Report-only mode** to audit current exclusion status
- **Uninstall** to remove exclusions matching the current configured rules and discovered patterns
- **Idempotent** — safe to run repeatedly
- **Multilingual** — English and French output
- **Config management** — add custom rules, init/list/edit config
- **Human-readable reports** after each run (host/user/version, `du` summary; the installed apps / Homebrew / PATH inventory is opt-in with `--inventory`)
- Reports group actions by rule and distinguish missing and privilege-blocked paths.

Optional environment variables (see **`docs/ARCHITECTURE.md`**): `TM_EXCLUSIONS_PRIV_ROUTE`, `TM_EXCLUSIONS_REPORT`, `TM_EXCLUSIONS_REPORT_DESKTOP`, `TM_EXCLUSIONS_SKIP_INVENTORY`, `TM_EXCLUSIONS_DEBUG_FIFO`.

Preview the selected exclusions with `tm-exclusions --dry-run` before applying them.

---

## 🎨 Terminal display

Interactive terminals get bold magenta headings, cyan progress bars, status colors, emojis, progress
bars and a final summary. A blank line separates status entries and groups related
counters in the summary. By default, exclusions and prune matches
are grouped by natural root (a `Git/<repo>`, a hidden `~/.tool`, or the matched
directory’s parent), under one `══ Category ══` header per `#@Category` section of
the config (`-v` and `--quiet` follow the same rules as below; `--quiet` prints no
headers). Missing paths and already-excluded paths use counters.
Errors and system-path privilege skips remain individually visible. Use
`-v` / `--verbose` for every path and its formatted on-disk size (`du -sk`, right-aligned in a fixed column; `-` when the
path is missing or unreadable), and the summary ends with the disk-size lines
described below (`Exclu sur le disque (total) :` and the lines that follow it). During cache and disk-image discovery, the
current directory updates (when `setting|scan_images|true` is enabled) on a single line (long paths show their tail).
During Homebrew cache lookup, directory-size measurement, the pattern scan and
inventory collection (with `--inventory`), a status line shows the current operation and elapsed seconds.
During the pattern scan, the status shows the latest result when available, then
the directory being classified or processed and its position in the sorted results.
The bar and activity text update on one line, including in narrow tmux panes. A moving marker indicates an unknown total;
percentages count completed rules or sorted candidates once the total is known. With `--inventory`, the inventory (including installed
Homebrew casks and CLI formulae, listed by name in wrapped blocks) is also shown
inline; disk usage and per-path details remain in the saved report, whose
location is printed at the end, with the detail lines grouped under `── Category ──`
subheadings.

```text
  🛡️  tm-exclusions  v1.3.0

  📁  Application des règles d’exclusion statiques...

  ~/Git/project → Seraient exclus : 12
  Chemins absents : 5 (chemins : -v)
  ━━━━━━━━━━━━━━━━━━━━ 100%  42/42

  📊  Bilan

  Chemins vérifiés : 42
  Seraient exclus : 12
  Déjà exclus : 25
  Ignorés : 5
  Chemins absents : 5
  Erreurs : 0
  Exclu sur le disque (total) : 812.0M
  Espace qui serait exclu (simulé) : 1.2G

  📄 Rapport sauvegardé dans : ~/.config/tm_exclusions/last_report.txt
  💡 Vérifier une exclusion avec : tmutil isexcluded /Users/me/Git/project/node_modules
```

The final summary is a banner: counters (newly excluded / already excluded / skipped / missing),
three disk-size lines, then the saved report path and a copy-pasteable `tmutil isexcluded '<first processed path>'` verification tip (shell-quoted real path). With
`--dry-run` the banner says the run is **simulated** (no exclusion added or removed — only the read-only `tmutil isexcluded` status lookups run — projected values); `--report-only`
labels the figure "space needing exclusion" unless `--dry-run` is also set (the simulated label then wins). When a path has unreadable children, the counters and the Disk usage section
reuse the partial figure from the same `du` measurement. If any counted size
is missing or partial, the counters show a lower bound truncated to the displayed
precision (`≥ 1.0M (partial, unmeasured paths: 1)`). The per-path size column
truncates a partial figure the same way instead of rounding it. They show `unknown` when no
figure was available. For an incomplete parent, the lower bound uses the larger
of its own figure and the sum of its disjoint descendant figures. The three disk-size lines (sums of the `du -sk` sizes already measured while each path was processed, shown as KB/MB/GB, nested paths counted once):

- **Excluded on disk (total)**: the paths that are really excluded — already excluded before the run plus those added by it. With `--dry-run` and `--report-only` nothing is added, so it counts only the already excluded paths.
- **New this run**: the paths this run newly excludes (the figure formerly labelled "Space excluded"). With `--dry-run` it reads "Space that would be excluded (simulated)", with `--report-only` "Space needing exclusion".
- **Under blocked or failed rules (upper bound)**: the paths whose exclusion was blocked (privileges) or failed. They are **not** excluded, so they are kept apart from the total above. It is an upper bound: a blocked rule can cover children that are already excluded (for example `CoreSimulator`), whose size is then counted here too. The line only appears when such a path was met. A path whose Time Machine status could not be read is not measured.

None of the three lines is shown by `--uninstall` or with either `--no-size` or `TM_EXCLUSIONS_SKIP_DU=1`. Interactive terminals only: `--quiet`, pipes and `NO_COLOR` runs print no banner (`--quiet` stdout keeps only the excluded-on-disk line — the new-this-run and blocked lines stay in the saved report — but it benefits from the size-formatting fix at unit boundaries, e.g. `1048575K` now prints `1.0G` instead of `1024.0M`;
the figure is in the saved report and, for non-quiet plain runs, in the printed counters).
These figures are sizes on the Mac, not recovered space: see [What an exclusion changes](#what-an-exclusion-changes-and-what-it-does-not).

Try `bash tm_exclusions.sh --dry-run --lang fr` in your terminal.
Pipes, redirected output, `TERM=dumb` and `NO_COLOR=1` use the same compact
output without decorations or progress updates; `--verbose` restores the full
plain report in these runs. `--quiet` keeps its existing behavior: no status
lines, but the full report on stdout. Saved reports retain every exclusion,
prune decision and missing path, regardless of verbosity. Prune decisions use
`PRUNE  <path> (scan skipped, not an exclusion)` under their own **Prune zones**
category. The report and console count them as **Prune zones:** separately from
**Skipped:**; pruning does not create a Time Machine exclusion. Saved reports and
debug logs always remain plain text. No extra dependencies are required.

### What an exclusion changes (and what it does not)

The disk-size lines above report how large the paths are on the Mac. They do not
report space you have recovered, on the Mac or on the backup destination.

- **Future backups on the backup destination:** once a path is excluded, Time Machine
  leaves it out of later backups there.
- **Existing backup history:** copies already stored on the backup destination stay there.
  Time Machine manages that history and its retention; excluding a path does not purge it.
- **Local APFS snapshots:** Apple's Time Machine guide states that excluded items still
  appear in local snapshots, so an exclusion does not keep a path out of snapshots taken
  later either. A snapshot already taken is not rewritten and can keep holding the blocks
  of files it captured until Time Machine deletes it (Apple says it does so as snapshots
  age or as space is needed). `tm-exclusions` only marks paths (`tmutil addexclusion`)
  and never creates, inspects or deletes snapshots or backups.
- **Files on the Mac:** excluding a path deletes nothing, so the Mac's free space does not
  change by itself.

For example, a project's `node_modules` is excluded and the report lists 8 GB under
**New this run**. The next backup to the destination omits it, but older backups still
hold it. If you then delete the folder, a local snapshot can still keep some of its
blocks allocated, so the storage figure macOS shows may not change as much as the
report figure suggests. How much stays allocated depends on the snapshots and cannot be
derived from the 8 GB. macOS counts the space used by local snapshots as available
storage, so what it calls available can include space that snapshots still hold. The
report figure is therefore neither the space freed on the Mac nor the space saved on
the backup destination.

See Apple's [local snapshots and available storage](https://support.apple.com/en-tm/102154)
and [exclusion in Time Machine](https://support.apple.com/en-euro/guide/mac-help/mh15622/mac)
pages, and "Exclusions, local snapshots and backup history" in
[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## 🖥️ Two-pane tmux interface (`--tmux`)

On an **interactive terminal**, `--tmux` runs the tool inside a dedicated tmux
session with two panes: the top pane shows the normal progress/status view, the
bottom pane streams the debug log — a live trace of every action, written line by
line as it happens, not a copy of the summary. The session runs on its own private
socket, so it never touches an existing tmux session; both panes are removed when
the run ends.

Each trace line reads `[ 12s] TOKEN detail`: the elapsed seconds, a report token
(`ADD`, `OK`, `SKIP`, `NEED`, `WOULD`, `REMOVE`, `WOULD_REMOVE`, `KEEP`,
`PRUNE`, `BLOCKED`, `ERROR`), a scan event (`SCAN`, `STAGE`, `MATCH`, `TMUTIL`)
and the event detail. `--trace` adds one `WALK` line per directory the scan
visits, in order, with the same path-based prune layers as the work scan: each
prune boundary the walk reaches (a prune zone or a known static exclusion) is
listed once, then pruned, and photo libraries and newline paths are never
listed — an auditable
record of where the scan went and why each path was kept or dropped. Name-based
pruning (a match that stops the descent below it) is match-driven and is not
replayed: the walk can still list a directory below such a match. The tokens are
not translated: like the saved report, the debug log stays plain,
machine-readable text.

`--trace` also works without tmux: the same lines go to the
`TM_EXCLUSIONS_DEBUG_FIFO` target when one is set, and to stderr otherwise.
When stderr is closed and no debug target is set, the run discards trace output.
It costs one extra traversal of `$HOME` (the walk pass) and never changes the
scan result, the exclusions or the exit status.

- The flag only takes effect on an interactive TTY. With **stdout redirected**
  (a pipe, a file) or under **`--quiet`**, the option is ignored and the run
  behaves exactly as if `--tmux` had not been passed — no tmux is started.
- If **`tmux` is not installed**, or the interface cannot be started, the tool
  prints a notice on stderr and falls back to the normal run (same arguments,
  same exit status, one scan only). Once the session exists there is no
  fallback: a missing log pane keeps a single pane, and a lost client stops the
  run instead of scanning twice (its status is then 1).
- The log pane never takes the keyboard, so a `sudo` password typed in the
  interface is only echoed in the top pane.
- `Ctrl-C`/`SIGTERM` stop the run and clean up the dedicated server, session and
  socket immediately, even while the client is attached. If the top pane
  dies from a signal during startup, the launcher returns its signal exit code.
- The top pane runs the same script with the same arguments (minus `--tmux`),
  so the scan, exclusions and exit code are unchanged. The log pane is wired
  through the existing `TM_EXCLUSIONS_DEBUG_FIFO`/FD 5 mechanism, so a
  manually-set `TM_EXCLUSIONS_DEBUG_FIFO` is overridden in this mode.
- When the run finishes, the top pane keeps the final summary on screen and
  waits for a keypress before closing (set `TM_EXCLUSIONS_TMUX_NO_HOLD=1` to
  close immediately). The `TM_EXCLUSIONS_TMUX_BIN` variable can point at a
  specific `tmux` binary (escape hatch for unusual installs and tests).

```bash
tm-exclusions --tmux --dry-run
```

## ✨ Features

| | Feature | Details |
|---|---|---|
| 📦 | **Built-in rules** | 100+ active rules across the built-in categories, plus opt-in examples (Node.js, Python, Rust, Java, Xcode, AI/LLM, Docker, Homebrew, …) |
| 🔍 | **Dynamic scan** | Recursively finds `node_modules`, `.venv`, `__pycache__`, tool-specific build caches |
| 🔒 | **Dual tmutil strategy** | User-writable paths via `tmutil addexclusion` (no sudo, also outside `$HOME`); other system paths via `sudo tmutil ... -p` |
| 🌍 | **Multilingual** | French / English (auto-detected from `$LANG`) |
| 📊 | **Rich report** | Saved report with counters/details (+ optional inventory and desktop copy) |
| 📏 | **Per-path sizes** | Formatted `du -sk` size next to each path with `--verbose` (`-` if missing/unreadable), plus a cumulative total |
| 🔄 | **Idempotent** | Safe to re-run — skips already-excluded paths |
| 🐚 | **Bash 3.2** | Works with macOS stock shell — no dependencies |

---

## 🚀 Quick Start

### Install

```bash
# Homebrew (recommended)
brew tap qveys/tools
brew install tm-exclusions

# Or from source
git clone https://github.com/qveys/tm-exclusions.git
cd tm-exclusions
make install
# PREFIX = Homebrew bin if writable, else /usr/local/bin (macOS admin prompt if needed)
# Or run directly: bash tm_exclusions.sh --dry-run
```

From a git checkout:

```bash
brew install --formula ./Formula/tm-exclusions.rb
```

### Run

```bash
tm-exclusions --dry-run      # 👀 Preview (no changes)
tm-exclusions                # 🛡️ Apply all exclusions
tm-exclusions --report-only  # 📊 Generate report only
tm-exclusions --report-only --no-size  # Quick audit without disk size measurements
tm-exclusions --lang en      # 🇬🇧 Force English
```

---

## 🏗️ How It Works

Config files are loaded, merged, then applied via a dual `tmutil` strategy (attribute exclusion for paths the user can write, under `$HOME` or not; fixed-path with sudo for the other system paths). Dynamic scan uses a single `find "$HOME" -maxdepth 6 -type d \( -name <p1> -o -name <p2> … \)` pass covering every configured pattern at once, and the traversal is pruned in three layers (configured `prune` zones, known static `path` exclusions, and the inside of already-matched directories) so those trees are never walked; results are identical to a full traversal. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full flowchart and details.

> 💡 Most exclusions won't appear in System Settings → Time Machine. They're still active — verify with `tmutil isexcluded ~/Library/Caches`

<details>
<summary>📦 <strong>Built-in Categories</strong> (see <code>config/default.conf</code> for the full list)</summary>

| Category | Examples |
|---|---|
| 🍎 **Applications** | Opt-in: `/Applications`, `$HOME/Applications` |
| 📗 **Node.js / JavaScript** | npm/yarn/pnpm caches (incl. `~/Library/pnpm/store`), Bun package cache, nvm per-version `lib`/`bin` (not `etc/npmrc`), Puppeteer downloads; opt-in whole `.bun` and `.nvm` roots; dynamic `node_modules`, `bower_components`, `.next`, `.turbo`, `.parcel-cache`, `.output` (only with the Nitro `nitro.json` marker) |
| 🐍 **Python** | pip/pipx/uv caches, uv Python builds and tools, Python environments; opt-in mixed uv/conda roots; dynamic `.venv`, `venv` (real environments only), `__pycache__`, `.pytest_cache`, `.ruff_cache` |
| 🐳 **Docker** | Opt-in Docker Desktop data (may contain databases and persistent volumes) |
| 🍺 **Homebrew** | `Cellar` and `Caskroom` under `/opt/homebrew` and `/usr/local`, and discovered `brew --cache`; the whole `/opt/homebrew` is opt-in (includes `etc` and `var`) |
| 🦀 **Rust / Cargo** | Cargo registry/git, rustup toolchains; dynamic `target` |
| ☕ **Java / JVM** | Maven, Gradle, Ivy and Coursier caches; opt-in SBT root; dynamic `.gradle` (project caches only, never `~/.gradle`) |
| 📦 **.NET / NuGet** | Global-packages cache at `~/.nuget/packages` |
| 🤖 **Android** | Android SDK, tooling cache; emulator images (`~/.android/avd`) are opt-in |
| 🐹 **Go** | Go module cache, build cache |
| 💎 **Ruby / iOS** | rbenv; opt-in mixed RVM/gems/CocoaPods roots; dynamic `Pods` (next to a `Podfile` or `Podfile.lock`) |
| 💧 **Elixir** | Mix `_build` next to `mix.exs`; `deps` next to both `mix.exs` and `mix.lock` |
| 🧮 **Haskell** | Stack `.stack-work` and Cabal `dist-newstyle` |
| ⚙️ **C/C++** | CMake `CMakeFiles` next to `CMakeCache.txt` |
| 🎯 **Dart / Flutter** | `.dart_tool` next to `pubspec.yaml` and containing `package_config.json`. Regenerate with `dart pub get` or `flutter pub get`. |
| ⚡ **Zig** | `.zig-cache` and `zig-out` next to `build.zig` |
| 🌳 **Elm** | `elm-stuff` next to `elm.json` |
| 🎮 **Godot** | Godot 4 `.godot` next to `project.godot` |
| 🔨 **Xcode / Apple Dev Tools** | DerivedData, DeviceSupport, CoreSimulator Caches/Temp/Volumes; Archives and Devices are opt-in |
| 🗄️ **macOS Caches** | `~/Library/Caches`, `/private/var/folders`; Logs are opt-in |
| 🛠️ **Dev Tools** | IDE caches (JetBrains, VS Code), Terraform and kubectl caches; mixed Pulumi/Helm roots are opt-in |
| 🤖 **AI / LLM** | Hugging Face Hub and Xet caches, LM Studio, Claude VM base image (`rootfs.img`), SuperWhisper; Ollama models and agent sessions are opt-in |
| 🧰 **IDE and Dev Tool Caches** | Selective Application Support caches: Cursor and VS Code Chromium caches, versioned JetBrains IDE plugins, Zed languages, Discord Cache, … |
| 🤝 **Claude Code / Codex** | Opt-in `.auto-claude`, `.codex`, `worktrees` (may contain uncommitted work and settings) |
| 🧼 **Generic caches** | (opt-in — see config) Pattern `.cache` |
| 🚫 **Prune zones** | Skip-scan-only: `~/Library`, `~/.Trash`, `~/.bun`, `~/.nvm`, package-manager `.bak`/`.old` shadow copies (`.bun.bak`, `.npm.bak`, …) |

</details>

---

## 📋 Usage

```text
Usage: tm_exclusions.sh [OPTIONS]

Run modes:
  (none)           Apply all exclusions
  --dry-run        Preview without modifying anything
  --report-only    Generate report only

Inspection and cleanup (standalone commands, no scan, no saved report):
  --audit          List the exclusions that exist on this Mac (read-only)
  --status <path>  Show whether one file or directory is excluded (read-only)
    --children     With --status, also check the entries one level down
  --clean-stale <root>  Remove stale fixed-path exclusions under <root> (asks first)
  --clean-stale <root> --dry-run  Preview the candidates only

Persistent config file management:
  --add <type> <path> <reason>     Add an entry
  --list                           Show current config
  --edit                           Open in $EDITOR
  --init                           Create user config

Uninstall (idempotent — missing xattrs/paths silently skipped):
  --uninstall      Remove exclusions matching current rules (except keep paths)
  --uninstall --force   Also remove matching paths that no longer exist
  --uninstall --dry-run Preview what would be removed

Other:
  --quiet, -q      Quiet mode (no banner, no colors, no spinners)
  --verbose, -v    Show each path instead of grouped summaries
  --trace          Trace every visited directory and action (debug log / --tmux pane)
  --desktop-report Write a report copy to ~/Desktop (default: off; avoids clutter on cron/launchd runs)
  --inventory      Add the installed apps, Homebrew and PATH tools inventory to the report (default: off)
  --export-brewfile <file>  Dump installed Homebrew packages and taps to a Brewfile (standalone, default: off)
  --export-fixed-paths <file>  Export fixed-path exclusions as commented config rules (standalone)
  --no-size        Skip disk size measurements for exclusion paths
  --lang <fr|en>, --lang=<fr|en>  Force language
  --tmux           Two-pane tmux interface (progress/status + debug log stream; requires tmux)
  --version        Show version
  --help           Show help
```

From a git checkout of this repository, `--version` and the report header also
show the build: `tm-exclusions 1.4.1+5 (9171049, dirty)` (commits since the
`v1.4.1` tag, short commit, uncommitted changes). Without that tag in the
clone, the commit is marked `untagged`: `tm-exclusions 1.4.1 (9171049, untagged)`.
An installed copy prints the plain version.

`--report-only` and `--uninstall` are mutually exclusive. `--force` requires
`--uninstall`. `--audit`, `--status` and `--clean-stale` are standalone commands:
they must be used separately from each other, run modes and configuration
subcommands. `--children` requires `--status`. Invalid combinations exit with
status 1 before scanning or changing the configuration.

### Inspect what is excluded

These commands answer questions the rule-driven modes cannot. None of them runs
the scan, rewrites the saved report or touches your configuration.

**`--status <path> [--children]`** reports `included`, `excluded` or `unknown`
for one explicit file or directory, using the effective Time Machine status (an
exclusion inherited from a parent counts). With `--children`, the immediate
entries of a directory are listed too, hidden ones included, in a stable byte
order; an empty directory gives an explicit message, and nothing deeper is
visited. A trailing slash is part of the path. The path may be anywhere, inside
or outside your home directory. A missing target, `--children` on a file, a
directory that cannot be listed, or a status that cannot be read exits non-zero;
an unreadable status is shown as `unknown`, never as `included`.

**`--audit`** answers "what is excluded on this Mac right now, and which of it
does tm-exclusions manage?" It reads two sources, never adds or removes anything
and never calls `sudo`:

- **Sticky (attribute) exclusions** are found through the Spotlight metadata
  index (`mdfind`), confirmed one by one with the status reader, so a stale index
  entry is not listed.
- **Fixed-path exclusions** (`tmutil addexclusion -p`, used for system paths)
  are read from the `SkipPaths` array of
  `/Library/Preferences/com.apple.TimeMachine.plist`, without elevation.

Each confirmed path is classified with the loaded rules: **managed** (a `path`
rule target, including an expanded glob, or a sticky exclusion matching a
`pattern` outside `prune` zones), **unmanaged** (excluded with no applicable rule), **conflict** (excluded although a `keep` rule protects it) and
**stale** (a fixed-path entry whose target no longer exists). Every line carries
its kind (`attribute`, `fixed-path`, or both). Unmanaged, conflict and stale
entries come with the exact, shell-quoted command to remove them by hand
(`tmutil removeexclusion '<path>'`, or `sudo tmutil removeexclusion -p '<path>'`
for a fixed-path entry).

Limits, also printed in the output:

- The result is a **lower bound**. The index does not cover volumes or folders
  where Spotlight is disabled or listed under Spotlight privacy, may lag behind
  recent changes, and only shows what your user can read. A path containing a
  newline cannot be listed and is counted in a warning.
- On recent macOS the preferences file is readable only with **Full Disk
  Access**. A denied read is reported as "fixed-path exclusions could not be
  listed" with a hint, and the audit says it is incomplete; a key that is simply
  absent means zero fixed-path exclusions and is reported as such.
- When the index is unavailable (no `mdfind`, indexing disabled, not macOS), the
  audit says so and exits non-zero rather than printing an empty list.
- A fixed-path target on a volume that is not mounted, or below a directory you
  cannot search, is flagged "state unknown", never "stale".

`--quiet` keeps the entries that need attention and drops the title and notices.

**`--clean-stale <root>`** is a separate, opt-in cleanup of **stale fixed-path
exclusions** under an existing directory you choose. Relative roots, including
`.`, resolve from the current directory and follow symbolic links to the
physical directory. A fixed-path exclusion is
bound to a path string, so it survives the deletion of its target and would
silently exclude new content created there later. The command lists the exact
candidates, then asks for an affirmative answer on a foreground terminal
**before** it asks for `sudo`. Only entries whose target is confirmed missing
(on an available volume, with a searchable ancestor), that lie inside `<root>`
and that no current rule names are candidates. Before each removal it checks
that the exact entry is still listed, the root is the same directory, and the
target is still missing on a mounted filesystem and resolves inside the root.
Each removal uses `sudo tmutil removeexclusion -p` and is verified against the
fixed-path list. The summary lists removed, skipped (with
the reason) and failed entries; a refused or unverified removal exits non-zero.
`--dry-run` previews without prompting and without `sudo`. A declined prompt,
end of input, or no terminal removes nothing. Sticky exclusions and the
filesystem are never touched, and `--audit` stays read-only. Run `--audit` first
to see what exists.

### Migrate fixed-path exclusions

On the source Mac, save a template for an extra config file:

```bash
tm-exclusions --export-fixed-paths ~/Documents/time-machine-migration.conf
```

The option also accepts `--export-fixed-paths=<file>`.
The command reads fixed-path exclusions from the Time Machine preferences
using the same reader as `--audit`. It creates a private file (mode `0600`)
and refuses an existing destination. It strips trailing slashes before
deduplicating paths and removes an incomplete export if writing fails.
It reports paths that no longer exist,
cannot be verified, conflict with a `keep` rule, or cannot be represented in
the config format. If the preferences are unreadable or malformed, the
command exits with an error and creates no template.

On the destination Mac, review the original absolute paths and edit them to
match that Mac. Remove the leading `#` only from the `#path|…` rules you want
to use. Then preview the selected rules:

```bash
TM_EXCLUSIONS_EXTRA_CONF=~/Documents/time-machine-migration.conf tm-exclusions --dry-run
```

To apply them after reviewing the preview, rerun with the same extra config file
and omit `--dry-run`. The selected rules follow the destination Mac's normal
`path` behavior and `keep` protections.

### Brewfile export

The default Homebrew rules exclude installed package payloads (the `Cellar`
and `Caskroom`), so a restore from backup brings back the exclusion but not
an installable package list. `--export-brewfile <file>` writes that list: a
standalone `brew bundle dump` of the installed formulae, casks and taps to
the path you choose. It never scans, modifies exclusions, or uses sudo, and
no other mode writes a Brewfile.

```bash
tm-exclusions --export-brewfile ~/Documents/Brewfile
brew bundle --file ~/Documents/Brewfile   # after a restore, reinstalls everything listed
```

Pick a destination that Time Machine includes (check with
`tmutil isexcluded <file>`): the manifest is only useful on a new Mac if it
was backed up. The file is replaced atomically — a failed dump keeps the
previous export. The manifest describes packages and taps only; Homebrew
configuration and service data need their own backups.

---

## ⚙️ Configuration

The script loads two config files in order:

```text
1️⃣  config/default.conf              ← Built-in rules (shipped)
2️⃣  ~/.config/tm_exclusions/custom.conf  ← Your additions (auto-created)
```

### Config format

```conf
# type|target|reason
#@Section Name
path|$HOME/.deno|Deno cache — reinstallable
pattern|.gradle|Gradle project cache
pattern-if|meson.build/meson-out-*|Local Meson build output
prune|$HOME/VMs
setting|report_path|~/Documents/tm-exclusions-last.txt
setting|desktop_report|true
```

| Type | Effect |
|---|---|
| `path` | 🎯 Static exclusion → `tmutil addexclusion` (targets may include `*` `?` `[` globs, expanded at load time) |
| `pattern` | 🔍 Directory name matched by `find -name` during scan |
| `pattern-if` | Directory name matched during scan when its parent contains a matching regular file |
| `prune` | ✂️ Directory ignored by the scan, with or without a trailing `/` (no TM exclusion applied) |
| `keep` | Protect a literal path and its descendants; blocks exclusions of ancestors too |
| `setting` | ⚙️ Preference (`report_path`, `desktop_report`, `scan_images`, `inventory`); not a Time Machine rule |

### Category sections

A `#@<Category>` line starts a section: the `path`, `pattern`, `pattern-if` and `keep` rules that
follow belong to that category until the next marker. Console output and the report
group their results by category. Rules placed before the first marker of a file (and
a bare `#@`) use the default category (`Uncategorized` / `Sans catégorie`); each config
file starts in the default category, so a section of `default.conf` never leaks into
`custom.conf`. Add your own sections to `~/.config/tm_exclusions/custom.conf`:

```conf
#@MyCategory
path|~/MyLargeDataset|Large dataset not needed in backup
```

`--add` writes each rule on its own line in the last section, even when the file
ends with an unterminated rule or comment. If an active rule in `custom.conf`
has the same type and literal target, `--add` reports that it is already present
and succeeds without changing the file. Use `--edit` to change the existing
reason or category.

### Protect data and choose broader exclusions

```conf
keep|~/VMs|VMs contain persistent data
keep|~/.codex|Agent settings and sessions
# Optional: only enable if you can regenerate every discovered image.
setting|scan_images|true
```

`keep` accepts literal absolute paths, `~` and `$HOME` (no glob expansion).
It protects the path and descendants in apply, dry-run, audit and uninstall modes,
including discovered images. An exclusion of an ancestor is skipped as well; other
sibling rules can still apply. Dot components and existing directory symlinks are resolved.
On case-insensitive volumes, `keep|~/client/finance` also protects the existing parent
`~/Client`, even if `finance` has yet to be created. On case-sensitive volumes,
separate trees named `Client` and `client` can have independent rules.
Unlike `prune`, it applies to static rules and discovery as well as dynamic matches.
Use `tm-exclusions --add keep ~/VMs "VM data"` to add a protection.

`keep` does **not** remove existing exclusions. If its existing target is still
excluded, the report flags the conflict and the command exits 1. Check the target
and its parents with `tmutil isexcluded`, then remove the relevant exclusion manually.
For a missing target, only future exclusions by this tool are prevented.

Mixed roots (Docker data, `/opt/homebrew`, `.pulumi`, Xcode Archives, simulator
Devices, IDE workspaceStorage, agent directories) and generic `build`/`dist`
patterns now ship commented out. Copy individual rules from `config/default.conf`
to `custom.conf` if needed. An upgrade does not remove previously applied exclusions
for these paths or old discovered images: review them explicitly before relying on backups.

The built-in rules also cover npm's `_cacache` and `_npx` under `~/.cache/npm`,
the pnpm store under `~/.local/share/pnpm`, and Gradle's `caches` and `wrapper`
under `~/.local/share/gradle`. JetBrains Toolbox plugin settings stay eligible
for backup. The next apply retires the old exclusion on `Toolbox/plugins` unless
an explicit path rule still selects it.

On the next apply, tm-exclusions removes legacy whole-directory exclusions for
`~/.cache/huggingface` and `~/Library/Application Support/Claude/vm_bundles`
unless an explicit path rule still selects them. The default catalog leaves Hugging
Face credentials and Claude VM session data eligible for backup. If you enable
image discovery, add this rule to protect the session disk as it grows:

```text
keep|$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle/sessiondata.img|Claude VM session data
```

Developer-directory and image scans skip Photos library packages (`*.photoslibrary`). A failed directory walk reports its first filesystem diagnostic once and retains partial results.

Image discovery is off by default. With `scan_images=true`, it considers at most
50 candidates: VM bundle directories (`.sparsebundle`, `.utm`, `.vmwarevm`,
`.parallels`, `.pvm`) of any size, whose contents are not walked (a `keep` inside a VM bundle protects the whole bundle; its disks are not excluded individually); `.vmdk`/`.qcow2`/
`.raw`/`.img`/`.iso`/`.ova` files larger than 512 MiB; and `.vbox` files (the
whole folder when it is named after the file, as in `<name>/<name>.vbox`, never
`$HOME` itself). Duplicates and candidates already inside another candidate are
dropped before the cap (unless that candidate is protected by a `keep`). iCloud `Mobile Documents` and
`Library/CloudStorage` trees are skipped so nothing is downloaded. Discovered paths
appear in the report as `Discovery: …`. Extra candidates are disclosed as `LIMIT` in the report. This is a cap
on processed images, not traversal time. `scan_images=false` disables it again.
An image path containing a newline is skipped and recorded as an error in the
saved report. Other candidates are processed and the run exits with status 1.

### Results and exit codes

Exit 0 means processing completed without recorded errors or blocked paths; exit 1
means a failed operation, unknown exclusion status, unavailable required privileges, incomplete scan,
invalid protection rule, keep conflict, or failed report write. Partial scan results
are still processed and reported. Only the leading status marker in `tmutil isexcluded` output determines exclusion status. An unknown result never permits
an add/remove, even with `--force`. Missing paths remain ordinary skips.
When `tmutil addexclusion` fails, the error in the report and log includes its
stderr on one line if available.

Report details include the source config file and line, matching rule and reason.
For discovery, the origin is indicated instead. Disk totals omit nested paths already
covered by a parent; they remain approximate disk usage, not guaranteed backup savings
(hard links, APFS clones and partial `du` totals can affect estimates).

### Overlapping scheduled and manual runs

Apply and `--uninstall` share a lock at
`~/.config/tm_exclusions/mutation.lock` for the account running the command,
regardless of the rules or report path. A second mutation run exits with status
1 and a diagnostic on stderr (including with `--quiet`), before reading exclusion
status or writing a report. Retry after the first run finishes. `--dry-run` and
`--report-only` can still run concurrently. Give them a separate report path if
you want to keep the mutation run's report.

The lock is released on exit and on handled interrupts (INT, TERM, HUP). After
a crash or SIGKILL, pause scheduled runs and hold off on manual runs during
recovery. Read `mutation.lock/pid`, if present. Verify that the recorded process
is no longer an active `tm-exclusions` run and that no `tm-exclusions` or `tmutil` process from
the interrupted run is still running. Once confirmed, remove the `pid` file
and then remove the empty `mutation.lock` directory with `rmdir`. Retry the
command and resume the schedule.

### Report destination preference

Put these in `~/.config/tm_exclusions/custom.conf` so launchd/cron runs pick them up without extra flags or env vars:

```conf
# Primary saved report file (same idea as TM_EXCLUSIONS_REPORT — a file path, not a directory)
setting|report_path|~/Documents/tm-exclusions-last.txt
# Also copy the report to ~/Desktop/tm-exclusions_last_report.txt
setting|desktop_report|true
```

`report_path` is a **file** path (`~/` and `$HOME` expand like other config targets). `desktop_report` and `inventory` accept `true`/`1`/`yes` or `false`/`0`/`no` (`setting|inventory|true` is the persistent form of `--inventory`; the inventory is off by default). Later config files override earlier `setting` lines (last wins); rule types (`path`/`pattern`/`pattern-if`/`prune`/`keep`) still append; `keep` always wins.

**Precedence** (highest first):

1. CLI (`--desktop-report` enables the Desktop copy; there is no CLI flag for the primary file path)
2. Environment (`TM_EXCLUSIONS_REPORT`, `TM_EXCLUSIONS_REPORT_DESKTOP`) — when the env var is set, it overrides config, including `TM_EXCLUSIONS_REPORT_DESKTOP=0` to force the Desktop copy off
3. Config `setting|…` lines
4. Built-in default: `~/.config/tm_exclusions/last_report.txt` (Desktop copy off)

The `inventory` setting has its own order (highest first): `TM_EXCLUSIONS_SKIP_INVENTORY=1` (always skips it), then `--inventory` (always enables it, even over `setting|inventory|false`), then `setting|inventory` in config (last file wins), then the built-in default (off).

**Report history.** When the saved report file already exists, the previous one is renamed to `report_YYYYMMDD.txt` (the date it was written) in the same directory before the new report is created, e.g. `~/.config/tm_exclusions/report_20261217.txt`. A second archive for the same day gets a `_2`, `_3`… suffix, so no archive is overwritten. The Desktop copy is simply replaced, and a report path that is a symbolic link is written through without archiving. Archives are set to owner-only (`0600`). Archives are never pruned automatically.

The report lists installed apps, `PATH` directories and project paths, so the saved file and the Desktop copy are readable by their owner only (mode `0600`). An existing file you own is set to `0600` on the next write, even when it is read-only (`0444`).

`--add` accepts `path`, `pattern`, `pattern-if`, `prune`, and `keep`. Add `setting` lines with `--edit` or by editing `custom.conf`.
A target must be non-empty, and a `pattern` target must be a directory name glob without `/`.
Pass `--lang fr` or `--lang=fr` before or after the three `--add` operands.

### Add custom exclusions

```bash
# 🎯 Exclude a specific directory
tm-exclusions --add path ~/.deno "Deno cache — reinstallable"

# 🔍 Add a pattern for dynamic scan
tm-exclusions --add pattern .angular "Angular CLI cache"

# Exclude Meson output beside a project marker
tm-exclusions --add pattern-if 'meson.build/meson-out-*' "Local Meson build output"

# ✂️ Ignore a directory during scan
tm-exclusions --add prune ~/VMs "Skip dynamic matches"
```

In `custom.conf`, add `pattern-if|marker-glob/directory-glob|reason`. The two
globs match basenames and may use `*`, `?`, and bracket expressions. The marker
must be a regular file next to the candidate directory. Directories and
symbolic links do not qualify as markers. Quote the target when using
`--add` to preserve the globs. `keep` and `prune` still apply.

`--uninstall` requires the same marker for a `pattern-if` rule. If the marker has
disappeared, remove the existing exclusion in Time Machine settings or run
`tmutil removeexclusion "/absolute/path/to/output"` for that directory.

### Power users: cloud-sync prune opt-in

If you have a massive cloud-sync tree (Dropbox, Google Drive, OneDrive) and want dynamic-scan results under those roots to be skipped, use **`TM_EXCLUSIONS_EXTRA_CONF`**:

```bash
# 1. Copy the example file to your preferred location.
#    The example file location depends on how you installed tm-exclusions:
#
#    From a source checkout:
#      config/extra-prunes.example.conf
#
#    From `brew install tm-exclusions`:
#      $(brew --prefix)/share/tm-exclusions/extra-prunes.example.conf
#
#    From `make install` (Homebrew prefix if writable, else /usr/local):
#      $(PREFIX)/../share/tm-exclusions/extra-prunes.example.conf
#      e.g. /opt/homebrew/share/tm-exclusions/extra-prunes.example.conf

# If PREFIX isn't on PATH (e.g. a custom `make install PREFIX=...`),
# `command -v` finds nothing and SHARE_DIR below is wrong — replace it
# with the absolute path, e.g. SHARE_DIR="/custom/prefix/share/tm-exclusions".
SHARE_DIR="$(dirname "$(command -v tm-exclusions)")/../share/tm-exclusions"
cp "$SHARE_DIR/extra-prunes.example.conf" \
   ~/.config/tm_exclusions/extra.conf

# 2. Uncomment the prune lines that apply to your setup (editor of your choice):
#    prune|$HOME/Dropbox|...
#    prune|$HOME/Google Drive|...
#    prune|$HOME/OneDrive|...

# 3. Point the env var at your file (add to ~/.zshrc or ~/.bash_profile):
export TM_EXCLUSIONS_EXTRA_CONF=~/.config/tm_exclusions/extra.conf
```

The extra config is loaded **after** `default.conf` and `custom.conf`, so entries there are additive. If the file is missing or unreadable a warning is printed to stderr and the script continues normally.

> `config/default.conf` intentionally does **not** include cloud-sync prunes — those trees contain user data that you may want backed up.

---

## 🔇 Quiet Mode (cron / launchd)

Use `--quiet` (or `-q`) for unattended execution:

- No banner, no colors, no spinners, no tmux
- No per-path status lines and no size column
- Report is still printed to stdout (summary/report output is not suppressed)
- Desktop report copy is **off by default** — opt in with `--desktop-report`, `TM_EXCLUSIONS_REPORT_DESKTOP=1`, or `setting|desktop_report|true` in `custom.conf`

Both cron and launchd need the absolute install path — run `command -v tm-exclusions` and substitute it below (the example uses the Apple Silicon Homebrew path).

```bash
# Weekly cron job
0 3 * * 0  /opt/homebrew/bin/tm-exclusions --quiet 2>>/tmp/tm_exclusions.err
```

<details>
<summary>📄 launchd plist example</summary>

Save as `~/Library/LaunchAgents/com.tm-exclusions.weekly.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.tm-exclusions.weekly</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>/opt/homebrew/bin/tm-exclusions</string>
    <string>--quiet</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Weekday</key>
    <integer>0</integer>
    <key>Hour</key>
    <integer>3</integer>
    <key>Minute</key>
    <integer>0</integer>
  </dict>
  <key>StandardErrorPath</key>
  <string>/tmp/tm_exclusions.err</string>
</dict>
</plist>
```

```bash
launchctl load ~/Library/LaunchAgents/com.tm-exclusions.weekly.plist
```

</details>

---

## 📋 Requirements

| Requirement | Details |
|---|---|
| 🍎 macOS | Any version with Time Machine |
| 🐚 Bash | 3.2+ (macOS stock) |
| 🔑 sudo or an administrator account | Optional — only for system paths the user cannot write |

---

## 🔧 Environment variables

| Variable | Effect |
|---|---|
| `TM_EXCLUSIONS_DEFAULT_CONF` | Override the required default rules file. A missing or unreadable catalog stops the run. An empty file is valid. |
| `TM_EXCLUSIONS_EXTRA_CONF` | Load an additional config file after default + custom (opt-in cloud-sync prunes, see [Power users](#power-users-cloud-sync-prune-opt-in)) |
| `TM_EXCLUSIONS_REPORT` | Override report output path (overrides `setting\|report_path`) |
| `TM_EXCLUSIONS_REPORT_DESKTOP=1` | Also write a report copy to `~/Desktop` (opt-in; equivalent to `--desktop-report`; overrides `setting\|desktop_report`) |
| `TM_EXCLUSIONS_SKIP_INVENTORY=1` | Skip the inventory block (installed apps with sizes, Homebrew, PATH and its CLI tools survey) even when `--inventory` or `setting\|inventory\|true` asks for it. The inventory is off by default |
| `TM_EXCLUSIONS_SYSTEM_PATHS` | Colon-separated PATH directories treated as system (count only) in the PATH tools survey; default `/bin:/sbin:/usr/bin:/usr/sbin` |
| `TM_EXCLUSIONS_SKIP_DU=1` | Equivalent to `--no-size`: skip per-path `du` measurements, the size column, and aggregate disk usage for exclusion paths |
| `TM_EXCLUSIONS_DEBUG_FIFO` | Mirror `log_info` output to FD 5 |
| `TM_EXCLUSIONS_TMUX_BIN` | Use this exact `tmux` binary for `--tmux` (escape hatch for unusual installs and tests; a missing/non-executable path forces the fallback) |
| `TM_EXCLUSIONS_TMUX_NO_HOLD=1` | Close the `--tmux` panes immediately at the end instead of waiting for a keypress |

---

## 🔎 Current behavior notes

- Paths outside `$HOME` that the user can write (for example `/opt/homebrew/Cellar` and `/opt/homebrew/Caskroom`) are excluded like user paths, with `tmutil addexclusion` and no sudo. Only paths the user cannot write (for example `/private/var/folders`) need `sudo tmutil addexclusion -p`. If the attribute cannot be set on such a path (ACL, SIP), the run falls back to `sudo tmutil addexclusion -p`, privilege-blocked without sudo. `--uninstall` follows the same rule, and still removes a fixed-path exclusion that an older version set with sudo on a now user-writable path (with sudo; privilege-blocked without it). On writable paths, an excluded parent does not trigger the sudo fallback. If a writable child has its own fixed-path exclusion and its rule comes before the excluded parent, run `--uninstall` again after the parent exclusion is removed. An unreadable status after a privileged removal reports an error.
- When an item remains excluded through its parent after a successful privileged removal, `--uninstall` reports `ERROR` if `xattr` cannot read the item.
- Status checks, including dry-run and report-only, read system paths with unprivileged `tmutil isexcluded`. When stdin is a terminal at startup, the first privileged change prompts for the sudo password once; a background keepalive then keeps the credentials for the rest of the run. If that prompt fails, the remaining privileged changes are privilege-blocked without a new prompt. When the failure is a sudoers refusal (`sudo -v` or `sudo tmutil` answers `… not allowed to execute …`, `… may not run sudo …` or `… is not in the sudoers file`), an interactive run in a graphical session switches to the administrator window instead (see *Not a sudoer?* below), and without one only the first path reports sudo's refusal line as an error. In non-interactive runs (cron, launchd, CI, stdin redirected) without cached/passwordless sudo (`sudo -n`), each required system-path change is recorded as a privilege-blocked entry in the report and counted under `Blocked (privileges)` (separately from `Errors`), so the run exits non-zero (see [Results and exit codes](#results-and-exit-codes)); no prompt is shown. Privileged exclusions such as `/private/var/folders` use `sudo tmutil addexclusion -p` when credentials are available.
- **Not a sudoer?** When the logged-in user cannot use sudo (not in the `admin` group, no passwordless sudo), the run is interactive and a graphical session exists, privileged changes are queued and applied in a single macOS authorization window (`osascript` with `do shell script … with administrator privileges`). Type the name and password of an administrator account of the machine in that window. No sudoers rule, stored secret or lasting privilege is involved, and paths are passed as arguments, never interpolated into a shell string. Cancelling the window, or a refused password, records every queued change as `Blocked (privileges)` (not as an error). Sudoers and non-interactive runs (cron, launchd, SSH, CI) behave exactly as before. If `sudo` itself refuses `tmutil` (`… is not allowed to execute …`: an `admin` member whose sudoers policy does not cover it), an interactive run in a graphical session switches to the same window for the rest of the run instead of failing on every path; without a graphical session, that path reports sudo's message as an error and the following privileged paths are `Blocked (privileges)` without another attempt. An explicit `TM_EXCLUSIONS_PRIV_ROUTE=sudo|none` is never overridden. Force the route with `TM_EXCLUSIONS_PRIV_ROUTE=auto|sudo|admin-dialog|none` (default `auto`; `none` never prompts and only uses cached or passwordless sudo). `TM_EXCLUSIONS_PRIV_ROUTE=sudo` covers a named sudoer who is not in the `admin` group; forcing `admin-dialog` skips the terminal and graphical-session checks.
- In `--dry-run` and `--uninstall --dry-run`, paths whose changes require unavailable sudo are reported as `BLOCKED`. When sudo is usable (cached credentials, or a terminal on which the real run would prompt), the verbose terminal output and report append `(sudo)` to the planned change. The dry run never prompts for sudo: it only calls `sudo -n`. With the administrator window route, the suffix is `(admin)` and the dry run never opens the window.
- Report disk-usage uses `du -sk` and ignores permission-denied children, so partially-readable trees like `/private/var/folders` cannot abort a run under `set -euo pipefail`.
- Verbose runs show a right-aligned, human-readable size (e.g. `1.0G`) next to each processed path; missing or unreadable paths show `-` without failing, and the summary/report gain the per-status size lines (`Excluded on disk (total):`, `New this run:`, `Under blocked or failed rules (upper bound):`). Each path is measured once (`du -sk`) and the report reuses that measurement, so trees are never walked twice. `--quiet` adds no per-path lines; `TM_EXCLUSIONS_SKIP_DU=1` disables the size column as well.
- Reports include a rule summary, separate missing-path and privilege-blocked counts.
- `--uninstall` removes exclusions matching current configured static rules, dynamic matches, and discovered extra paths. It also drops retired catalog paths that are still excluded (today: the former `$HOME/Library/Developer/CoreSimulator` parent, and `$HOME/.gradle`, which the `.gradle` pattern used to match as a whole).
- Apply and `--dry-run` drop those same retired exclusions when `tmutil` still has them, then add the granular rules (CoreSimulator subdirs, `~/.gradle/caches` and `~/.gradle/wrapper`); `--dry-run` only reports the removal. A retired path you still exclude with your own `path` rule is not migrated (`--uninstall` still removes it, like any static rule), and a `keep` rule below a retired path never blocks its removal. Manual equivalent: `tmutil removeexclusion "$HOME/Library/Developer/CoreSimulator"` and `tmutil removeexclusion "$HOME/.gradle"`.
- Dynamic scan depth is intentionally capped to `find -maxdepth 6`.
- Project patterns with markers in the catalog table require regular files at the listed locations. For CMake, only the `CMakeFiles` directory is selected. Its neighbouring `CMakeCache.txt` and other contents of the build tree remain eligible for backup. A source `CMakeLists.txt` alone leaves `CMakeFiles` eligible for backup.
- Apply, dry-run, and report-only show discovered pattern matches inside real `.app` bundles as `SKIP`. The guard matches the `.app` suffix and the `Contents` directory name without regard to case and checks for `Info.plist` inside that directory. A `keep` rule can let the scan discover both a parent match and nested matches, so each appears in the report. An Electron build inside a repository (for example `dist/mac/My.app/Contents/Resources/node_modules`) also qualifies as a bundle when the scan reaches it: the dynamic scan stops at `-maxdepth 6`, so in a deep checkout (depth 8 under `$HOME` for a checkout at `~/Git/proj`) that path is never discovered and no `SKIP` appears. The guard protects bundle contents for both build output and installed apps. Use an explicit `path|` rule to exclude build output; static rules work at any depth. Uninstall still finds bundle matches to remove exclusions added by earlier versions.
- Dynamic scanning preserves tabs in paths and skips paths containing newlines.
- Default stdout shows grouped results and counters. `--verbose` adds per-path status lines; in plain output it also prints the full report. `--quiet` continues to print the full report without status lines and takes precedence over `--verbose`. The full report is always saved.
- On non-macOS or without `tmutil`, behavior is simulated (useful for tests).
- `--audit`, `--status` and `--clean-stale` run before the config and scan phases and never write the saved run report. They need `tmutil` (and, for `--audit`, the Spotlight index and the system Time Machine preferences); see [Inspect what is excluded](#inspect-what-is-excluded) for the limits. `--audit` reads the system preferences file with the tools shipped with macOS (`plutil`), never with `sudo`, and cannot see fixed-path exclusions when your terminal lacks Full Disk Access.

---

## 🧪 Development

```bash
make test     # Run all test suites, including the PTY and tmux cases when available
make test-summary  # Same suites, quiet: totals + only the failed assertions (nonzero on failure)
make lint     # ShellCheck on all .sh files
make check-conf  # Validate config/*.conf syntax (also part of make check)
make check-i18n  # Verify en/fr locales define the same MSG_* keys (also part of make check)
make setup    # Activate the local git hooks (core.hooksPath = .githooks), incl. the pre-commit lint hook
make version  # Print the current tm-exclusions version
make install  # Homebrew bin if writable, else /usr/local (admin prompt if needed)
```

Concurrent test runs can share the per-user `bash` shim. Its link is replaced
atomically so tests can keep launching Bash during setup in another worktree.

### Pre-commit hook

`make setup` points `core.hooksPath` at `.githooks/`, which activates [`.githooks/pre-commit`](.githooks/pre-commit). It only looks at the files **staged** for the commit (never the whole working tree) and stays fast:

- staged `*.sh` → ShellCheck (same options as `make lint`); `locales/*.sh` → `bash -n`. The **staged content** is checked (exported from the index to a temporary directory), not the working-tree file, so a partially staged file is judged on what will be committed; files it sources are resolved from the working tree;
- staged `*.conf` → `scripts/check-conf.sh` (config syntax);
- a locale file staged without its sibling → non-blocking reminder to run `make check-i18n`.

A ShellCheck or config error blocks the commit; a missing `shellcheck` only prints a warning (CI still lints). Skip it for one commit with `git commit --no-verify`.

There is no one-line permanent opt-out: any `make` invocation (even `make help`) sets `core.hooksPath` back to `.githooks` (a different local value is reported on stderr before it is replaced), and the fallback hooks installed by `make setup` in `.git/hooks` do the same on the next commit, checkout or merge. `git config --unset core.hooksPath` therefore only lasts until then. `TM_EXCLUSIONS_NO_HOOKS=1 make …` skips the automatic `make` bootstrap (an explicit `make setup` still installs the hooks); to turn the hooks off for a clone, unset `core.hooksPath`, export `TM_EXCLUSIONS_NO_HOOKS=1` and delete the fallbacks in `$(git rev-parse --git-common-dir)/hooks`.

### Releasing

```bash
# 1. Open a release PR that bumps VERSION and CHANGELOG:
make release VERSION=1.1.0

# 2. After merging the release PR, tag the merge commit (GPG-signed):
make tag VERSION=1.1.0
```

> Tags must be GPG-signed (enforced by the `tag` ruleset). Set `user.signingkey` in your git config first.

CI handles the rest: creates GitHub release, computes tarball SHA256, and updates the [Homebrew formula](https://github.com/qveys/homebrew-tools).

---

## 📚 Documentation

- [Contributing](CONTRIBUTING.md) — how to build, test, and submit changes
- [Maintainers](MAINTAINERS.md) — project members, roles, and access to sensitive resources
- [Dependencies](docs/DEPENDENCIES.md) — how runtime and CI dependencies are selected, obtained, and tracked
- [Architecture](docs/ARCHITECTURE.md) — control flow, config, and `tmutil` behaviour
- [Threat model](docs/THREAT_MODEL.md) — security assessment
- [Security policy](SECURITY.md) — how to report a vulnerability
- [Code of conduct](CODE_OF_CONDUCT.md)

---

## 📄 License

MIT

---

<p align="center">
  <sub>Made with ☕ on macOS — because your backups shouldn't weigh more than your code.</sub>
</p>
