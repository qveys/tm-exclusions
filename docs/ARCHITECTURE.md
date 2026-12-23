# Architecture

## Overview

`tm-exclusions` is a single-file Bash CLI (`tm_exclusions.sh`) that manages macOS Time Machine exclusions for developer machines. It identifies regenerable content (caches, dependencies, build artifacts) and excludes them from backups via `tmutil`.

## Control Flow

```text
main()
  ├── Pre-scan args for --lang and --quiet
  ├── detect_language()
  ├── parse_args() and validate mode and force combinations
  ├── cmd_export_brewfile()       ← standalone --export-brewfile (exits before config/scan; no tmutil, no sudo)
  ├── Handle config commands (--init, --add, --list, --edit, --help, --version)
  ├── Handle standalone commands (--audit, --status, --clean-stale, --export-fixed-paths): own flow, exit before the scan
  ├── tmux_launch()               ← optional --tmux (interactive TTY only; exits with the inner run's status)
  ├── acquire_mutation_lock()     ← apply and uninstall, except --dry-run
  ├── check_environment()
  ├── load_config()
  │   ├── parse_config_file(default.conf)
  │   ├── parse_config_file(custom.conf)  [merged]
  │   └── parse_config_file($TM_EXCLUSIONS_EXTRA_CONF)  [optional, append]
  ├── collect_post_scan_paths()  ← brew --cache + opt-in VM/disk images (deduped list)
  ├── migrate_retired_exclusions() ← remove retired exclusions (preview in --dry-run)
  ├── check_keeps()              ← flag existing exclusions on protected paths
  ├── apply_static_paths()       ← process 'path' entries
  ├── scan_dynamic_patterns()    ← process 'pattern' entries with find
  ├── apply_extra_paths()        ← apply paths from collect_post_scan_paths()
  └── generate_report()
```

## Mutation Lock

Apply and uninstall acquire the same private directory under
`~/.config/tm_exclusions` using atomic `mkdir`. The path is independent of
catalog and report overrides. The inner tmux process acquires the lock after
the handoff. The lock spans status reads, retired-rule migration, all mutations,
and report generation. A contending mutation run returns 1 with a localized
stderr diagnostic before making any status reads or writing a report.
Read-only invocations bypass acquisition and can write reports independently.

The directory holds the owner's PID. INT, TERM and HUP are deferred during
acquisition until ownership is registered. The existing signal and exit
cleanup removes the owner's PID file and directory. A missing, invalid or
unreachable PID still blocks acquisition. The PID can be reused, and an
in-flight `tmutil` can outlive a killed CLI. For a stale lock, follow the
[manual recovery steps](../README.md#overlapping-scheduled-and-manual-runs)
with scheduled runs paused.

## Config Merge Order

Configuration is loaded and merged in this order:

1. **Default rules** — resolved by `resolve_default_conf()`: if **`TM_EXCLUSIONS_DEFAULT_CONF`** is set, its value is used as the rules file path and resolution stops (absolute path recommended; relative paths are passed through as-is). Otherwise, fallback checks in order: repo-relative `config/default.conf`, `../share/tm-exclusions/default.conf` beside the installed binary, `/usr/local/share/tm-exclusions/default.conf`, `/opt/homebrew/share/tm-exclusions/default.conf`, `/usr/share/tm-exclusions/default.conf`.
2. `~/.config/tm_exclusions/custom.conf` — user-defined rules
3. (optional) `$TM_EXCLUSIONS_EXTRA_CONF` — additional additive config file

A missing or unreadable default catalog records a configuration error. Custom report settings are still loaded, and the CLI writes the error report before any exclusion processing. An empty default catalog is valid.

After all three config files are parsed, `derive_bak_old_prunes()` runs a one-time pass over `CONF_PATHS`. For every static `path|<P>` rule, it automatically appends `<P>.bak` and `<P>.old` to `CONF_PRUNES` (if not already present). This means common shadow copies produced by tool reinstalls or migrations (e.g. `.bun.bak`, `.npm.bak`, `.cargo.bak`) are silently skipped during the dynamic scan without requiring explicit catalog entries. Only `path|` entries trigger auto-derivation — `pattern|` and `prune|` entries are not processed. The auto-derived prune entries only affect `is_pruned()` / `scan_dynamic_patterns()`; `apply_static_paths()` is unchanged and will never call `tmutil addexclusion` on `.bak`/`.old` paths (which may not exist on most machines).

Strings for **en** / **fr** live in `locales/{en,fr}.sh`; see **`docs/I18N.md`**.

Later **rule** entries (`path` / `pattern` / `pattern-if` / `prune` / `keep`) are appended; there is no override or deduplication. **`setting`** lines are last-wins (a later file or later line replaces the earlier value for that key). Both files use the same `type|target|reason` format.

Targets may use leading `~` (expanded to `$HOME`) or the literal substring `$HOME` (expanded at parse time). For `setting|report_path|<file>`, those expansions apply to the **value** (third field). `path` targets may also contain glob metacharacters (`*`, `?`, `[`); they are expanded with `compgen -G` at load time. Unmatched globs are dropped so a literal `*` is never passed to `tmutil`. This is how versioned folders such as `$HOME/Library/Application Support/JetBrains/IntelliJIdea2026.3/plugins` are covered without listing every IDE release.

## Config Entry Types

| Type | Behavior |
|---|---|
| `path` | Static exclusion: apply `tmutil addexclusion` to the expanded path (optional glob expansion at load time) |
| `pattern` | Dynamic scan: a single `find $HOME -maxdepth 6 -type d \( -name <p1> -o -name <p2> … \)` over all patterns, then exclude matches |
| `prune` | Scan skip: paths under this prefix are ignored during dynamic pattern scanning (not excluded from backup) |
| `pattern-if` | Conditional scan match using `marker-glob/directory-glob` |
| `keep` | Protect a literal path and descendants across all modes; also block ancestor exclusions. Existing exclusions are reported, not automatically removed — except retired catalog exclusions (`migrate_retired_exclusions()`): the migration drops those before keeps are checked, so a `keep` below a retired path gets its parent exclusion removed, unless an active static `path` rule still asks for that path. |
| `setting` | Preference, not a Time Machine rule. Keys: `report_path` (saved report **file** path) and boolean `desktop_report` / `scan_images` / `inventory` (`true`/`1`/`yes` or `false`/`0`/`no`). Unknown keys and invalid `desktop_report` / `inventory` values warn on stderr and are ignored. |

## Scan Logic

Dynamic scanning walks `$HOME` with a single `find` — `-maxdepth 6` keeps execution time practical — that ORs every configured pattern into one expression: `find $HOME -maxdepth 6 -type d \( -name p1 -o -name p2 … \)`. One traversal of the tree discovers all patterns at once (#50), and the traversal itself is pruned in three layers (#13, see [Scan pruning layers](#scan-pruning-layers)) so subtrees whose matches would be discarded anyway are never walked. The `scan_dynamic_patterns()` function then uses a two-phase approach to collect and process matches:

**Phase 1: Collect**  
The single consolidated `find` locates every directory matching any configured pattern. Each discovered directory is tagged with every configured pattern whose glob matches its basename (the same `(dir, pattern)` pairs the per-pattern `find -name <pattern>` calls produced). Each temporary record starts with a numeric pattern ID or prune marker, followed by a tab and the complete path. Pattern IDs follow C lexical order.

For `pattern-if`, only the directory glob goes into `find -name`. The rule is
guarded, so it cannot prune traversal at a candidate. The classifier checks
for a matching regular sibling file before emitting a record in any mode,
including uninstall. Processing then applies the existing guards for the
candidate basename and uses the full `pattern-if` rule for report provenance.

**Phase 2: Sort and process**  
The aggregated results are sorted lexically (`LC_ALL=C sort`) by the complete path after the first tab, then numerically by pattern ID for matches on the same path. This preserves embedded tabs and guarantees parents precede their children because an ancestor path is a strict string prefix of any descendant. Each candidate is then processed in order:

1. Validate with `pattern_match_allowed`. Apply, dry-run, and report-only record each discovered pattern match inside an application bundle as `SKIP` in the report and trace. Each entry counts as checked and skipped. The guard checks for `Info.plist` inside the matched `Contents` directory and matches `.app` and `Contents` without regard to case. Bundle matches bypass Time Machine status checks. A `keep` rule disables layer 3 of scan pruning, so a parent match and its nested matches can each produce a `SKIP`. The guard uses the same bundle markers for installed apps and build output, including an Electron build at `dist/mac/My.app/Contents/Resources/node_modules`. The scan stops at `-maxdepth 6`, so in a deep checkout (depth 8 under `$HOME` for a checkout at `~/Git/proj`) that path is never discovered and no `SKIP` appears; a `path|` rule works at any depth. Use an explicit `path|` rule to exclude such build output. Uninstall can still find and remove past exclusions. Other guards check the pattern's context. For example, **`target`** needs a Rust/Cargo, Maven, or Gradle project marker in its parent, and **`worktrees`** needs a typical Git or Cursor layout.
2. Skip if the path falls under a config-level prune zone (`is_pruned` — logs `MSG_PRUNE_SKIP`).
3. Skip silently if the path is already covered by a previously-kept path (`is_covered_by_kept`). This prevents redundant exclusions for descendants of an already-excluded parent (e.g., if `~/Git/proj/node_modules` is kept, then `~/Git/proj/node_modules/.pnpm/foo/node_modules` is automatically skipped).
4. If the path passes all checks, record it in the kept-paths file and apply the exclusion.

**Kept-paths tracking**  
A temporary file (`kept_file`) tracks all paths that have been kept. This file is seeded with `CONF_PATHS` (static exclusions) at the start, so dynamic candidates falling under a static rule (e.g., `~/.npm/_npx/X/node_modules` under `~/.npm`) are also pruned. Each path that passes validation is appended to the kept-file before applying the exclusion, ensuring later matches in the same scan see it as already covered.

**Helper functions**  

- `path_under(descendant, ancestor)`: Returns 0 if `descendant` is the same as or under `ancestor`. Uses a quoted case pattern so paths with glob metacharacters (`*`, `[`, `?`) are matched literally.
- `is_covered_by_kept(check, kept_file)`: Returns 0 if `check` is covered by any entry in the kept-paths file (i.e., if any kept path is a prefix of `check`).

## Scan pruning layers

The scan used to filter after discovery: `find` walked every directory under `$HOME` (down to depth 6) and the results were then dropped by the prune zones and the kept-prefix check. Since #13 the `find` expression itself stops descending where the post-filters are guaranteed to drop everything below, in three layers. Each layer only skips subtrees whose matches the filters would discard, so the set of excluded paths is identical to the full traversal; the post-filters (`pattern_match_allowed`, `is_pruned`, `keep_blocks`, `is_covered_by_kept`) are unchanged and stay as the safety net.

| Layer | Expression | Skips | Active |
|-------|------------|-------|--------|
| 1. Prune zones | `-path <zone> -print -prune` | everything under each existing `prune` zone (`~/Library`, `~/.bun`, the `.bak`/`.old` shadow copies, …) | all modes, including `--uninstall` |
| 2. Static exclusions | `-path <path> -prune` | everything under an existing `path` rule not blocked by a `keep` (the tree is excluded wholesale, so nested matches are redundant) | not in `--uninstall` |
| 3. Unconditional matches | `-name <pattern> -print -prune` | everything below a directory matched by a pattern with no match guard (e.g. below `node_modules`: `.pnpm/*/node_modules`) | not in `--uninstall`, and only when no `keep` rule exists |

Paths containing newlines are pruned before discovery output reaches the line-based classifier.

- **Layer 1** prints each zone root once before pruning it; the scan reports one `PRUNE  <path> (scan skipped, not an exclusion)` entry per zone root (and the `Prune zones:` counter counts zones). Before #13 it reported one entry per nested match, which the traversal no longer visits. The zone is still never excluded from Time Machine.
- **Layer 2** reuses the kept-file seed of the prefix-prune (#23): a static path seeded there already covers all of its descendants, so descending adds nothing. Static paths protected by (or protecting) a `keep` are not seeded and not pruned.
- **Layer 3** applies to patterns without their own match guard. Every descendant of a skipped bundle match is also inside the bundle, so pruning below that match is safe. Patterns listed in `pattern_is_guarded()` may be dropped after discovery while leaving eligible descendants, so their subtrees keep being traversed. A test keeps that list in sync with `pattern_match_allowed()`. With any `keep` rule configured the layer is off: a `keep` decides per match whether a directory is excluded, so nothing can be assumed covered.
- `--uninstall` bypasses the kept-prefix filter on purpose (every nested exclusion added by older versions must be removed individually), so only layer 1 applies there.
- Only existing, shallow-enough (depth ≤ 6) directories that are not symbolic links become `-path` clauses; glob metacharacters in zone names are escaped. Anything else is simply handled by the post-filters.

Elixir, CMake, Dart/Flutter, Zig, Elm, and Godot guards check for the regular marker files listed in the built-in catalog table in the [README](../README.md). CMake checks the candidate's immediate parent for `CMakeCache.txt` and selects only `CMakeFiles`. Dart and Flutter check the parent for `pubspec.yaml` and the candidate `.dart_tool` directory for `package_config.json`. Traversal continues below a rejected `.dart_tool`, where other pattern rules can still match. Uninstall can remove an exclusion from these directories after their project markers disappear.

`TM_EXCLUSIONS_NO_SCAN_PRUNE=1` disables all three layers (old full traversal, per-match prune entries). It exists to measure and to roll back.

Reproducible before/after numbers: `scripts/measure-scan.sh` builds a fake tree under a temporary `HOME` (stub `tmutil`, `--dry-run`), counts the directories `find` evaluates and the wall time with and without pruning, and checks that the processed paths are identical (`--baseline PATH` compares against another checkout's script). `tests/test_scan_pruning.sh` proves parity (same `tmutil` calls, same order, apply / `--uninstall` / `keep`) and that pruned subtrees are never visited.

## Prune Logic

The config loader strips trailing slashes from prune zones and preserves the filesystem root. Prune entries prevent the scanner from processing found directories under certain trees. For example, `prune|~/Library` prevents the tool from applying exclusions to `node_modules` directories inside `~/Library`, which are better handled by static path rules.

Prune does NOT apply a Time Machine exclusion. It only keeps the dynamic scan out of the zone: `find` does not descend into it (layer 1 above), and `is_pruned` remains as a post-filter for anything that still reaches it. Each reached zone root emits one `PRUNE  <path> (scan skipped, not an exclusion)`
report detail and verbose console line (`MSG_PRUNE_SKIP` localizes the explanation,
without a trailing colon). `record_prune()` places these decisions under the localized
**Prune zones** category, increments `TOTAL_PRUNED`, and preserves explicit prune rule
provenance. Auto-derived zones have no explicit rule context. The report header and
console show **Prune zones:** separately from **Skipped:** (`TOTAL_SKIPPED` stays
unchanged). When `TM_EXCLUSIONS_NO_SCAN_PRUNE=1` restores full traversal, each discovered
match rejected by the prune post-filter emits the same detail and increments the same
counter. When loading config, the parser collects explicit prune rules in declaration
order. The report uses the first rule that covers the path, so each decision scans only
the prune rules.

Package-manager reinstalls often leave a sibling of a catalogued cache (e.g. `~/.bun.bak` next to `~/.bun`). Those trees are not covered by the live-path prune (`~/.bun` does not match `~/.bun.bak`), so the default catalog ships explicit prune zones for `.bak` / `.old` siblings of `.bun`, `.npm`, `.yarn`, `.pnpm-store`, and `.cargo` ([#25](https://github.com/qveys/tm-exclusions/issues/25)). This stops the `dist` / `node_modules` scan from emitting one exclusion per nested package without excluding the backup directory from Time Machine.

## Exclusion Application Strategy

For the static pass, `apply_static_paths()` indexes the first category and rule context for each path once, then processes `CONF_PATHS` in order. Duplicate paths keep the first rule's metadata. Report lines record rule context events in processing order, and `generate_report()` counts them in first-seen order.

Static, dynamic and discovered paths share `process_path()`. For each path:

1. Reject keep-protected paths and ancestors; then check if the path exists on disk. If not, skip it.
2. Check `tmutil isexcluded`: 0 = excluded, 1 = included, 2 = unknown/error. Unknown status is an error and never permits a mutation; excluded paths are recorded as already excluded.
3. If not excluded, call `tmutil addexclusion` (or simulate in dry-run).
4. Record the result for the report.

This makes the tool **idempotent**: running it multiple times produces the same result.

Status checks run `tmutil isexcluded` directly for all paths; it answers `[Excluded]` for both kinds of exclusion below.

The mutation route follows the **write permission**, not the location (`path_needs_privilege()`):

- A path under `$HOME`, or a path outside it that the user can write (`[[ -w path ]]`, for example `/opt/homebrew/Cellar` on Apple Silicon), takes plain **`tmutil addexclusion`** / `removeexclusion`: an extended attribute on the item, no sudo. If the attribute cannot be set on such a path outside `$HOME` (ACL, SIP), `tm_add_exclusion()` falls back to the fixed-path route below.
- A path outside `$HOME` that the user cannot write (for example `/private/var/folders`, `/Library/Developer/CoreSimulator`) uses **`sudo tmutil … -p`** (privileged fixed-path exclusions). `-w` is always true for root, so root keeps this route for every path outside `$HOME`. A path that no longer exists (`--uninstall --force`) keeps it too.

Interactivity is decided once in `main()` (`INTERACTIVE_TTY`, from `[[ -t 0 ]]`) before any processing: `process_path()` runs inside loops fed by heredocs, where a `-t 0` test is always false (#163). `sudo_usable()` is true when `sudo -n true` succeeds or when `INTERACTIVE_TTY=1` and no sudo prompt has failed yet; it only calls `sudo -n`, so the dry-run copies the apply decision without prompting and marks the change `(sudo)`. In apply, `sudo_refresh()` runs `sudo -v` (sudo reads the password from the terminal) before the first privileged call; a failed refresh sets `SUDO_PROMPT_FAILED`, blocks that path, and later paths are blocked without a new prompt. When the failure is a sudoers refusal (see *Sudoers refusal* below), the first path instead falls back to the authorization window or, without one, reports sudo's refusal line as an `ERROR`; later paths are then `Blocked`.

When stdin is not a TTY at startup and there is no **passwordless sudo** cache (`sudo -n` fails), required privileged mutations are **reported as privilege-blocked** (`Blocked (privileges)`, apart from `Errors`) with exit 1 and a clear log/report line so CI and automated smoke tests do not block on a sudo password.

`--uninstall` on a user-writable path outside `$HOME` removes the sticky attribute without sudo, then reads the status again. For a symlink, it checks the target before using the link's parent to infer inheritance. An excluded target is checked against its own parent and used for the fixed-path removal. If the path is still excluded and its parent is included, the tool uses `sudo tmutil removeexclusion -p` or reports a privilege block if sudo is unavailable. An excluded or unreadable parent does not trigger this fallback. A fixed-path exclusion hidden under an excluded parent can therefore take two runs to remove when a writable child rule comes first. When that parent is excluded outside the tool's rules, `tm_remove_exclusion()` sees the excluded parent and skips the `sudo tmutil removeexclusion -p` fallback, so the child's fixed-path entry is never removed and every `--uninstall` run reports `REMOVE` for the child.

After either privileged route, the tool reads the status of the path passed to `sudo` again. An unreadable status reports `ERROR`. If the path is still excluded, its parent must be confirmed excluded and the child's sticky exclusion attribute must be confirmed absent. In this case the tool uses the successful command's exit status as evidence of fixed-path removal, because `tmutil isexcluded` cannot distinguish a fixed-path entry from inheritance.

After a successful `sudo tmutil removeexclusion -p`, `tm_verify_fixed_removal()` invokes `xattr` without an additional `sudo` to check for a sticky exclusion when both the item and its parent still report `Excluded`. If `xattr` cannot read the item (for example, `Permission denied` on a mode `000` item), `--uninstall` reports `ERROR` even though the removal command succeeded. The error repeats whenever a run again succeeds at the privileged removal and reaches this check while the item remains unreadable and the parent remains excluded; a run without usable sudo reports `BLOCKED` for the privileged step instead.

### Inspection, cleanup, and fixed-path migration

`main()` dispatches these right after the config commands, before the tmux
hand-off, the mutation lock, `load_config()` of the run, the scan and
`generate_report()`; so they accept any path, never write the saved report or the
custom config (`ensure_custom_conf_exists` is skipped) and exit with their own
status. The argument pre-scan rejects combinations with configuration subcommands
in either order. They share the `tmutil` wrappers and the pure readers below, which tests
stub the same way `tmutil` is stubbed:

| Reader | Source | Test seam |
| --- | --- | --- |
| `tm_read_status` / `tm_is_excluded` (+ `status_prefetch_file`) | `tmutil isexcluded` | fake `tmutil` |
| `tm_index_excluded_paths` | Spotlight index: `mdfind -0 'com_apple_backup_excludeItem = "com.apple.backupd"'` | `TM_EXCLUSIONS_MDFIND` (command name) |
| `tm_read_fixed_paths` | `SkipPaths` in `/Library/Preferences/com.apple.TimeMachine.plist`, read element by element with `plutil -extract … raw -n` | `TM_EXCLUSIONS_TM_PLIST` (file) and a fake `plutil` |

This is the dual `tmutil` strategy seen from the read side: `tmutil` can only
*probe* a path, so listing exclusions needs the index for attribute exclusions
and the preferences for fixed-path ones.

- **`--status`** (`cmd_status`): reads the status of the target through the
  existing reader. With `--children` it lists one level with a glob (names with
  spaces, tabs and leading dots, `LC_ALL=C` order, regular names then dot names),
  prefetches the statuses in parallel and prints `<status>  <path>`. An unreadable or
  unrecognized answer is `unknown` and makes the exit status non-zero.
- **`--audit`** (`cmd_audit`): paths from both sources are validated as complete
  records before building the line-based status lists. Index paths are confirmed
  with the status reader (a stale entry is dropped and counted), then
  `audit_classify` decides the class with the same functions the run uses:
  `keep_blocks` (conflict), the loaded `path` targets, and for attribute
  exclusions, `pattern_match_allowed` plus `is_pruned` within the scan depth
  below `$HOME`. `path_state` supplies positive evidence for "stale": the
  nearest existing ancestor must be a searchable, listable directory. A
  `/Volumes` path or alias also needs a device boundary at the physical mount
  point. An index failure, or no index at all, exits non-zero
  before any list is printed; an unreadable fixed-path source is reported and
  marks the audit incomplete (never an empty list). It performs no mutation and no
  `sudo` call.
- **`--clean-stale`** (`cmd_clean_stale`): can remove fixed-path exclusions
  after confirmation. It resolves the root physically from the working directory. Candidates
  are fixed-path entries with a missing target whose nearest existing ancestor
  places it inside that physical root and with no matching current rule. The
  preview is printed; `--dry-run` stops there. The prompt needs a foreground
  terminal. An affirmative answer acquires the mutation lock and reaches
  `sudo_usable`/`sudo_refresh`. Before each `sudo tmutil removeexclusion -p` the
  list is re-read, the root's device and inode are re-checked, and the target's
  absence, volume and physical location are checked again. Afterwards the list is
  read to verify the removals. It never runs inside the apply or uninstall flows.
- **`--export-fixed-paths`** (`cmd_export_fixed_paths`): reuses
  `tm_read_fixed_paths`, which uses structured `plutil` reads for the
  `SkipPaths` array and its string elements. The export loads the current
  configuration for `keep_blocks`, strips trailing slashes while preserving
  the root path, and checks each distinct path in byte order.
  It reports missing or unverifiable paths and skips targets containing
  config delimiters, control characters, the literal `$HOME` token or glob
  metacharacters. After validation it creates the destination with noclobber
  and sets mode `0600` before writing each eligible absolute path as a commented
  rule. It removes the new file if setting permissions or writing fails.
  The command reads the source preferences and config as the current user.
  The export is its only durable write. Uncommented rules use the normal loader
  through `TM_EXCLUSIONS_EXTRA_CONF`.

### tmutil Wrappers

All `tmutil` interaction goes through wrapper functions (`tm_is_excluded`, `tm_add_exclusion`, `tm_remove_exclusion`). On non-macOS systems or when `tmutil` is absent, these functions simulate behavior (always report "not excluded," no-op on add/remove). This allows the tool to run its scan and config logic anywhere for testing.

Status reads are batched: before each decision pass (static rules, discovered matches, extra paths), `status_prefetch_file` reads every candidate path with `TM_EXCLUSIONS_STATUS_JOBS` (default 4) concurrent `tmutil isexcluded` processes and records the answers in `STATUS_CACHE`. `tm_is_excluded` then reads that table instead of paying one XPC round trip per path (0.07-0.15 s each, around a thousand paths per run). Writes stay sequential and in order, and the cache is dropped after each pass so the verification and migration phases read the real status.

### Administrator authorization window (`admin-dialog` route)

`priv_route()` runs once in `main()` (after `check_environment`) and sets `PRIV_ROUTE`, from `TM_EXCLUSIONS_PRIV_ROUTE=auto|sudo|admin-dialog|none` (default `auto`):

- `auto` picks `admin-dialog` only when `tmutil` exists, `INTERACTIVE_TTY=1`, `osascript` exists, `sudo -n true` fails, the user is not a member of the `admin` group (`dseditgroup -o checkmember`) and the session is graphical (`launchctl managername` is `Aqua`). Otherwise it keeps `sudo`: sudoers and non-interactive runs are unchanged.
- `sudo` and `admin-dialog` force a route. `sudo` handles a named sudoer outside the `admin` group; forcing `admin-dialog` ignores the TTY and Aqua guards. `none` never prompts: `sudo_usable()` only accepts `sudo -n`.

With `admin-dialog`, `sudo_usable()` is true (no check before the window), no keepalive starts, and `tm_add_exclusion()` / `tm_remove_exclusion()` do not call `sudo`: they queue the change (`admin_queue_push`, parallel `ADMIN_Q_*` arrays, no associative array for Bash 3.2) and return `4`. `process_path()` completes the entry with its display path, size state and rule category/context (`admin_queue_complete`) and defers the counters and report line. `admin_dialog_flush()` runs after `apply_extra_paths` and before `generate_report`: one `osascript -` call whose AppleScript (`on run argv`) (`admin_dialog_script`) builds `/usr/bin/tmutil addexclusion|removeexclusion -p <quoted form of path> 2>&1` followed by an `@@rc:<token>:<index>:<status>` marker (the token is random per run and passed in argv, so tmutil output cannot forge a status) for each item and runs them in one `do shell script … with administrator privileges`. `do shell script` runs `without altering line endings` so the output already uses LF, and the Bash CR-to-LF conversion is an extra safeguard; only markers with the run token and the expected index count as statuses. Identical (op, target) pairs are queued once. The flush reads the markers in order, then uses the same accounting as the sudo route (`TOTAL_EXCLUDED`, `ADD`/`REMOVE` report lines, `tm_verify_fixed_removal()` for removals). A cancelled (-128) or refused window makes every queued change `Blocked` via `record_blocked`; `Errors` is unchanged. A non-zero `tmutil` status is an `ERROR` with its message. In `--dry-run` the suffix is `(admin)` (`MSG_DRY_RUN_ADMIN`) and nothing opens. Sudoers refusal: when `sudo tmutil … -p` fails with a policy line of sudo itself (`sudo_refused_by_policy`, line-anchored: `Sorry, user X is not allowed to execute …`, `Sorry, user X may not run sudo …`, `X is not allowed to run sudo on H.`, `X is not in the sudoers file[.]` with X one word without `/`; a tmutil message that merely quotes such words is not a refusal; the refusal line itself, not the warnings before it, is what an error reports), `sudo_policy_fallback()` stops the sudo refresh loop, sets `SUDO_PROMPT_FAILED` and `SUDO_POLICY_DENIED` (later paths are blocked, not retried: `sudo_usable()` returns false even when `sudo -n true` still passes) and, only for `TM_EXCLUSIONS_PRIV_ROUTE=auto` with a TTY, `osascript` and an Aqua session, switches `PRIV_ROUTE` to `admin-dialog` so the failed change is queued (return `4`) like the following ones. The same handling applies when the refusal comes from `sudo -v` in `sudo_refresh()` (an admin-group member whose sudoers rule does not cover the host): `sudo_refresh_failed()` queues the change for the window (return `4`) or, without a window, reports sudo's line as the error of the first path; `sudo_refresh()` does not ask sudo again afterwards. A refused removal (`--uninstall`) reports sudo's message in its error line (`REMOVE_STDERR`) like an addition. Tests: `tests/test_admin_dialog.sh` (stubbed `osascript`).

A background **sudo credential refresh** loop may start when a privileged path (outside `$HOME` and not user-writable) is processed, mirroring long interactive runs.

`tm_add_exclusion` captures stderr from both direct and sudo calls. On failure,
`process_path` puts that text on one line in the report, stderr log and trace.

### Cleanup and Signal Traps

The tool traps `EXIT`, `INT` (SIGINT), `TERM` (SIGTERM), and `HUP` (SIGHUP) via `cleanup()` and `on_signal()`:

- **Temporary file tracking**: All temporary files (dynamic scanning, disk inspection, space journal) are created by `make_tmp_file` inside one private work directory (`mktemp -d`, created on first use by `ensure_tmp_dir`) held in `TMP_DIR` and removed on normal completion or when receiving an interruption signal (only the exact `tm_exc_work.XXXXXX` path returned by `mktemp -d`; a `TMPDIR` containing a control character such as a newline falls back to `/tmp`, and `TMPDIR` is resolved once to its physical path so a symbolic link retargeted meanwhile cannot strand the directory). Around that single `mktemp -d`, `INT`/`TERM`/`HUP` are switched atomically to a recorder (the `mktemp` child ignores them), then the normal handlers are restored and a recorded signal is replayed to them (cleanup, exit `128+n`): no signal is lost and none can leave a loose `tm_exc_*` entry in `TMPDIR` (covered by `tests/test_tmp_signal.sh`).
- **Sudo keepalive**: The background `sudo -n -v` keepalive loop is automatically terminated on exit or signal to prevent orphan background processes.
- **Signal propagation**: On trapped signals, cleanup executes and the signal is re-delivered to the process to preserve standard POSIX exit status.

### Note on Time Machine UI

Some exclusions applied via `tmutil addexclusion` (user-level "sticky" exclusions) may not be visible in System Settings > Time Machine. This is expected macOS behavior. Use `tmutil isexcluded <path>` to verify exclusion status.

### Exclusions, local snapshots and backup history

An exclusion only changes what Time Machine includes in **future backups on the backup destination**, for both routes above (sticky attribute and fixed-path). The tool is not retroactive and does not manage Time Machine storage:

- **Future backups on the backup destination:** an excluded path is left out of later backups there.
- **Existing backup history:** copies already stored on the backup destination remain; Time Machine manages that history and its retention, and an exclusion does not purge it.
- **Local APFS snapshots:** Apple's Time Machine guide states that excluded items still appear in local snapshots, so an exclusion does not keep a path out of snapshots taken later either. A snapshot already taken is not rewritten and can keep holding the blocks of files it captured until Time Machine deletes it (Apple says it does so as snapshots age or as space is needed).
- **Files on disk:** the tool only calls `tmutil isexcluded`, `addexclusion` and `removeexclusion`. It deletes no file, snapshot or backup, and has no snapshot inspection or cleanup command (out of scope).

Consequence for the size figures (see "End-of-run banner and size per status"): they sum `du -sk` of the tracked paths on the Mac. They are a display value, not a prediction of space recovered on the Mac or on the backup destination. Example: a `node_modules` reported as 8 GB under **New this run** is excluded; if the folder is later deleted while a local snapshot still holds some of its blocks, the storage figure macOS shows may not change as much as the report figure suggests, and how much stays allocated cannot be derived from the 8 GB. macOS counts the space used by local snapshots as available storage, so what it calls available can include space that snapshots still hold. The README states the same rules under "What an exclusion changes (and what it does not)". Sources: Apple Support [102154](https://support.apple.com/en-tm/102154) (local snapshots and available storage) and the [Mac User Guide](https://support.apple.com/en-euro/guide/mac-help/mh15622/mac) (excluded items in local snapshots).

## Terminal presentation

`init_ui()` enables presentation only for a TTY stdout, a non-dumb `TERM`,
non-quiet output and no non-empty `NO_COLOR`. Section headings and status logs
use ANSI colors and Unicode icons. `progress_start` / `progress_step` count
static rules and discovered extra paths. The dynamic scan displays the last path
written by find, samples the classification path, and numbers sorted candidates
as they enter processing.
Blocking stages display elapsed seconds using a background timer joined by
`clear_progress` before the next output and on cleanup. Opt-in image discovery streams visited directories and
matching images from one NUL-delimited `find` traversal. `show_scan_path()`
rewrites one status line, abbreviates HOME, sanitizes control characters and
truncates long paths to fit the terminal (allowing two cells per character).
The Homebrew lookup gets a waiting message before traversal starts. Only image
candidates count toward the 50-result cap; a 51st candidate produces a `LIMIT` report line. The stream is drained so genuine `find` failures remain detectable; sparsebundle contents and
iCloud subtrees remain pruned. Report preparation keeps a heading because its
total work is not known in advance.

`log_path_result()` buffers presentation events separately from exclusion decisions
and report details. At each phase boundary, `flush_path_results()` emits them under
one `══ Category ══` header per category (`ui_category()`; categories in order of first
appearance, none under `--quiet`), then counts by action and natural root: `Git/<repo>`, a hidden `~/.tool`, or the matched
directory’s direct parent. Missing and already-excluded paths use counters without
path lists. Prune results are counted by root. Errors and privilege skips bypass
this buffer and remain individually visible on stderr.

Default output shows these groups and final counters, including when redirected.
`-v` / `--verbose` restores individual status lines and the plain full report.
Interactive runs retain their compact final summary; the informational inventory
(Homebrew cask/formula names included), when requested with `--inventory`, is the exception and is also printed inline.
`--quiet` takes precedence:
no status lines, and the full report on stdout, as before. All modes save the same
complete report; if writing fails, compact output falls back to the full report.
Debug FD 5 receives undecorated console messages, plus the live trace events
described in "Trace log" below.

### Optional two-pane tmux interface (#14)

`--tmux` (`TMUX_MODE`) requests a two-pane tmux view during an **interactive**
run. After the config subcommands are handled (so `--help` / `--init` / `--add`
/ `--list` / `--edit` never launch it), `main()` calls `tmux_launch`, which
declines — returning 1 and leaving the normal run unchanged — unless all of
these hold: the flag was passed, stdout **and stdin** are TTYs (attach needs
both), the run is not `--quiet`, tmux is resolvable (on `PATH` or via
`TM_EXCLUSIONS_TMUX_BIN`, an escape hatch for tests/unusual installs), and the
guard `TM_EXCLUSIONS_TMUX_CHILD` is unset (the re-exec inside the pane never
re-arms). When it launches, it returns 0 and `main` exits with the inner run's
status, so the wrapper never scans: the scan, exclusions and exit code belong to
the single inner run.

The wrapper starts a **dedicated** tmux server on a private socket path inside
this run's work directory (`tmux -S TMP_DIR/s`) with one session, so no other
server can already own that name and cleanup can only reach this run's server
(the path is measured in bytes and must stay under the 104-byte macOS
unix-socket limit; a longer `TMPDIR` keeps the normal single-pane run instead):

- **Top pane** — a generated bash re-exec wrapper (`tmux_wrapper.sh`, written
  into `TMP_DIR`) that `cd`s to the original working directory and runs the
  script again through `"$BASH"` with the original arguments minus `--tmux` (the
  explicit interpreter keeps the same Bash as the outer run). Its stdout is the
  normal progress/status view. When the run ends it records the exit status,
  then keeps the summary on screen and waits for a keypress before closing the
  session (skipped when stdin is not a TTY or `TM_EXCLUSIONS_TMUX_NO_HOLD=1`).

- **Bottom pane** — `tail -n +1 -f -- "$TM_EXCLUSIONS_TMUX_LOG"` over the run's
  debug log (`TMP_DIR/debug.log`). The inner run appends to that file as FD 5,
  so the pane shows a live trace: `log_info` lines plus one `trace_log` event
  per decision (see "Trace log" below). A regular file (not a FIFO) is
  deliberate: no reader can block the run on a full pipe, so a missing pane, or
  one closed mid-scan, only costs the log view. The split is created with `-d`,
  so the log pane never takes the keyboard: a `sudo` password typed in the
  interface stays in the top pane. If the split fails, `MSG_TMUX_NO_PANE` is
  reported and the run continues in the single top pane (no second scan).

Script path and arguments are `%q`-quoted for the same bash into the wrapper;
every other path (wrapper, log file, rc file, socket, session) travels through the
session environment of the `new-session` process only (passed with `env`, never
`export`ed into this shell), never through a shell command line, so spaces and
special characters are safe, there is no shell-injection surface, and a failed
launch cannot leave `TM_EXCLUSIONS_DEBUG_FIFO` (or the other variables) set for
the fallback run. The wrapper records the inner exit status in `TMP_DIR/tmux.rc`,
then closes the session. The client runs in the background on an explicit
read-write handle on this run's terminal (`<>/dev/ttysN`, since a background
command otherwise reads `/dev/null`): with a read-only reopen (`<`) tmux
attaches the client and then never draws, leaving a blank screen for the whole
scan, and tmux 3.8 refuses `/dev/tty` outright, so neither is used. The client's
stderr goes to `TMP_DIR/tmux_attach.err` instead of `/dev/null`, and its first
line is reported when the client fails while the run is still going. The outer
script `wait`s for the client: a signal interrupts
that `wait`, so cleanup runs immediately instead of after the user detaches
(a foreground `attach-session` defers `TERM` for its whole lifetime). A plain
detach (`Ctrl-b d`) is re-attached; losing the client while the run is still
going stops it with `MSG_TMUX_ATTACH_LOST` and exit status 1 — never a second
scan, because the fallback only exists before the inner run starts.
The dedicated tmux server enables `remain-on-exit` before creating the left
pane, so even a signal before the wrapper installs its traps leaves a readable
pane status. The supervisor retries failed reads and closes the session only
after confirming the pane died. When `tmux.rc` is empty, it publishes the
pane's exit status or converts its signal to the shell convention (128 plus
the signal number). `tmux_cleanup` stops and waits for the supervisor.

A signal delivered to the pane (Ctrl-C in the top pane) reaches both the inner
run and the wrapper: the wrapper has INT/TERM/HUP traps that close the session,
so the parent never waits for a status that can no longer be written. The status
is published once: as soon as the scan ends (so a detach at the closing prompt
returns the real status instead of making the parent re-attach and wait), or at
session close with 130/143/129 when the signal arrived before the inner run
reported. The status file itself is the guard (`[ -s tmux.rc ]`): the write goes
through a temporary file and a rename, so a signal at any point cannot leave an
empty or half-written status, and a published status is never replaced. `finish`
ignores INT/TERM/HUP with its very first statement, so the signal sent by the
parent's cleanup cannot interfere.
`tmux_cleanup` (run from `cleanup`, so also on EXIT/INT/TERM/HUP) stops the
client, sends `TERM` to each live pane's process group (each pane is its own
session leader) and waits up to two seconds for the wrapper to publish its
status and the inner run to clean up — `kill-session`/`kill-server` alone leave
the inner run *no* time to run its traps, and its own `tm_exc_work.*` directory
stayed behind when the terminal was closed mid-run. Once `tmux.rc` is published
this step is skipped: a finished pane's pid can already belong to another
process. Then it kills only this run's session and server and removes the socket
file that tmux 3.x can leave behind; the log file, wrapper and rc file go with
`TMP_DIR` when the work directory is removed.

Fallbacks happen only before the inner run starts: no usable tmux →
`MSG_TMUX_NOT_FOUND`; a failed log-file/`new-session` creation (or a socket path too long
for the platform) → `MSG_TMUX_FALLBACK`. In both cases the run continues
normally with one scan and the same exit status. Once the session exists there
is no fallback — a missing log pane (`MSG_TMUX_NO_PANE`) or a lost client
(`MSG_TMUX_ATTACH_LOST`) never re-runs the scan. Covered by
`tests/test_tmux_ui.sh` (`make test`, `make lint`) with a stub tmux (two-pane
wiring, single scan, exit-code propagation, cleanup). The stub client observes
`kill-session` on the same socket. A failed `split-window` must still run the
scan once, and a `SIGTERM` while attached must stop the client and clean up.
With Python 3 and tmux installed, the suite also exercises Ctrl-C during a scan,
detach at the closing prompt and a successful run on private tmux sockets.

### Trace log (`--trace`, debug sink)

`trace_log()` writes one line per event to the debug sink (FD 5 from
`TM_EXCLUSIONS_DEBUG_FIFO`, which `--tmux` points at `TMP_DIR/debug.log`); it
never writes to stdout, so a trace line cannot disturb the progress line of the
top pane. Each line is `[ <elapsed>s] <TOKEN> <detail>` — the tokens are the
saved-report vocabulary (`ADD`, `OK`, `SKIP`, `NEED`, `WOULD`, `REMOVE`,
`WOULD_REMOVE`, `KEEP`, `PRUNE`, `BLOCKED`, `ERROR`) plus the scan events (`SCAN` start
and end, `STAGE`, `MATCH`, `TMUTIL`). They are deliberately not
translated: the report and the debug log are machine-readable plain text.

Events are emitted where the decision is made, not when the batch is flushed:

- `process_path()` traces its final decision for each path, including a traced
  `KEEP`, `SKIP` (absent, not excluded, covered) and every `ERROR`.

- `scan_dynamic_patterns()` traces the scan start (root, pattern count, prune
  zone count), each discovered match (`MATCH`), each prune decision (`PRUNE`),
  and the end counters.

- `tm_add_exclusion()` / `tm_remove_exclusion()` trace the exact `tmutil`
  invocation (including `sudo … -p` and the simulated non-macOS case).

`--trace` adds the traversal view: `trace_scan_walk()` runs a second `find`
pass over the same root, streaming one `WALK` line per directory reached
(`-type d -print`), with the same path-based prune layers as the work scan:
layer 1 prune zones and layer 2 known static exclusions (each boundary the walk
reaches is listed once, then pruned — the trace shows where the walk stopped),
plus the paths that are always pruned — names containing a newline and
`*.photoslibrary` bundles, which `TM_EXCLUSIONS_NO_SCAN_PRUNE=1` does not
disable either. Name-based pruning (layer 3) is replayed with the same
unconditional names: a match such as `node_modules` is listed once, then
pruned, so the walk never lists its children where the work scan stopped. The extra pass is the only cost, and it
never changes the scan result, the exclusions or the exit status. A failed walk
is traced as one `WALK error` line; it never fails the run. Without any debug
sink, an explicit `--trace` writes the same lines to stderr instead of dropping
them (and a closed stderr never changes the exit status). Covered by
`tests/test_trace.sh` (`make test`, `make lint`), including a slow-`tmutil`
scenario that proves the log grows while the scan is still blocked.

Verbose runs prefix every per-path status line with a formatted disk size
(#45): `process_path()` calls `path_size_column()`, which runs one `du -sk` per
existing path, records the KiB value in `DU_SIZES`, and returns a string that
`path_suffix()` right-aligns in a fixed 8-cell column before the path. Missing
or unreadable paths (including `du` failures) display `-` and never fail the
run. A partial size (`du` exited non-zero after printing a total, recorded with
`!`) is formatted with `format_size_kb … floor`, the same truncation as the
Disk usage section and the counters (#164); the counters may still show a
different value, since they aggregate several paths. The measurement is reused
by the report, so a tree is never walked twice.
`--quiet` keeps `log_info()` silent, so no per-path line (size included) is
printed; `TM_EXCLUSIONS_SKIP_DU=1` disables the column entirely. The interactive
summary (`ui_summary()`) and the report counters gain the per-status size lines
(`MSG_REPORT_SIZE_ONDISK`, `MSG_UI_SPACE_EXCLUDED`, `MSG_REPORT_SIZE_BLOCKED`)
formatted by `format_size_kb()`; see "End-of-run banner and size per status" below.

### End-of-run banner and size per status (#44, #45)

The counters, the banner and the report show three disk-size figures, one per exclusion status: **Excluded on disk (total)** (already excluded, plus newly added in apply mode; only already excluded in `--dry-run` and `--report-only`), **New this run** (`MSG_UI_SPACE_EXCLUDED`, `MSG_UI_SPACE_SIMULATED` in `--dry-run`, `MSG_UI_SPACE_NEEDED` in `--report-only`) and **Under blocked or failed rules (upper bound)** (`MSG_REPORT_SIZE_BLOCKED`). `process_path()` journals each processed path through `excl_track_path path kind` under one of three kinds, each with its own temporary file and counters: `N` newly excluded (`EXCL_FILE`; the only kind that sets `EXCL_FIRST_PATH`, the verification tip), `A` already excluded (`ALRD_FILE`), `B` whose add was blocked by missing privileges or failed (`BLKD_FILE`). `excl_space_compute kinds` merges the journals of the listed kinds before nesting (so a child under an already counted parent counts once), and `space_figure kinds` turns the result into the display string (`SPACE_FIG`). `generate_report()` computes each figure once and hands it to both the report counters and `ui_summary()`, so they always show the same text; nothing is shown in uninstall mode or with `TM_EXCLUSIONS_SKIP_DU=1`, and the blocked line only when a kind-`B` path was met. If any of the three size journals cannot be created or written, `EXCL_FILE_FAILED` makes aggregation treat all journaled paths as unmeasured. To avoid reporting a misleading total from a potentially truncated record, each of the three figures with paths to count displays `unknown`. An empty group still has a zero total. The blocked figure is an upper bound: a blocked rule can cover children that are already excluded, and the two figures are not merged. A path whose status check failed (`MSG_CHECK_FAILED`) returns before any size is measured and is not journaled. The "Total (sum of du -sk, KiB)" line of the detailed section is unchanged: it sums every listed path whatever its status.

The next paragraph describes the journal and aggregation of the figure formerly called "space excluded"; it applies to every kind.

`generate_report()` computes the "space excluded" figure once (`excl_space_display()` → `SPACE_EXCL_DISP`) and hands it to both the report counters and the interactive banner `ui_summary()`, so they always show the same text. `process_path()` records each newly excluded path (apply, `--dry-run` and `--report-only`) through `excl_track_path()` as one `<normalized path><TAB><KiB, KiB! when partial, or empty>` line appended to a temporary file (`EXCL_FILE`, removed by the exit trap): the normalized path and size come from `path_size_column()` (`PATH_SIZE_NP`/`PATH_SIZE_KB`), nothing is concatenated in a shell variable (quadratic in Bash 3.2) and no `cd`, stat or cache lookup happens at that point; `du_track_path()` only normalizes each path once and appends it; `finalize_du_paths()` collapses duplicates and descendants in a single awk pass before the du summary is built. `excl_space_compute()` then aggregates in one pass without running `du`: awk builds `<ASCII-lowercased path>/<0x01><KiB>` keys, `LC_ALL=C sort` orders them (an ancestor sorts right before its descendants) and a second awk walks them with a stack of open ancestors (O(n log n); 6000 independent paths aggregate in well under a second on Bash 3.2). An entry is *measured* when its size is complete, *partial* when `du` exited non-zero but printed a size, and *unmeasured* when no size was read; a partial entry contributes its known KiB to the lower bound and also counts as one unmeasured path. Nesting only prevents double counting: a complete ancestor covers all its descendants; for a partial or unmeasured ancestor, the subtree counts once with the larger of the ancestor's own figure and the sum of its disjoint descendants' figures, so a partially readable 3M parent plus a readable 8M child shows `≥ 8.0M (partial, …)`, and `unknown` only when no figure at all was read. For duplicate folded paths, a complete figure is preferred to a partial one, then the largest figure. Ancestors are decided by path prefix with ASCII case folded (`Cache` / `cache/Child` on default case-insensitive APFS count once; a boundary is a `/`, so `foo` is not an ancestor of `foo-bar`); entries with the same folded path count once. Unreadable sizes (and names containing a newline, which the newline-delimited set cannot hold) are counted as unmeasured, partial sizes as both a known contribution and an unmeasured path: the figure becomes `≥ <total of the known, non-overlapping figures> (partial, …)` or `unknown` when no figure was read, never a false total. Labels: `MSG_UI_SPACE_EXCLUDED`, `MSG_UI_SPACE_SIMULATED` (`--dry-run`, with a "simulated" note), `MSG_UI_SPACE_NEEDED` (`--report-only`, unless `--dry-run` is also set: the simulated label is tested first); the figure is hidden in uninstall mode and with `TM_EXCLUSIONS_SKIP_DU=1`. The report file is written before the banner so the banner only advertises a file that exists. `format_size_kb()` promotes a value that would round to `1024.0` to the next unit (`1048575K` → `1.0G`). `--quiet` never prints the banner (`ui_summary()` also guards on it) and its stdout gains no line (it only benefits from the `format_size_kb` boundary fix): the new-this-run and blocked lines are stripped from the quiet stdout report and kept in the report file (the excluded-on-disk line stays). A `du` that exits non-zero but printed a size (unreadable children) is recorded with a `!` marker (`du_size_kb path mark`); per-path columns, the disk-usage section and the space figures all reuse that same recorded figure (#55, #147), the space figures as a lower bound. `DU_SIZES` lines split at the last tab, so tabs in paths are safe; names with a newline skip `du` (`-`) and count as unmeasured — decided by `size_path_unsafe()` (size computation only, never called by the keep/exclusion/uninstall guards; `normalize_path()` is untouched): raw name with a newline, or — when a symlink or `..` is in the path — a physical resolution (`cd -P && pwd -P` with an `x` sentinel) containing one — or failing: a link/`..` path whose resolution fails is unmeasured, never measured through the raw path — e.g. an alias to `small<LF>`, which `$(...)` would otherwise collapse onto the neighbouring `small`. Ordinary paths are decided with builtins only (no subshell, no `cd`); there is no memo — `process_path` decides once per processed path into `SIZE_UNSAFE_NOW`, so an alias redirected between two rules is re-decided. The excluded-paths list reuses the normalized path and size `path_size_column` already computed (no second normalization, no extra lookup), so the dry-run cost in `cd -P` resolutions equals master's. `format_size_kb value floor` truncates for the `≥` lower bound. In `--dry-run` no mutation (`addexclusion`/`removeexclusion`) is issued, but the read-only status lookup (`isexcluded`) still runs. The verification tip is a real, `printf %q`-quoted path (`EXCL_FIRST_PATH`, else `TIP_PATH`).

Known limits of the space figure (#44), deliberately not hardened — it is a display value only: no exclusion, protection (`keep`) or uninstall decision reads it (it is computed in `generate_report()` and only printed in the banner and the report):

- It is the sum of the sizes of the *tracked paths*, minus overlap by path prefix (ASCII case folded). It does **not** detect aliases or hard links between different paths: a link to a file and its target are two measurements (`du -sk` measures the link itself), and two hard links to one file listed as separate paths are summed twice. Non-ASCII case differences (é/É) are not folded, and the case folding assumes the default macOS volumes (case-insensitive): on a case-sensitive volume, two rules targeting two paths that differ only by case are counted as one (undercount).
- In apply mode, a path that inherits an exclusion already set on its parent is not *newly excluded*, so the order of application can change the displayed lower bound.
- It assumes a stable tree while the run lasts: moving, re-linking or redirecting directories or symbolic links between two rules can distort it (double counting or omission). A link retargeted during `addexclusion` keeps the size of its previous target, and a path deleted after being measured stays counted.
- A path whose name contains a newline, or the byte 0x01 (the sort/awk field separator), is not supported by the aggregation: it is counted as unmeasured (no crash, cautious result).
- `normalize_path()` is unchanged from before #44: if `pwd -P` succeeds but plain `pwd` fails inside it (a simulated failure), the size code measures the raw link and may report `0K` as measured.

## Report Generation

After processing all paths, a human-readable report is saved; stdout receives a compact summary by default or the full plain report with `--verbose` / `--quiet`. The default file is `~/.config/tm_exclusions/last_report.txt`. The report includes:

- Hostname, user, program version, timestamp, and mode
- Counts: checked, newly excluded, already excluded, skipped, errors
- **Inventory** (opt-in, #152: `--inventory` or `setting|inventory|true`; without it nothing is collected and the report has a one-line notice under the same heading): `/Applications` item count, installed `.app` bundles of `/Applications` and `~/Applications` (up to two levels deep, symbolic links followed, bundles not descended into; NUL-separated) with their `du -sh -H` size from one grouped `du` pass (`list_app_bundles()`, `build_apps_inventory()`; none found → localized notice), installed Homebrew casks and CLI formulae **listed by name** in blocks wrapped to the terminal width (report standard 80 otherwise, no trailing commas) when `brew` exists — a friendly notice is shown when it does not — plus PATH directory stats and a **CLI tools survey** of the PATH directories (`list_path_dirs()`, `list_dir_executables()`, `build_path_tools_inventory()`): standard system directories (`TM_EXCLUSIONS_SYSTEM_PATHS`, default `/bin:/sbin:/usr/bin:/usr/sbin`) are summarised by binary count, every other directory lists its executable names in wrapped blocks; empty/relative/missing/duplicate entries are ignored and each directory is read in one shell-glob pass (symbolic-link tools counted). The survey is also skipped by `--quiet`. **`TM_EXCLUSIONS_SKIP_INVENTORY=1`** still skips the block even when it is requested (`brew list` and `du` over apps can be slow).
- **Disk usage**: `du -sk` per path touched in the run (existing paths only), formatted for display, and an approximate total in KiB. Sizes are measured once per path while it is processed (`path_size_column()` → `DU_SIZES`) and looked up again here (`du_size_lookup()`), so the report does not re-walk trees; only an unrecorded path falls back to a fresh `du`. `du_track_path()` removes nested entries when a parent is present, regardless of insertion order. Hard links and APFS clones can still affect estimates. `du_size_kb()` captures `du` independently of any pipeline so a non-zero exit from unreadable children (e.g. `/private/var/folders`) cannot trip `set -euo pipefail`. The counters block carries the per-status sizes described under "End-of-run banner and size per status" (#45); the KiB total above sums every listed path whatever its status.
- Per-path detail lines with source file/line, rule target and reason (including expanded path globs), or discovery origin
- A compact summary grouped by rule context, plus separate counts for missing paths and paths blocked by unavailable privileges

The report holds no `tmutil` listing: `tmutil` has no verb that lists exclusions (only `addexclusion`, `removeexclusion` and `isexcluded`), so the tool only ever calls those three. Missing configured paths are counted and retained in the
saved detail list with their rule context; default stdout only shows their count.

**Report history.** Before the primary report is written, `archive_previous_report()` renames an existing regular file to `report_YYYYMMDD.txt` in the same directory (`YYYYMMDD` = the previous file's modification date; `_2`, `_3`… is appended when that name is taken, so an archive is never overwritten). The previous report is first renamed (atomically) to a private `.report_archiving.*` name, so of several runs aimed at the same report only one archives it; the archive name is then claimed with `ln`, which never replaces an existing name (including a dangling symbolic link), so concurrent runs cannot share one archive; `mv -n` is the fallback on filesystems without hard links. A rename failure is recorded as a warning and the new report is still written. Non-regular destinations (`/dev/null`, a FIFO), a destination that is a symbolic link (the new report is written through it) and the Desktop copy are never archived. The previous report is set to `0600` before the rename, so an older world-readable report does not stay readable in an archive. Known limit: two runs aimed at the same report where one of them also fails to write can still lose the previous report (the failing run restores it while the other, which found nothing to archive, overwrites it); a report file is not locked, and the restore after a failed write checks that the destination is empty just before moving the archive back, so a report published by another run in that instant can be overwritten. The archive step runs before the report text is assembled, so a failure counts in the saved report's `Errors:` line.

**Report path overrides** (precedence: CLI > environment > config `setting` > built-in default)

| Source | Effect |
|--------|--------|
| `setting\|report_path\|<file>` in config | Persistent primary report **file** path (`~` / `$HOME` expanded). Chosen over `report_dir` because `TM_EXCLUSIONS_REPORT` is already a file path, not a directory. |
| `TM_EXCLUSIONS_REPORT` | Absolute or relative path for the saved report file; overrides `setting\|report_path` |
| `setting\|desktop_report\|true` | Persistent opt-in for the Desktop copy at `~/Desktop/tm-exclusions_last_report.txt` |
| `--desktop-report` | CLI flag: always enables the Desktop copy (no `--no-desktop-report`) |
| `--inventory` / `setting\|inventory\|true` | Include the informational inventory in the report (off by default; the flag always enables it, `TM_EXCLUSIONS_SKIP_INVENTORY=1` still wins) |
| `--export-brewfile <file>` | Standalone `brew bundle dump` to an explicit path (opt-in; nothing is written unless the flag is given) |
| `--export-fixed-paths <file>` | Standalone export of commented path rules to a new private template |
| `TM_EXCLUSIONS_REPORT_DESKTOP` | When **set**, overrides config: `1` enables the Desktop copy, any other value (including `0`) disables it |
| `TM_EXCLUSIONS_DEBUG_FIFO` | If set to a path, append the same `log_info` lines to **FD 5**. For a **named FIFO**, the script opens **read+write** (`exec 5<>`) so `open` does not block waiting for another process; regular files use append-only open. |

**Report file mode** (#149): `write_private_report()` writes the primary report and the Desktop copy. An existing regular file (symbolic links followed) gets `chmod 600` before it is truncated, so a failed `chmod` leaves the previous report untouched; a missing file is created under `umask 077`. The content is written only after that, so the report text is never in a file with wider permissions. An existing non-regular target (`/dev/null`, a FIFO) is written as before, without `chmod`. A failure at any step records `MSG_ERROR_REPORT_WRITE` like any other write failure. A read-only file the user owns (for example `0444`) is made writable by this `chmod` and rewritten: the report path belongs to the tool, so a read-only bit does not protect an old report. A file the user can write but does not own cannot be `chmod`ed and is reported as a write failure. Accepted residual risk: the write is in place (same inode), so a process that opened the old `0644` file before the run can still read the new content.

**Desktop report policy**: the Desktop copy is **off by default**. Enabling it on every run would clutter the user's Desktop during unattended cron/launchd executions. Opt in with `--desktop-report`, `TM_EXCLUSIONS_REPORT_DESKTOP=1`, or `setting|desktop_report|true` in `custom.conf`.

## First-run custom config

Before normal runs (default apply, `--dry-run`, `--report-only`, `--uninstall`) and before `--add` / `--list` / `--edit`, the tool ensures `~/.config/tm_exclusions/` exists and creates **`custom.conf`** from the same template as `--init` if the file is missing. This matches legacy “auto init” behavior.

When editing the config via `--edit`, `$EDITOR` (default: `vi`) is parsed into an argument array without `eval`, properly supporting multi-word commands (e.g. `code --wait`, `subl -w`, `nano -B`).

## Discovered extra paths (`collect_post_scan_paths`)

Immediately after **`load_config()`** (and before static paths / dynamic scan), the tool builds **`EXTRA_PATHS`**:

- **`brew --cache`** when `brew` is on `PATH` and the cache directory exists
- Large disk images under **`$HOME`** in one `find` pass (covers `~/Library` too): files matching `.vmdk`, `.qcow2`, `.raw`, `.img`, `.iso`, `.ova` over **512 MiB** (`find -size +512M`); **VM bundle directories** `.sparsebundle`, `.utm`, `.vmwarevm`, `.parallels`, `.pvm` (`-type d`, any size, contents pruned so multi-part disks inside are not size-gated or double counted; a `keep` inside a bundle protects the whole bundle and its disks are not excluded individually); and **`.vbox` files** (the file itself; its folder instead when named after it, as in VirtualBox’s `<name>/<name>.vbox` layout, because the disks live there — never `$HOME`). Before the 50-result cap, exact duplicates and candidates under another candidate are dropped (sorted list, one pass; kept when the ancestor is protected by `keep`, and in `--uninstall`, where an older version may have excluded only the disk: no reduction, no pruning of UTM/VMware/Parallels bundles and a cap of 200 instead of 50 there) iCloud “Mobile Documents” and `Library/CloudStorage` trees are pruned so nothing is downloaded

Image discovery records rejected newline-containing candidate paths in a temporary file, shell-quoted on one line each. The parent shell adds these errors to the report and exit status before processing the remaining candidates.

Paths are **deduplicated** before `apply_extra_paths()` runs (after the pattern scan), which applies them like extra static rules.

## Uninstall Behavior

`--uninstall` reverses applied exclusions:

- Iterates through the same static paths and dynamic patterns
- For each, calls `tmutil removeexclusion` instead of `addexclusion`
- Respects `--dry-run` and `--force`
- `--force` removes exclusions even if the path no longer exists

Uninstall is idempotent: removing a non-excluded path is a no-op.

## Brewfile export (`--export-brewfile <file>`, #220)

A standalone `brew bundle dump` to an explicitly chosen path, for rebuilding
the Homebrew install on a new Mac (formulae, casks and taps). It dispatches
in `main()` before config commands, `tmux_launch()` /
`check_environment()`: no config is created or loaded, no path is scanned,
no `tmutil` call runs, no sudo is used, and no report is written. Combining it
with a run mode, a config command, `--inventory` or `--tmux` exits 1
(`MSG_ERROR_EXPORT_CONFLICT`). Standard modes and `--inventory` never write
a Brewfile.

`cmd_export_brewfile()` fails with a localized diagnostic (exit 1) when
`brew` is missing, the dump fails, or the destination is unwritable. The dump
goes to a `mktemp` file beside the destination
(`<file>.tmp.XXXXXX`, tracked for cleanup on exit) and `mv -f`
replaces the destination only after a successful dump, so a failed refresh
keeps the previous export and no stray temp file remains. The manifest
describes packages and taps only; Homebrew configuration and service data
need their own backups, and the destination must be a path Time Machine
includes for the manifest to survive a restore. Homebrew auto-updates and
analytics are disabled for the dump.

## Language Detection / Override

1. Use the last language specified with `--lang <en|fr>` or `--lang=<en|fr>`. The pre-scan skips the three literal `--add` operands and the path operand for standalone exports, and accepts a language flag after them.
2. Otherwise, check locale env vars (`LC_ALL`, `LC_MESSAGES`, `LC_CTYPE`, then `LANG`).
3. Default to English.

Supported languages: English (`en`), French (`fr`). Unsupported `--lang` values
are not used to build `locales/<code>.sh` paths; i18n falls back to English so
`parse_args` can report `MSG_ERROR_INVALID_LANG` instead of a missing-file error.

i18n strings live in external files `locales/en.sh` and `locales/fr.sh`; the
matching `declare_i18n_<lang>` function is called after the file is sourced
(`load_i18n`). The `locales/` directory is located by `resolve_locales_dir()` —
via the `TM_EXCLUSIONS_LOCALES_DIR` env var (non-root), the source-checkout or
installed layouts relative to the script, or absolute Homebrew/system share
roots. Language detection runs before argument parsing to ensure error messages
are localized.

## Testing Strategy

Tests are shell-based smoke tests in `tests/smoke.bats-like.sh` using helpers from `tests/test_helpers.sh`.

Tests validate:

- CLI flags and exit codes
- Help and version output
- Dry-run and report-only modes
- Invalid argument handling
- Config init, add, list commands
- Uninstall dry-run
- Language selection
- `tests/test_audit.sh`, `tests/test_status_path.sh` and `tests/test_clean_stale.sh`: stubbed `tmutil`, `mdfind`, `plutil` and `sudo` (call logs prove no mutation and no sudo outside the confirmed cleanup)
- Config parsing with custom entries

Smoke and safety tests inject fake `tmutil`, `brew` and `sudo` commands and use temporary HOME directories. `tests/test_safety.sh` exercises keep conflicts, mutation/status/scan failures, image opt-in/capping, provenance and nested disk totals without modifying host exclusions.

The Makefile and test helpers put a per-user `bash` shim first on `PATH`.
`scripts/test-shim.sh` verifies that the shim directory belongs to the current
user, has mode 700 and is a real directory. It stages a new `bash` symlink in a
unique subdirectory and renames it over the shared link in one operation.
Concurrent test runs can keep executing the old link until the replacement is visible.

## Future Work (v2)

Possible follow-ups:

- **Watch mode**: detect new regenerable directories and re-apply
- **Heavier inventory** (recursive scans, tool versions) — intentionally capped today for speed; the PATH survey lists top-level executables only

The current architecture (config-driven, function-based) supports these additions without major restructuring.

## Default rule catalog

`config/default.conf` contains 100+ active rules organized under `#@` category labels.
Mixed roots and generic `build`/`dist` patterns ship commented out as opt-in examples.
The active catalog keeps focused caches and dependencies. Docker state, `/opt/homebrew`,
Pulumi state, Xcode Archives, CoreSimulator Devices, IDE workspaceStorage, agent
sessions/worktrees and locally created Ollama models are not assumed regenerable.
Copy a commented rule to `custom.conf` to explicitly enable it.

### Protection and upgrades

`CONF_KEEPS` contains normalized literal paths. `keep_blocks()` compares candidates
in both directions (ancestor/descendant), resolving dot components and existing directory
symlinks. When the literal paths differ, the keep check also compares filesystem
identity (`-ef`) against ancestors in both directions. Existing aliases therefore
follow the volume’s own case and Unicode semantics. An absent leaf still has
existing ancestors to compare. Protected static parents do not seed dynamic prefix suppression, allowing
unprotected sibling matches to be processed. `check_keeps()` reports already-excluded
existing targets (including inherited exclusions) as errors. It never removes them.
Missing keep targets are protected from future exclusions but cannot be checked with tmutil.
Malformed protection rules abort before exclusion processing.

The retired-parent migration covers user CoreSimulator, `~/.gradle`,
`~/.cache/huggingface`, Claude's `vm_bundles` directory and JetBrains `Toolbox/plugins`. The static pass then
processes the selected children. Other disabled catalog rules and old image
exclusions require manual review because their ownership is unknown.
Users must audit and remove those existing exclusions explicitly. `keep` cannot force
Time Machine to include a child of an excluded parent.

### Category sections

`parse_config_file()` treats a `#@<Name>` line as a category marker (`parse_category_marker()`
trims it and neutralizes control characters and `|`); the rules that follow carry that
category in `CONF_RULES` (`type|target|category|context`). Each config file starts in
the default category, which is stored as the empty string and rendered with
`MSG_CATEGORY_DEFAULT`, so default and custom rules never inherit a section from another
file and `custom.conf` may define its own `#@MyCategory` sections. `set_rule_context()` sets
`RULE_CATEGORY` next to `RULE_CONTEXT`, and every site that clears one clears the other.
`add_report_line()` records each detail line twice: once in `REPORT_LINES` (unchanged) and
once in `REPORT_GROUPED` as `<category>\t<line>`; `group_report_details()` prints the
saved report's `Details:` block under `── Category ──` subheadings, categories in order of
first appearance and lines in processing order. Dynamic matches take the category of the
`pattern` rule that found them, so one scan can touch several categories; the ordering
of the scan itself (global path sort) is unchanged, only the output is grouped. Discovered
paths and retired exclusions use the default category. Prune decisions always use the
localized **Prune zones** category, independent of the source section or pattern category.

### Rule provenance and failures

`CONF_RULES` preserves expanded path/prune targets or pattern/pattern-if/keep targets with config file,
line, original rule and reason. `set_rule_context()` selects the first matching rule's
provenance before processing. Identical duplicate rules therefore use the first source.
The report adds this context to action lines; discovered paths use a discovery label.

`record_error()` increments `TOTAL_ERRORS` and appends a diagnostic. `record_blocked()` increments
`TOTAL_BLOCKED` only (not `TOTAL_ERRORS`), so the report counts privilege-blocked paths apart from
errors. Both discovery walks prune Photos libraries before descent. Each failed traversal
retains partial results and reports one error with the first diagnostic from `find`. The final exit status is
1 when errors or blocked paths were recorded (`TOTAL_ERRORS + TOTAL_BLOCKED`), including add/remove/status failures, required privileges,
keep conflicts, invalid keep rules and report persistence errors. A report-write error
is printed to stderr (and full results to stdout in terminal mode); an unwritable report
cannot contain its own persistence failure. Optional inventory remains informational.

`setting|scan_images|true` enables the otherwise disabled image scan. At most 50
candidates are processed; additional images produce a `LIMIT` line. The traversal is
for dynamic rules is a single traversal since
[#50](https://github.com/qveys/tm-exclusions/issues/50) (one consolidated `find`
with all patterns OR-ed together); the image scan above remains its own pass.

### Cloud-sync prunes

Pruning `$HOME/Dropbox`, `$HOME/Google Drive`, `$HOME/OneDrive` is **not** part of the default config — those directories typically contain non-regenerable user data, and pruning them at scan time risks masking caches/build artifacts that should be excluded. An opt-in mechanism is available via `TM_EXCLUSIONS_EXTRA_CONF` (see [#17](https://github.com/qveys/tm-exclusions/issues/17)); point it at a copy of the example file to activate cloud-sync prunes.

The example file (`extra-prunes.example.conf`) ships in three locations depending on installation method:

| Installation | Location |
|---|---|
| Source checkout | `config/extra-prunes.example.conf` (repo root) |
| `make install` | `${SHARE_DIR}/extra-prunes.example.conf` (`SHARE_DIR` follows `PREFIX`: Homebrew share if writable, else `/usr/local/share/tm-exclusions/`) |
| `brew install tm-exclusions` | `$(brew --prefix)/share/tm-exclusions/extra-prunes.example.conf` |

The `TM_EXCLUSIONS_EXTRA_CONF` loader requires the value to be **both a regular file (`-f`) and readable (`-r`)**. A directory path, a missing path, or an unreadable path all trigger a stderr warning and continue; no silent no-op occurs.

### Catalog invariants

The smoke test suite (`tests/smoke.bats-like.sh`) guards these catalog invariants:

- ≥ 100 active rules (path/pattern/prune lines).
- The number of distinct `#@` category labels equals `EXPECTED_CATEGORY_COUNT` in the smoke test (a single constant that `scripts/add-category.sh` bumps).
- Three section banners present (`# ── STATIC EXCLUSIONS (path) ──`, `# ── DYNAMIC SCAN PATTERNS (pattern) ──`, `# ── SCAN PRUNE ZONES (prune) ──`); the smoke test matches them by prefix.
- No rule uses the `~/` home prefix (must be `$HOME/`).
- Every rule sits under a `#@` marker.
- HOME CoreSimulator is split into `Caches` / `Temp` / `Volumes` (Devices is opt-in) (no parent-tree rule); `/Library/Developer/CoreSimulator` stays whole-tree.

Adjusting the taxonomy therefore forces a coordinated update of the docs and the test thresholds.
