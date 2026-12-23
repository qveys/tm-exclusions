#!/usr/bin/env bash
# tm_exclusions.sh — macOS Time Machine exclusion manager for developer machines
# Automatically excludes regenerable content from backups.
#
# Compatible with Bash 3.2+ (stock macOS).
# Requires: tmutil (macOS built-in)
#
# Note: Some exclusions applied via `tmutil addexclusion` may not appear
# in System Settings > Time Machine UI, even though they are active.
# Use `tmutil isexcluded <path>` to verify.

set -euo pipefail

# Bash 5.2+ turns an unquoted "&" in the replacement of ${var//pat/repl} into the
# matched text (patsub_replacement, on by default). The config loader expands
# $HOME with that syntax, so a HOME such as /Users/R&D would be spliced with the
# "$HOME" token itself. Bash < 5.2 has no such option: the error is ignored.
shopt -u patsub_replacement 2>/dev/null || true

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
readonly VERSION="1.4.2"
readonly PROGRAM_NAME="tm-exclusions"
readonly CUSTOM_CONF="${HOME}/.config/tm_exclusions/custom.conf"
readonly REPORT_FILE="${HOME}/.config/tm_exclusions/last_report.txt"
readonly CUSTOM_CONF_DIR="${HOME}/.config/tm_exclusions"
# Image discovery caps: what apply adds, and what --uninstall (removal only) walks.
readonly IMAGE_CAP_APPLY=50 IMAGE_CAP_UNINSTALL=200

# ---------------------------------------------------------------------------
# Global state
# ---------------------------------------------------------------------------
MODE="apply"          # apply | dry-run | report-only | uninstall
QUIET=0
VERBOSE=0
BATCH_EVENTS=""
FORCE=0
LANG_OVERRIDE=""
CURRENT_LANG="en"
DRY_RUN=0
CONFIG_CMD=""         # add | list | edit | init | audit | status | clean-stale
CONFIG_ADD_TYPE=""
CONFIG_ADD_PATH=""
CONFIG_ADD_REASON=""
# --status <path> [--children] (#224) and --clean-stale <root> (#232) operands.
STATUS_PATH=""
STATUS_CHILDREN=0
CLEAN_ROOT=""
DESKTOP_REPORT=0
# --inventory: include the installed apps / Homebrew / PATH inventory in the
# report (#152). Off by default: it is informational only and slow (du, brew).
INVENTORY=0
# --export-brewfile <file>: standalone `brew bundle dump` to an explicit path
# (#220). Empty means no export; standard modes never write a Brewfile.
EXPORT_BREWFILE=""
EXPORT_FIXED_PATHS=""
EXPORT_CONFIG_CONFLICT=""
INSPECTION_CONFIG_CONFLICT=0
EXPORT_BREWFILE_TMP=""

# Counters for report
TOTAL_CHECKED=0
TOTAL_EXCLUDED=0
TOTAL_ALREADY=0
TOTAL_SKIPPED=0
TOTAL_PRUNED=0
TOTAL_ERRORS=0
TOTAL_REMOVED=0
TOTAL_BLOCKED=0
TOTAL_NOT_FOUND=0

# Arrays (Bash 3.2 compatible — indexed arrays)
# We store paths/patterns/prunes as newline-delimited strings
CONF_PATHS=""
CONF_PATTERNS=""
CONF_PRUNES=""
CONF_KEEPS=""
CONF_RULES=""
CONF_PRUNE_RULES=""
RULE_CONTEXT=""
# Category (#@<Name> section marker) of the rule being parsed or processed; empty
# means the default category (rules before any marker, or `#@` with no name).
RULE_CATEGORY=""
CONF_SCAN_IMAGES=0
# Report destination preferences from setting|key|value (last file wins)
CONF_REPORT_PATH=""
CONF_DESKTOP_REPORT=0
# setting|inventory|true: same as --inventory (last file wins)
CONF_INVENTORY=0
REPORT_LINES=""
# Same detail lines as REPORT_LINES, as "<category>\t<line>" records for grouping.
REPORT_GROUPED=""
RULE_SUMMARY="" # Rule context events, counted once at report generation.
# Paths discovered after config (brew cache, large VM images); newline-separated
EXTRA_PATHS=""
# Normalized existing paths; deduplicated once for the optional du summary
DU_PATHS=""
SUDO_KEEPALIVE_PID=""
# 1 when stdin was a terminal at startup (set once in main). process_path runs
# in loops fed by heredocs, where `[[ -t 0 ]]` is always false.
INTERACTIVE_TTY=0
# 1 after a sudo prompt failed: later paths are blocked without a new prompt.
SUDO_PROMPT_FAILED=0
# 1 once sudoers refused tmutil for this user: sudo is never retried (even when
# `sudo -n true` still passes).
SUDO_POLICY_DENIED=0
# sudo's message after a privileged removal failed (set by tm_remove_exclusion,
# shown in the error line of process_path).
REMOVE_STDERR=""
# 1 when the last `sudo -v` was refused by sudoers (read once by sudo_refresh_failed).
SUDO_REFRESH_REFUSED=0
# How privileged tmutil calls are authorized: sudo | admin-dialog | none.
# Resolved once in main by priv_route.
PRIV_ROUTE=sudo
# admin-dialog queue: privileged changes wait here (parallel arrays, one entry
# per change) and run in a single macOS authorization window by
# admin_dialog_flush. ADMIN_Q_COUNT guards every expansion (Bash 3.2 + set -u).
ADMIN_Q_COUNT=0
# 1 when the last admin_queue_push found its (op, target) already queued.
ADMIN_Q_DUP=0
ADMIN_Q_OP=()
ADMIN_Q_TARGET=()
ADMIN_Q_PATH=()
ADMIN_Q_SIZE=()
ADMIN_Q_NP=()
ADMIN_Q_KB=()
ADMIN_Q_UNSAFE=()
ADMIN_Q_CAT=()
ADMIN_Q_CTX=()
# Temporary paths to remove on exit/signal, and the private work directory that
# holds every temporary file (see ensure_tmp_dir)
TMP_FILES=""
TMP_DIR=""
MUTATION_LOCK_DIR=""
# When 1, log_info also appends to FD 5 (opened from TM_EXCLUSIONS_DEBUG_FIFO,
# a FIFO or, in --tmux mode, the run's debug log file)
DEBUG_LOG_FD=0
# When 1, FD 5 gets the same styled lines as the terminal: only for the --tmux
# log pane (a terminal). Other debug FIFOs and files stay plain.
DEBUG_LOG_STYLED=0
# --trace: also list every directory the scan visits on the same sink, so the
# debug log (and the --tmux bottom pane) is a complete, auditable trace.
TRACE=0
# Optional two-pane tmux interface (#14), requested with --tmux. TMUX_MODE marks
# the flag; TMUX_BIN/SOCK/SESSION name the resources the wrapper creates (so
# cleanup removes only those, never an existing session); TMUX_CHILD_RC carries
# the inner run's exit status back to the wrapper.
TMUX_MODE=0
TMUX_BIN=""
TMUX_SOCK=""
TMUX_SESSION=""
TMUX_CHILD_RC=0
# PID of the attached tmux client, when one is running: cleanup stops it.
TMUX_CLIENT_PID=""
# PID of the supervisor that closes the session if the top pane dies without
# reporting (a signal before the wrapper installed its traps).
TMUX_SUP_PID=""

# ---------------------------------------------------------------------------
# i18n locale resolution
# ---------------------------------------------------------------------------
# Physical path of this script: follows a chain of file symlinks (a link in a
# bin directory to a checkout's script) with plain readlink, as macOS readlink
# has no -f; Bash 3.2-safe. Directory symlinks are resolved by cd -P.
resolve_script_path() {
    local path="${BASH_SOURCE[0]}" target source_dir hops=0
    while [[ -L "$path" && "$hops" -lt 40 ]]; do
        target="$(readlink -- "$path")" || break
        case "$target" in
            /*) path="$target" ;;
            *) path="$(dirname -- "$path")/$target" ;;
        esac
        hops=$((hops + 1))
    done
    source_dir="$(dirname -- "$path")" || return 1
    # A bare "-" is special to cd even after --.
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    source_dir="$(CDPATH='' cd -P -- "$source_dir" >/dev/null 2>&1 && pwd)" || return 1
    printf '%s/%s\n' "${source_dir%/}" "${path##*/}"
}

resolve_script_dir() {
    local script_path
    script_path="$(resolve_script_path)" || return 1
    script_path="${script_path%/*}"
    printf '%s\n' "${script_path:-/}"
}

# Finds the locales/ directory. Tries in order:
#   1. TM_EXCLUSIONS_LOCALES_DIR env var (escape hatch for tests / unusual installs;
#      ignored when running as root to avoid sourcing an untrusted path)
#   2. <script_dir>/locales/          (source-checkout layout)
#   3. <script_dir>/../share/tm-exclusions/locales/  (installed layout)
#   4. /usr/local/share, /opt/homebrew/share, /usr/share (Homebrew / system install roots)
resolve_locales_dir() {
    local script_dir candidate
    script_dir="$(resolve_script_dir)"

    # Env-var override takes precedence when set, but only for non-root runs.
    # Under `sudo -E`, allowing this variable to control a `source`d path would be
    # a privilege-escalation footgun.
    if [[ -n "${TM_EXCLUSIONS_LOCALES_DIR:-}" && "${EUID}" -ne 0 ]]; then
        echo "${TM_EXCLUSIONS_LOCALES_DIR}"
        return 0
    fi

    for candidate in \
        "${script_dir}/locales" \
        "${script_dir}/../share/tm-exclusions/locales" \
        "/usr/local/share/tm-exclusions/locales" \
        "/opt/homebrew/share/tm-exclusions/locales" \
        "/usr/share/tm-exclusions/locales"
    do
        if [[ -d "${candidate}" ]]; then
            echo "${candidate}"
            return 0
        fi
    done

    return 1
}

# Source the locale file for the given language and call its declare function.
# Exits non-zero with a clear error if the locale file cannot be found.
# lang is allowlisted (en|fr) so untrusted --lang values never become filenames.
load_i18n() {
    local lang="$1"
    local locales_dir locale_file

    case "$lang" in
        en|fr) ;;
        *) lang="en" ;;
    esac

    locales_dir="$(resolve_locales_dir)" || {
        echo "Error: locale files not found; expected locales/${lang}.sh in <script-dir>/locales or installed share dir" >&2
        exit 1
    }

    locale_file="${locales_dir}/${lang}.sh"
    if [[ ! -f "${locale_file}" ]]; then
        echo "Error: locale files not found; expected locales/${lang}.sh in ${locales_dir}" >&2
        exit 1
    fi

    # shellcheck source=/dev/null
    source "${locale_file}"

    if ! declare -F "declare_i18n_${lang}" >/dev/null 2>&1; then
        echo "Error: ${locale_file} does not define declare_i18n_${lang}()" >&2
        exit 1
    fi

    "declare_i18n_${lang}"
}

# ---------------------------------------------------------------------------
# Utility functions
# ---------------------------------------------------------------------------
# Presentation is terminal-only; reports, pipes and debug logs stay plain.
UI=0
UI_PROGRESS=0
UI_ACTIVITY_PID=""
SCAN_COLUMNS=80
UI_DONE=0
UI_TOTAL=0
UI_METER=""
UI_RESET=""
UI_CYAN=""
UI_HEADING=""
UI_GREEN=""
UI_DIM=""
# Second at which SCAN_COLUMNS was last read (see prepare_status).
UI_COLUMNS_AT=-1

# Read the width of stdout itself, including a tmux pane. Keeps the last known
# width when stdout is not a terminal.
ui_read_columns() {
    local cols
    { cols="$(stty size <&3 2>/dev/null || true)"; } 3>&1
    cols="${cols##* }"
    case "$cols" in ''|0|*[!0-9]*) return 0 ;; esac
    SCAN_COLUMNS="$cols"
}

init_ui() {
    if [[ -t 1 && "${TERM:-dumb}" != "dumb" && -z "${NO_COLOR:-}" && "${QUIET}" -eq 0 ]]; then
        UI=1
        ui_read_columns
        UI_COLUMNS_AT=$SECONDS
        UI_RESET=$'\033[0m'
        UI_CYAN=$'\033[1;36m'
        UI_HEADING=$'\033[1;35m'
        UI_GREEN=$'\033[32m'
        UI_DIM=$'\033[2m'
    fi
}

clear_progress() {
    if [[ -n "${UI_ACTIVITY_PID:-}" ]]; then
        kill "$UI_ACTIVITY_PID" 2>/dev/null || true
        wait "$UI_ACTIVITY_PID" 2>/dev/null || true
        UI_ACTIVITY_PID=""
    fi
    if [[ "${UI_PROGRESS}" -eq 1 ]]; then
        printf '\r\033[2K'
        UI_PROGRESS=0
    fi
}

ui_section() {
    UI_METER=""
    clear_progress
    if [[ "${UI}" -eq 1 ]]; then
        printf '\n%s  ━━ %s  %s%s\n\n' "$UI_HEADING" "$1" "$2" "$UI_RESET"
        if [[ "${DEBUG_LOG_FD}" -eq 1 && "${DEBUG_LOG_STYLED}" -eq 1 ]]; then
            printf '\n%s  ━━ %s  %s%s\n\n' "$UI_HEADING" "$1" "$2" "$UI_RESET" >&5 2>/dev/null || true
        fi
    else
        log_info ""
        log_info "$2"
    fi
}

# Counted stages cache their bar. Unknown totals use a moving marker.
prepare_status() {
    # The pane can change size during the run (a tmux client attaches, the
    # window is resized): read the width again, at most once per second.
    if [[ "$UI_COLUMNS_AT" != "$SECONDS" ]]; then
        UI_COLUMNS_AT=$SECONDS
        ui_read_columns
    fi
    local meter="$UI_METER"
    if [[ -z "$meter" ]]; then
        local track="...." pos=$((SECONDS % 4))
        meter="[${track:0:pos}=${track:pos+1}]"
    fi
    if [[ -n "$UI_METER" ]]; then
        STATUS_COLUMNS=$((SCAN_COLUMNS - UI_METER_WIDTH - 4))
    else
        STATUS_COLUMNS=$((SCAN_COLUMNS - ${#meter} - 4))
    fi
    STATUS_PREFIX="  $UI_CYAN$meter$UI_RESET "
}

# A pane may shrink between sizing and drawing. Disable automatic wrapping
# for this frame and restore it in the same write.
draw_status() {
    printf '\r\033[2K\033[?7l%s%s\r\033[?7h' "$STATUS_PREFIX" "${1:-}"
    UI_PROGRESS=1
}

# Reserve two cells per character so wide Unicode paths cannot wrap the status.
show_scan_path() {
    [[ "${UI}" -eq 1 ]] || return 0
    local display="$1" prefix="${2:-}" compact_prefix="${3:-}"
    prepare_status
    if (( ${#prefix} + 6 > STATUS_COLUMNS )); then prefix="$compact_prefix"; fi
    local width=$(((STATUS_COLUMNS - ${#prefix}) / 2))
    # Printable ASCII occupies one cell per character.
    local ascii='^[ -~]*$'
    if [[ "$display" =~ $ascii ]]; then width=$((STATUS_COLUMNS - 2 - ${#prefix})); fi
    if (( width <= 0 )); then
        prefix="${prefix% }"
        if (( ${#prefix} > STATUS_COLUMNS )); then prefix=""; fi
        draw_status "$UI_DIM$prefix$UI_RESET"
        return 0
    fi
    # Literal home abbreviation for display only.
    # shellcheck disable=SC2088
    case "$display" in
        "$HOME") display="~" ;;
        "$HOME/"*) display="~/${display#"$HOME/"}" ;;
    esac
    display="${display//[[:cntrl:]]/?}"
    if [[ "${#display}" -gt "$width" ]]; then
        if (( width == 1 )); then display="…"; else display="…${display: -$((width - 1))}"; fi
    fi
    draw_status "$UI_DIM$prefix$display$UI_RESET"
}

# Keep the end of $1 within $2 cells and set FIT_TAIL. A non-ASCII character
# may take two cells: each one in the kept part reserves an extra cell.
fit_tail() {
    local tail="$1" room="$2" wide excess byte_locale=0 probe="é"
    FIT_TAIL=""
    (( room > 0 )) || return 0
    # A byte-oriented locale (C) counts one UTF-8 character as several bytes.
    if (( ${#probe} > 1 )); then byte_locale=1; fi
    if (( ${#tail} > room )); then tail="${tail: -room}"; fi
    wide="${tail//[ -~]/}"
    while (( ${#tail} + ${#wide} > room )); do
        # The excess is in cells and a dropped character frees one or two:
        # drop half of it (rounded up), never more than needed.
        excess=$((${#tail} + ${#wide} - room))
        tail="${tail:$(((excess + 1) / 2))}"
        if (( byte_locale )); then
            # Never start on the middle of a UTF-8 character.
            while [[ "$tail" == [$'\x80'-$'\xbf']* ]]; do tail="${tail:1}"; done
        fi
        wide="${tail//[ -~]/}"
    done
    FIT_TAIL="$tail"
}

# Fit "<stage> <path>" in $3 cells and set ACTIVITY_TEXT. The stage stays
# whole and the path loses its start, so the folder being worked on stays
# visible.
fit_activity() {
    local stage="$1" path="$2" width="$3" text wide room
    text="$stage${path:+ $path}"
    wide="${text//[ -~]/}"
    if (( ${#text} + ${#wide} <= width )); then
        ACTIVITY_TEXT="$text"
        return 0
    fi
    if [[ -n "$path" ]]; then
        wide="${stage//[ -~]/}"
        # Room for the path tail after "<stage> …".
        room=$((width - ${#stage} - ${#wide} - 2))
        if (( room >= 8 )); then
            fit_tail "$path" "$room"
            ACTIVITY_TEXT="$stage …$FIT_TAIL"
            return 0
        fi
    fi
    # Too narrow for the stage: the end of the path (or of the stage) only.
    text="${path:-$stage}"
    wide="${text//[ -~]/}"
    if (( ${#text} + ${#wide} <= width )); then
        ACTIVITY_TEXT="$text"
        return 0
    fi
    fit_tail "$text" $((width - 1))
    ACTIVITY_TEXT="${FIT_TAIL:+…$FIT_TAIL}"
}

# Keep blocking commands in the foreground. Only the elapsed-time display runs
# in the background, and clear_progress joins it before the next output.
start_activity() {
    [[ "$UI" -eq 1 ]] || return 0
    clear_progress
    local label="$1" path="${2:-}" results="${3:-}" latest elapsed started=$SECONDS
    if [[ -n "$path" ]]; then
        # shellcheck disable=SC2088
        case "$path" in
            "$HOME") path="~" ;;
            "$HOME/"*) path="~/${path#"$HOME/"}" ;;
        esac
        path="${path//[[:cntrl:]]/?}"
    fi
    local full_label="$label${path:+ $path}"
    prepare_status
    # Leave room for the " · <elapsed>s" suffix.
    fit_activity "$label" "$path" $((STATUS_COLUMNS - 8))
    draw_status "$UI_DIM$ACTIVITY_TEXT$UI_RESET"
    (
        while sleep 1; do
            elapsed=$((SECONDS - started))
            if [[ -n "$results" && -s "$results" ]]; then
                latest="$(tail -n 1 "$results")"
                show_scan_path "$latest" "${elapsed}s · $MSG_UI_LAST_MATCH " "${elapsed}s "
                continue
            fi
            if (( SCAN_COLUMNS < 36 )); then
                show_scan_path "$full_label" "${elapsed}s " "${elapsed}s "
            else
                prepare_status
                fit_activity "$label" "$path" $((STATUS_COLUMNS - 8))
                draw_status "$UI_DIM$ACTIVITY_TEXT · ${elapsed}s$UI_RESET"
            fi
        done
    ) &
    UI_ACTIVITY_PID=$!
}

progress_start() {
    [[ "${UI}" -eq 1 ]] || return 0
    UI_DONE=0
    UI_TOTAL=$(printf '%s\n' "$1" | awk 'length($0) {n++} END {print n+0}')
    progress_draw
}

progress_draw() {
    [[ "${UI}" -eq 1 && "${UI_TOTAL}" -gt 0 ]] || return 0
    local cells=20 bar="" i
    if (( SCAN_COLUMNS < 60 )); then cells=6; fi
    if (( SCAN_COLUMNS < 36 )); then cells=3; fi
    local filled=$((UI_DONE * cells / UI_TOTAL))
    for ((i=0; i<cells; i++)); do
        if [[ "$i" -lt "$filled" ]]; then bar="${bar}━"; else bar="${bar}·"; fi
    done
    printf -v UI_METER ' %3d%%  %d/%d' "$((UI_DONE * 100 / UI_TOTAL))" "$UI_DONE" "$UI_TOTAL"
    if (( SCAN_COLUMNS < 36 )); then UI_METER=" $((UI_DONE * 100 / UI_TOTAL))%"; fi
    UI_METER_WIDTH=$((cells + ${#UI_METER}))
    UI_METER="$bar$UI_METER"
    if [[ "$#" -gt 0 ]]; then show_scan_path "$1"; else prepare_status; draw_status; fi
    if [[ "${UI_DONE}" -eq "${UI_TOTAL}" ]]; then
        printf '\n'
        UI_METER=""
        UI_PROGRESS=0
    fi
}

progress_step() {
    [[ "${UI}" -eq 1 ]] || return 0
    UI_DONE=$((UI_DONE + 1))
    progress_draw
}

# End-of-run banner for interactive runs (#44). Arguments, all computed once by
# generate_report so the banner and the saved report show the same figures:
#   $1 label of the excluded counter     $2 size excluded on disk ("" = hide)
#   $3 label of the new-space line       $4 new-space value ("" = hide)
#   $5 report file path ("" = hide)     $6 path for the verification tip ("" = example)
#   $7 size under blocked or failed rules ("" = hide)
# --quiet never shows it. Nothing here runs du: every size was measured once
# while its path was processed.
ui_summary() {
    [[ "${QUIET}" -eq 0 ]] || return 0
    ui_section "📊" "${MSG_UI_SUMMARY}"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        printf '  %s%s %s%s\n' "$UI_CYAN" "$MSG_DRY_RUN_PREFIX" "$MSG_UI_SIMULATED_NOTE" "$UI_RESET"
    fi
    printf '  %s %s\n' "$MSG_REPORT_CHECKED" "$TOTAL_CHECKED"
    printf '  %s%s %s%s\n' "$UI_GREEN" "$1" "$TOTAL_EXCLUDED" "$UI_RESET"
    printf '  %s %s\n' "$MSG_REPORT_ALREADY" "$TOTAL_ALREADY"
    printf '\n  %s%s %s%s\n' "$UI_DIM" "$MSG_REPORT_SKIPPED" "$TOTAL_SKIPPED" "$UI_RESET"
    printf '  %s %s\n' "$MSG_REPORT_PRUNED" "$TOTAL_PRUNED"
    printf '  %s %s\n' "$MSG_REPORT_NOT_FOUND" "$TOTAL_NOT_FOUND"
    printf '  %s %s\n' "$MSG_REPORT_ERRORS" "$TOTAL_ERRORS"
    printf '  %s %s\n' "$MSG_REPORT_BLOCKED" "$TOTAL_BLOCKED"
    # Disk size per exclusion status (#45): excluded on disk, new in this run,
    # under blocked or failed rules. Computed once by generate_report from the
    # sizes journaled while each path was processed and passed in — never
    # recomputed here — so the summary always matches the report.
    if [[ -n "${2:-}" ]]; then
        printf '\n  %s %s\n' "$MSG_REPORT_SIZE_ONDISK" "$2"
    fi
    if [[ -n "${4:-}" ]]; then
        printf '  %s%s %s%s\n' "$UI_GREEN" "$3" "$4" "$UI_RESET"
    fi
    if [[ -n "${7:-}" ]]; then
        printf '  %s %s\n' "$MSG_REPORT_SIZE_BLOCKED" "$7"
    fi
    if [[ "${MODE}" = "uninstall" ]]; then
        printf '  %s %s\n' "$MSG_REPORT_REMOVED" "$TOTAL_REMOVED"
    fi
    if [[ -n "${5:-}" ]]; then
        printf '\n  %s📄 %s %s%s\n' "$UI_CYAN" "$MSG_REPORT_SAVED" "$5" "$UI_RESET"
    fi
    # Copy-pasteable command: a real path, shell-quoted (printf %q, Bash 3.2),
    # or a placeholder-free example when no path was processed. Paths are
    # absolute, so a leading "-" can never be read as an option.
    local tip_arg
    if [[ -n "${6:-}" ]]; then
        tip_arg="$(printf '%q' "$6")"
    else
        tip_arg="\"${MSG_UI_VERIFY_EXAMPLE}\""
    fi
    printf '  %s💡 %s tmutil isexcluded %s%s\n' "$UI_DIM" "$MSG_UI_VERIFY_TIP" "$tip_arg" "$UI_RESET"
}

log_info() {
    if [[ "${QUIET}" -eq 0 ]]; then
        clear_progress
        if [[ "${UI}" -eq 1 && -n "$*" ]]; then
            local color="$UI_DIM" icon="•"
            case "$*" in
                *"${MSG_DRY_RUN_PREFIX}"*) color="$UI_CYAN"; icon="🧪" ;;
                *"${MSG_APPLYING}"*|*"${MSG_ALREADY}"*) color="$UI_GREEN"; icon="✓" ;;
                *"${MSG_REMOVING}"*) color="$UI_CYAN"; icon="↩" ;;
                *"${MSG_REPORT_SAVED}"*|*"${MSG_REPORT_DESKTOP_COPY}"*|*"${MSG_REPORT_ARCHIVED}"*) color="$UI_CYAN"; icon="📄" ;;
            esac
            printf '  %s%s %s%s\n\n' "$color" "$icon" "$*" "$UI_RESET"
            # The --tmux log pane mirrors the top pane's spacing and colours.
            if [[ "${DEBUG_LOG_FD}" -eq 1 && "${DEBUG_LOG_STYLED}" -eq 1 ]]; then
                printf '  %s%s %s%s\n\n' "$color" "$icon" "$*" "$UI_RESET" >&5 2>/dev/null || true
                return 0
            fi
        else
            printf '%s\n' "$*"
        fi
        if [[ "${DEBUG_LOG_FD}" -eq 1 ]]; then
            echo "$@" >&5 2>/dev/null || true
        fi
    fi
}

# Real-time trace for the debug sink (FD 5, the --tmux bottom pane). Unlike
# log_info it never writes to stdout, so a trace line cannot disturb the
# progress line. Each line is "[ <elapsed>s] <TOKEN> <detail>"; the tokens are
# the saved report vocabulary (ADD, SKIP, OK, NEED, WOULD, WOULD_REMOVE,
# REMOVE, KEEP, BLOCKED, ERROR) plus the scan events (SCAN, STAGE, MATCH,
# PRUNE, WALK, TMUTIL). Plain text, never translated — the report and the
# debug log are machine-readable. Exception: the --tmux log pane
# (DEBUG_LOG_STYLED=1) adds ANSI colour codes around the timestamp and token.
# Without a debug sink, only --trace writes to stderr.
trace_log() {
    local elapsed="$SECONDS"
    if [[ "${DEBUG_LOG_FD}" -eq 1 && "${DEBUG_LOG_STYLED}" -eq 1 ]]; then
        printf '%s[%4ss]%s %s\n' "$UI_DIM" "$elapsed" "$UI_RESET" "$*" >&5 2>/dev/null || true
    elif [[ "${DEBUG_LOG_FD}" -eq 1 ]]; then
        printf '[%4ss] %s\n' "$elapsed" "$*" >&5 2>/dev/null || true
    elif [[ "${TRACE}" -eq 1 ]]; then
        printf '[%4ss] %s\n' "$elapsed" "$*" >&2 || true
    fi
}

# One aligned trace event: "<TOKEN>  <detail>" (token padded to 7 columns).
# In the --tmux log pane only, every token gets its own colour (256-colour
# palette), so each event type is told apart at a glance. The colours are
# mid-luminance: at least 3:1 contrast on both a black and a white pane.
# Debug files and FIFOs keep the plain vocabulary.
trace_event() {
    local token="$1" color=""
    shift
    if [[ "${DEBUG_LOG_FD}" -eq 1 && "${DEBUG_LOG_STYLED}" -eq 1 ]]; then
        case "$token" in
            ADD) color=$'\033[38;5;28m' ;;
            OK) color=$'\033[38;5;64m' ;;
            WOULD) color=$'\033[38;5;31m' ;;
            WOULD_REMOVE) color=$'\033[38;5;30m' ;;
            NEED) color=$'\033[38;5;32m' ;;
            REMOVE) color=$'\033[38;5;166m' ;;
            MATCH) color=$'\033[38;5;98m' ;;
            BLOCKED) color=$'\033[38;5;136m' ;;
            ERROR) color=$'\033[1;38;5;160m' ;;
            SCAN) color=$'\033[1;38;5;163m' ;;
            STAGE) color=$'\033[38;5;168m' ;;
            TMUTIL) color=$'\033[38;5;26m' ;;
            SKIP) color=$'\033[38;5;137m' ;;
            KEEP) color=$'\033[38;5;133m' ;;
            PRUNE) color=$'\033[38;5;61m' ;;
            WALK) color=$'\033[38;5;66m' ;;
            *) color=$'\033[38;5;102m' ;;
        esac
    fi
    if [[ -n "$color" ]]; then
        trace_log "$(printf '%s%-7s%s %s' "$color" "$token" "$UI_RESET" "$*")"
    else
        trace_log "$(printf '%-7s %s' "$token" "$*")"
    fi
}

# Display label of the current rule category; the default category (empty) is
# localized. Sets CATEGORY_LABEL as a side effect — never capture it with $().
category_label() {
    CATEGORY_LABEL="${RULE_CATEGORY:-${MSG_CATEGORY_DEFAULT:-Uncategorized}}"
}

# Section header printed when output switches to a new category (#46).
ui_category() {
    [[ "${QUIET}" -eq 0 ]] || return 0
    clear_progress
    if [[ "${UI}" -eq 1 ]]; then
        printf '\n  %s══ %s ══%s\n' "$UI_HEADING" "$1" "$UI_RESET"
        if [[ "${DEBUG_LOG_FD}" -eq 1 && "${DEBUG_LOG_STYLED}" -eq 1 ]]; then
            printf '\n  %s══ %s ══%s\n' "$UI_HEADING" "$1" "$UI_RESET" >&5 2>/dev/null || true
        elif [[ "${DEBUG_LOG_FD}" -eq 1 ]]; then
            echo "══ $1 ══" >&5 2>/dev/null || true
        fi
    else
        log_info "══ $1 ══"
    fi
}

# Presentation only: decisions, counters and report details stay in process_path.
# Natural roots keep workspace packages together without merging separate repos.
batch_root() {
    local relative first rest
    BATCH_ROOT="${1%/*}"
    case "$1" in
        "$HOME/"*)
            relative="${1#"$HOME/"}"
            first="${relative%%/*}"
            case "$first" in
                .*) BATCH_ROOT="$HOME/$first" ;;
                Git)
                    if [[ "$relative" = Git ]]; then
                        BATCH_ROOT="$HOME/Git"
                    else
                        rest="${relative#*/}"
                        BATCH_ROOT="$HOME/Git/${rest%%/*}"
                    fi
                    ;;
            esac
            ;;
    esac
    [[ -n "$BATCH_ROOT" ]] || BATCH_ROOT="/"
}

# Buffers one presentation event as "<category>\t<action>\t<root>" (grouped
# summary) or "<category>\tdetail\t<line>" (--verbose). flush_path_results
# prints them under one `══ Category ══` header per category (#46).
log_path_result() {
    local action="$1" path="$2" detail="${3:-}"
    [[ "$QUIET" -eq 0 ]] || return 0
    category_label
    if [[ "$VERBOSE" -eq 1 ]]; then
        [[ -z "$detail" ]] || BATCH_EVENTS="${BATCH_EVENTS}${CATEGORY_LABEL}"$'\tdetail\t'"${detail}"$'\n'
        return 0
    fi
    BATCH_ROOT=""
    case "$action" in
        missing|already) ;;
        *) batch_root "$path" ;;
    esac
    BATCH_EVENTS="${BATCH_EVENTS}${CATEGORY_LABEL}"$'\t'"${action}"$'\t'"${BATCH_ROOT}"$'\n'
}

flush_path_results() {
    [[ -n "$BATCH_EVENTS" ]] || return 0
    local line kind rest action count root label
    while IFS= read -r line; do
        kind="${line%%$'\t'*}"
        rest="${line#*$'\t'}"
        case "$kind" in
            H) ui_category "$rest"; continue ;;
            D) log_info "$rest"; continue ;;
        esac
        IFS=$'\t' read -r action count root <<< "$rest"
        case "$action" in
            missing) label="$MSG_REPORT_NOT_FOUND" ;;
            already) label="$MSG_REPORT_ALREADY" ;;
            prune) label="$MSG_BATCH_PRUNED" ;;
            remove)
                label="$MSG_REPORT_REMOVED"
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    label="$MSG_DRY_RUN_PREFIX $label"
                fi
                ;;
            need) label="$MSG_REPORT_NEED_EXCLUSION" ;;
            apply)
                label="$MSG_REPORT_EXCLUDED"
                if [[ "$DRY_RUN" -eq 1 ]]; then label="$MSG_DRY_RUN_PREFIX $MSG_REPORT_WOULD_EXCLUDE"; fi
                ;;
            *) continue ;;
        esac
        if [[ -n "$root" ]]; then
            log_info "  $root → $label $count"
        else
            log_info "  $label $count ($MSG_BATCH_DETAILS)"
        fi
    done < <(printf '%s' "$BATCH_EVENTS" | awk -F '\t' '
        NF >= 3 {
            c = $1
            if (!(c in known)) { known[c] = 1; cats[++nc] = c }
            if ($2 == "detail") {
                p = $0
                sub(/^[^\t]*\t[^\t]*\t/, "", p)
                r = ++rows[c]; kind[c, r] = "D"; val[c, r] = p
            } else {
                if (!($0 in counts)) { r = ++rows[c]; kind[c, r] = "A"; val[c, r] = $0 }
                counts[$0]++
            }
        }
        END {
            for (i = 1; i <= nc; i++) {
                c = cats[i]
                printf "H\t%s\n", c
                for (r = 1; r <= rows[c]; r++) {
                    if (kind[c, r] == "D") {
                        printf "D\t%s\n", val[c, r]
                    } else {
                        split(val[c, r], f, "\t")
                        printf "A\t%s\t%d\t%s\n", f[2], counts[val[c, r]], f[3]
                    }
                }
            }
        }')
    BATCH_EVENTS=""
}

log_error() {
    clear_progress
    # A closed or broken stderr must never abort the run: with set -e, an
    # unguarded redirection failure here used to end the whole process
    # (reproduced on Linux when fd 2 is closed).
    if [[ -t 2 && "${TERM:-dumb}" != "dumb" && -z "${NO_COLOR:-}" ]]; then
        printf '\033[33m  ⚠ %s\033[0m\n' "$*" >&2 || true
    else
        printf '%s\n' "$*" >&2 || true
    fi
    # The --tmux log pane also lists warnings and errors, styled like the top pane.
    if [[ "${DEBUG_LOG_FD}" -eq 1 && "${DEBUG_LOG_STYLED}" -eq 1 ]]; then
        printf '\033[33m  ⚠ %s\033[0m\n\n' "$*" >&5 2>/dev/null || true
    fi
}

add_report_line() {
    local detail="$1"
    case "$detail" in
        SKIP\ *\(not\ found\))
            TOTAL_NOT_FOUND=$((TOTAL_NOT_FOUND + 1))
            ;;
    esac
    update_rule_summary "$detail"
    if [[ -n "$RULE_CONTEXT" ]]; then detail="$detail [$RULE_CONTEXT]"; fi
    category_label
    REPORT_GROUPED+="${CATEGORY_LABEL}"$'\t'"${detail//$'\n'/ }"$'\n'
    [[ -z "$REPORT_LINES" ]] || REPORT_LINES+=$'\n'
    REPORT_LINES+="$detail"
}

# Keep events in order; aggregate once when the final report is generated.
update_rule_summary() {
    [[ -n "$RULE_CONTEXT" ]] || return 0
    RULE_SUMMARY+="${RULE_CONTEXT}"$'\n'
}

# Size measurement only (never called by keep/exclusion/uninstall guards).
# True (0) when measuring $1 could hit the WRONG directory because its raw or
# resolved name holds a newline: `$(...)` strips a trailing newline, so an alias
# to "small<LF>" resolves (in normalize_path) to the neighbouring "small" and its
# size would be shown instead (#44 review). Such paths are never measured and
# count as unmeasured. Returns 1 (safe) otherwise.
#
# Rule: a path that holds a symlink or ".." and whose physical resolution FAILS
# is unsafe too — never fall back to measuring the raw path.
#
# Cheap by construction: a path without newline, without "." / ".." component
# and with no symlink among its prefixes (the usual case) is decided with shell
# builtins only — no subshell, no cd. Only otherwise are the components resolved
# with an "x" sentinel and a separately tested `cd -P && pwd -P`. No memo:
# process_path asks once per processed path and keeps the answer in
# SIZE_UNSAFE_NOW, so it can never be stale for the next rule.
SIZE_UNSAFE_NOW=0
size_path_unsafe() {
    local p="$1" rest part prefix="" slow=0 normalized="" physical out rc=1
    case "$p" in
        *$'\n'*) rc=0 ;;
        *)
            [[ "$p" = /* ]] || slow=1
            rest="$p"
            while [[ "$slow" -eq 0 ]]; do
                part="${rest%%/*}"
                case "$part" in
                    ''|.) ;;
                    ..) slow=1 ;;
                    *)
                        prefix="${prefix}/${part}"
                        [[ -L "$prefix" ]] && slow=1
                        ;;
                esac
                case "$rest" in
                    */*) rest="${rest#*/}" ;;
                    *) break ;;
                esac
            done
            if [[ "$slow" -eq 1 ]]; then
                rest="$p"
                while :; do
                    part="${rest%%/*}"
                    case "$part" in
                        ''|.) ;;
                        ..) normalized="${normalized%/*}" ;;
                        *) normalized="${normalized}/$part" ;;
                    esac
                    if [[ -d "${normalized:-/}" ]]; then
                        # cd and pwd failures are propagated, not masked by the sentinel.
                        out="$(cd -P -- "${normalized:-/}" 2>/dev/null && pwd -P && printf x)" || { rc=0; break; }
                        physical="${out%x}"
                        physical="${physical%$'\n'}"
                        case "$physical" in
                            *$'\n'*) rc=0; break ;;
                        esac
                        normalized="${physical%/}"
                    fi
                    case "$rest" in
                        */*) rest="${rest#*/}" ;;
                        *) break ;;
                    esac
                done
            fi
            ;;
    esac
    return "$rc"
}

# Each path is normalized once; parent/duplicate collapse is deferred to reporting.
du_track_path() {
    local p="$1"
    [[ -z "$p" || ! -e "$p" ]] && return 0
    # Size bookkeeping only: never record a name whose measurement would hit the
    # wrong directory (#44).
    if [[ "$SIZE_UNSAFE_NOW" -eq 1 ]]; then return 0; fi
    p="$(normalize_path "$p")" || return 0
    DU_PATHS+="${p}"$'\n'
}

# Collapse duplicate and descendant paths once, before the du summary is built.
finalize_du_paths() {
    DU_PATHS="$(awk '
        NF { paths[++n] = $0; seen[$0] = 1 }
        END {
            for (i = 1; i <= n; i++) {
                p = paths[i]
                if (emitted[p]++) continue
                parent = p
                covered = 0
                while (parent != "/") {
                    sub(/\/[^\/]*$/, "", parent)
                    if (parent == "") parent = "/"
                    if (parent in seen) { covered = 1; break }
                }
                if (!covered) print p
            }
        }
    ' <<EOF
${DU_PATHS}
EOF
)"
}

# Disk size per exclusion status, for the figures of the end-of-run summary and
# the report (#44). Each processed path is journaled under one kind (see
# excl_track_path):
#   N  newly excluded by this run (or that would be, in dry-run/audit): EXCL_FILE
#   A  already excluded before this run:                                ALRD_FILE
#   B  covered by a rule that ended BLOCKED or in ERROR (not excluded): BLKD_FILE
EXCL_TOTAL_KB=0
EXCL_MEASURED=0
EXCL_UNKNOWN=0
SPACE_EXCL_DISP=""
# Display string of the last space_figure call.
SPACE_FIG=""

EXCL_UNTRACKED=0
ALRD_UNTRACKED=0
BLKD_UNTRACKED=0
# First newly excluded path and first processed existing path: the verification
# tip of the banner shows a real, copy-pasteable command (#44).
EXCL_FIRST_PATH=""
TIP_PATH=""

# Records $1 (already measured by path_size_column) under kind $2 (N, A or B;
# default N) for the space figures: one
# "<normalized path><TAB><KiB[!] or empty>" line appended to the journal
# of that kind (a temporary file; split at the last tab, so tabs in names are
# safe). Nothing is concatenated in a shell variable (that is quadratic in Bash
# 3.2) and no cd, stat or cache lookup happens here; nesting is decided later,
# in one awk pass (excl_space_compute). A path whose name is unsafe to measure
# (size_path_unsafe: newline), without a normalized form, or holding the byte
# 0x01 (unsupported: it is the awk/sort field separator) is counted as
# unmeasured instead. Only kind N sets the verification tip path.
EXCL_FILE=""
ALRD_FILE=""
BLKD_FILE=""
EXCL_FILE_FAILED=0
EXCL_TRACKED=0
ALRD_TRACKED=0
BLKD_TRACKED=0

# Increment the global counter named $1 (printf -v: no eval, Bash 3.1+).
excl_bump() {
    builtin printf -v "$1" '%d' $(( ${!1} + 1 ))
}

excl_track_path() {
    local p="$1" kind="${2:-N}" fvar tvar uvar
    [[ -z "$p" || ! -e "$p" ]] && return 0
    case "$kind" in
        N)
            fvar=EXCL_FILE; tvar=EXCL_TRACKED; uvar=EXCL_UNTRACKED
            if [[ -z "$EXCL_FIRST_PATH" ]]; then EXCL_FIRST_PATH="$p"; fi
            ;;
        A) fvar=ALRD_FILE; tvar=ALRD_TRACKED; uvar=ALRD_UNTRACKED ;;
        B) fvar=BLKD_FILE; tvar=BLKD_TRACKED; uvar=BLKD_UNTRACKED ;;
        *) return 0 ;;
    esac
    du_enabled || return 0
    case "$PATH_SIZE_NP" in
        *$'\001'*) excl_bump "$uvar"; return 0 ;;
    esac
    if [[ "$SIZE_UNSAFE_NOW" -eq 1 || -z "$PATH_SIZE_NP" || "$EXCL_FILE_FAILED" -eq 1 ]]; then
        excl_bump "$uvar"
        return 0
    fi
    if [[ -z "${!fvar}" ]]; then
        if ! make_tmp_file "$fvar" "space-${kind}" 2>/dev/null; then
            EXCL_FILE_FAILED=1
            excl_bump "$uvar"
            return 0
        fi
    fi
    if printf '%s\t%s\n' "$PATH_SIZE_NP" "$PATH_SIZE_KB" >> "${!fvar}" 2>/dev/null; then
        excl_bump "$tvar"
    else
        # A failed write can leave a fragment without its newline: the journal
        # is no longer trustworthy, so stop writing and let the aggregation
        # report everything as unmeasured.
        EXCL_FILE_FAILED=1
        excl_bump "$uvar"
    fi
}

# Sets EXCL_TOTAL_KB / EXCL_MEASURED / EXCL_UNKNOWN from the journal records of
# the kinds listed in $1 (letters among N, A, B; default N). Journals of several
# kinds are merged before nesting, so a path journaled twice (or a child under an
# already counted ancestor) is counted once —
# sizes already measured while each path was processed, never a fresh du (it can
# take tens of seconds per tree). A partial size is marked with "!" and
# contributes both its known KiB and one unmeasured path.
#
# Semantics (display value only; no decision reads it):
# - Entries nest by path prefix, with ASCII case folded for case-insensitive
#   APFS. An ancestor boundary is a "/" ("foo" is not an ancestor of "foo-bar").
# - A complete ancestor covers all descendants. For an incomplete ancestor,
#   use the larger of its own figure and the sum of its disjoint child figures,
#   since those figures may overlap. Count the incomplete subtree once.
# - For duplicate folded paths, prefer a complete figure to a partial one
#   and use the largest figure of the preferred kind.
# - Aliases / hard links between DIFFERENT paths are not detected: they are
#   summed as separate paths. In apply mode a path inheriting an exclusion
#   already set on its parent is not "newly excluded", so the order of
#   application can change the figure.
#
# One pass: awk builds "<folded path>/<0x01><KiB>" keys, `LC_ALL=C sort` orders
# them (an ancestor sorts right before its descendants), and a second awk walks
# the sorted list with a stack of open ancestors. O(n log n), no shell loop.
# Not meant for $() — it sets globals.
excl_space_compute() {
    local kinds="${1:-N}" k i res="" total="" measured="" unknown=""
    local tracked=0 untracked=0 files=()
    for ((i = 0; i < ${#kinds}; i++)); do
        k="${kinds:i:1}"
        case "$k" in
            N)
                tracked=$((tracked + EXCL_TRACKED)); untracked=$((untracked + EXCL_UNTRACKED))
                if [[ "$EXCL_TRACKED" -gt 0 ]]; then files+=("$EXCL_FILE"); fi
                ;;
            A)
                tracked=$((tracked + ALRD_TRACKED)); untracked=$((untracked + ALRD_UNTRACKED))
                if [[ "$ALRD_TRACKED" -gt 0 ]]; then files+=("$ALRD_FILE"); fi
                ;;
            B)
                tracked=$((tracked + BLKD_TRACKED)); untracked=$((untracked + BLKD_UNTRACKED))
                if [[ "$BLKD_TRACKED" -gt 0 ]]; then files+=("$BLKD_FILE"); fi
                ;;
        esac
    done
    EXCL_TOTAL_KB=0
    EXCL_MEASURED=0
    EXCL_UNKNOWN="$untracked"
    if [[ "$EXCL_FILE_FAILED" -eq 1 ]]; then
        # The journal may hold a truncated record: never read it, no false total.
        EXCL_UNKNOWN=$((tracked + untracked))
        return 0
    fi
    [[ "$tracked" -gt 0 && "${#files[@]}" -gt 0 ]] || return 0
    if res="$(LC_ALL=C awk '
            {
                line = $0
                j = length(line)
                while (j > 0 && substr(line, j, 1) != "\t") j--
                if (j == 0) next
                k = tolower(substr(line, 1, j - 1))
                if (substr(k, length(k), 1) != "/") k = k "/"
                printf "%s\001%s\n", k, substr(line, j + 1)
            }' "${files[@]}" | LC_ALL=C sort | LC_ALL=C awk '
            function close_path(   size, measured, unknown) {
                size = sum[sp]; measured = figures[sp]; unknown = 1
                if (rank[sp] == 2 || (rank[sp] == 1 && (!measured || own[sp] >= size))) {
                    size = own[sp]; measured = 1
                }
                if (rank[sp] == 2) unknown = 0
                sp--
                sum[sp] += size
                figures[sp] += measured
                if (sp == 0) unk += unknown
            }
            function flush() {
                if (!have) return
                while (sp > 0 && index(ckey, sk[sp]) != 1) close_path()
                sp++
                sk[sp] = ckey; own[sp] = ckb; rank[sp] = cr
                sum[sp] = 0; figures[sp] = 0
            }
            {
                i = index($0, "\001")
                key = substr($0, 1, i - 1)
                kb = substr($0, i + 1)
                r = kb ~ /^[0-9]+$/ ? 2 : (kb ~ /^[0-9]+!$/ ? 1 : 0)
                if (have && key == ckey) {
                    if (r > cr || (r == cr && kb + 0 > ckb)) {
                        cr = r; ckb = kb + 0
                    }
                    next
                }
                flush()
                ckey = key; cr = r; ckb = kb + 0; have = 1
            }
            END {
                flush()
                while (sp > 0) close_path()
                printf "%.0f %d %d\n", sum[0], figures[0], unk
            }')"; then
        read -r total measured unknown <<< "$res"
        case "${total}${measured}${unknown}" in
            ''|*[!0-9]*) res="" ;;
        esac
    else
        res=""
    fi
    if [[ -z "$res" ]]; then
        # Aggregation failed: stay cautious, nothing measured.
        EXCL_UNKNOWN=$((untracked + tracked))
        return 0
    fi
    EXCL_TOTAL_KB="$total"
    EXCL_MEASURED="$measured"
    EXCL_UNKNOWN=$((untracked + unknown))
    return 0
}

# Sets SPACE_FIG for the journal kinds in $1 (see excl_space_compute): the
# readable total, "≥ <total> (partial: N unmeasured)" when some sizes are
# unknown, or "unknown" when none could be measured.
space_figure() {
    excl_space_compute "$1"
    if [[ "$EXCL_UNKNOWN" -eq 0 ]]; then
        SPACE_FIG="$(format_size_kb "$EXCL_TOTAL_KB")"
    elif [[ "$EXCL_MEASURED" -eq 0 ]]; then
        SPACE_FIG="${MSG_UI_SIZE_UNKNOWN}"
    else
        # Lower bound: truncated, never rounded up past the known total.
        SPACE_FIG="≥ $(format_size_kb "$EXCL_TOTAL_KB" floor) (${MSG_UI_SIZE_PARTIAL} ${EXCL_UNKNOWN})"
    fi
}

# Sets SPACE_EXCL_DISP: the figure of the newly excluded paths (kind N).
# Empty when the figure does not apply (du disabled or uninstall mode).
excl_space_display() {
    SPACE_EXCL_DISP=""
    du_enabled || return 0
    [[ "${MODE}" != "uninstall" ]] || return 0
    space_figure N
    SPACE_EXCL_DISP="$SPACE_FIG"
    return 0
}

# KiB on disk for $1. Permission-denied children (typical of /private/var/folders)
# make BSD/GNU du exit non-zero even when a partial total was printed. Capture
# du independently so set -euo pipefail cannot abort report generation (#18, #55).
#
# With a second argument ("mark"), a non-zero du exit that still printed a size
# (unreadable children: the total is partial) appends "!" to the number so the
# size cache can tell a complete measurement from a lower bound (#44).
du_size_kb() {
    local raw="" rc=0 kb
    raw="$(du -sk -- "$1" 2>/dev/null)" || rc=$?
    [[ -z "$raw" ]] && return 0
    kb="$(awk '{print $1; exit}' <<EOF
${raw}
EOF
)"
    if [[ "$rc" -ne 0 && -n "${2:-}" && -n "$kb" ]]; then kb="${kb}!"; fi
    printf '%s\n' "$kb"
}

# Per-path disk sizes are computed once, while the path is processed, and reused
# by the end-of-run report so large trees are never walked twice (#45).
# DU_SIZES is a newline list of "<normalized path>\t<KiB>"; an empty KiB records
# a path whose size could not be read (placeholder "-"), not a missing entry.
DU_SIZES=""

# du runs unless TM_EXCLUSIONS_SKIP_DU=1 (report section and size column both off).
du_enabled() {
    [[ "${TM_EXCLUSIONS_SKIP_DU:-}" != "1" ]]
}

# Human-readable size from KiB (42K, 2.0M, 2.0G, 1.5T) — shared by the per-path
# column and the report so both format identically (#45).
#
# With "floor" as second argument the value is truncated (never rounded up) to
# one decimal: used for a lower bound ("≥ X") that must not exceed the known
# total (2047K -> 1.9M, not 2.0M). The unit is still promoted at 1024.
format_size_kb() {
    # Rounding mode: 1023.95 (not 1024) so a value that rounds to 1024.0 at one
    # decimal promotes to the next unit, never prints "1024.0M" (1048575K -> 1.0G).
    awk -v k="$1" -v floor="${2:-}" 'function fmt(x, u) {
            if (floor == "floor") { printf "%.1f%s", int(x * 10) / 10, u }
            else { printf "%.1f%s", x, u }
        }
        BEGIN {
        lim = (floor == "floor") ? 1024 : 1023.95
        if (k < 1024) { printf "%dK", k; exit }
        x = k / 1024.0
        if (x < lim) { fmt(x, "M"); exit }
        x = x / 1024.0
        if (x < lim) { fmt(x, "G"); exit }
        x = x / 1024.0
        fmt(x, "T")
    }'
}

# DU_SIZES lines are "<path>\t<KiB>[!]": the KiB never contains a tab, so each
# line splits at its LAST tab and a path may itself contain tabs (#44 review).
# A trailing "!" marks a partial measurement (du exited non-zero, e.g. on
# unreadable children). Paths containing a newline cannot be stored in this
# newline-delimited cache at all; callers skip them (see path_size_column).
#
# Record the KiB size of $1 (empty when unreadable). Overwrites an existing entry.
du_size_record() {
    local p="$1" kb="$2" line entry ek found=0 retained=""
    [[ -z "$p" ]] && return 0
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        entry="${line%$'\t'*}"
        ek="${line##*$'\t'}"
        if [[ "$entry" = "$p" ]]; then found=1; ek="$kb"; fi
        retained="${retained}${entry}"$'\t'"${ek}"$'\n'
    done <<EOF
${DU_SIZES}
EOF
    if [[ "$found" -eq 0 ]]; then
        retained="${retained}${p}"$'\t'"${kb}"$'\n'
    fi
    DU_SIZES="$retained"
    return 0
}

# Echo the raw recorded value of $1 (may end in "!"); returns 1 when absent.
du_size_lookup_raw() {
    local p="$1" line entry kb
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        entry="${line%$'\t'*}"
        kb="${line##*$'\t'}"
        if [[ "$entry" = "$p" ]]; then
            printf '%s' "$kb"
            return 0
        fi
    done <<EOF
${DU_SIZES}
EOF
    return 1
}

# Echo the recorded KiB of $1 (partial marker stripped, so partial sizes keep
# showing as before, #55); returns 1 when $1 has no recorded entry.
du_size_lookup() {
    local raw
    raw="$(du_size_lookup_raw "$1")" || return 1
    printf '%s' "${raw%!}"
}

# Cumulative disk usage (KiB) over the deduped DU_PATHS set, reusing recorded
# sizes; only unrecorded paths fall back to a fresh du (#45). This is the single
# source for both the report total and the interactive summary: paths that no
# longer exist at total time are skipped, exactly like the report's per-path
# lines, so the two can never diverge (CodeRabbit review on #77).
du_total_kb() {
    local p kb total=0
    while IFS= read -r p; do
        [[ -z "$p" || ! -e "$p" ]] && continue
        if ! kb="$(du_size_lookup "$p")"; then
            kb="$(du_size_kb "$p")"
        fi
        case "$kb" in
            ''|*[!0-9]*) continue ;;
        esac
        total=$((total + kb))
    done <<EOF
${DU_PATHS}
EOF
    printf '%s' "$total"
    return 0
}

# Sets PATH_SIZE_COL to the formatted size of $1 for the per-path status column:
# "-" when the path is absent or its size cannot be read (never a failure), ""
# when du is disabled (#45). Not meant to be captured with $() — it records the
# KiB size in DU_SIZES as a side effect, which a subshell would discard.
PATH_SIZE_COL=""
# Normalized form of the last path measured (the cache key); read by excl_track_path.
PATH_SIZE_NP=""
# Cached KiB of that path, with "!" for a partial figure or empty if unreadable.
# The exclusion journal reuses this value without a second cache lookup.
PATH_SIZE_KB=""
path_size_column() {
    PATH_SIZE_COL=""
    PATH_SIZE_NP=""
    PATH_SIZE_KB=""
    du_enabled || return 0
    local p="$1" np="" szk=""
    # A name that cannot be measured safely (newline, see size_path_unsafe) is
    # unmeasured: no du at all (#44 review).
    if [[ "$SIZE_UNSAFE_NOW" -eq 1 ]]; then
        PATH_SIZE_COL="-"
        return 0
    fi
    if [[ -n "$p" && -e "$p" ]]; then
        if ! np="$(normalize_path "$p")"; then np="$p"; fi
        PATH_SIZE_NP="$np"
        # Consult the cache before measuring: a repeated rule (same path twice)
        # must not walk the same tree again (#45).
        if ! szk="$(du_size_lookup_raw "$np")"; then
            # "mark": remember a partial (du exited non-zero) measurement.
            if [[ "$UI" -eq 1 ]]; then start_activity "$MSG_UI_MEASURE" "$p"; fi
            szk="$(du_size_kb "$np" mark)"
            # Keep the path on screen while the rule is applied.
            if [[ "$UI" -eq 1 ]]; then clear_progress; show_scan_path "$p"; fi
            du_size_record "$np" "$szk"
        fi
        PATH_SIZE_KB="$szk"
        # A partial size ("!") is a lower bound: truncate it like the Disk
        # usage section and the counters do, never round it up (#164).
        local mode=""
        case "$szk" in *!) mode="floor" ;; esac
        szk="${szk%!}"
        case "$szk" in
            ''|*[!0-9]*) PATH_SIZE_COL="-" ;;
            *) PATH_SIZE_COL="$(format_size_kb "$szk" "$mode")" ;;
        esac
    else
        PATH_SIZE_COL="-"
    fi
    return 0
}

# "<size right-aligned in 8 cells>  <path>" when a size column is available,
# else the plain path — keeps every status line's path column aligned (#45).
path_suffix() {
    local col="$1" p="$2"
    if [[ -n "$col" ]]; then
        printf '%8s  %s' "$col" "$p"
    else
        printf '%s' "$p"
    fi
}

# True if path is $HOME or under it (normalized, no trailing slash ambiguity)
path_under_home() {
    local p="$1" h="${HOME%/}"
    case "${p%/}" in
        "$h"|"$h/"*) return 0 ;;
    esac
    # macOS exposes /var through /private/var; normalized keep paths use the latter.
    p="$(normalize_path "$p")" || return 1
    h="$(normalize_path "$HOME")" || return 1
    path_under "$p" "$h"

}

sudo_keepalive_stop() {
    if [[ -n "${SUDO_KEEPALIVE_PID}" ]] && kill -0 "${SUDO_KEEPALIVE_PID}" 2>/dev/null; then
        kill "${SUDO_KEEPALIVE_PID}" 2>/dev/null || true
    fi
    SUDO_KEEPALIVE_PID=""
}

sudo_keepalive_start() {
    [[ "${HAS_TMUTIL}" -eq 0 ]] && return 0
    [[ -n "${SUDO_KEEPALIVE_PID}" ]] && return 0
    (
        while true; do
            sleep 55
            if sudo -n true 2>/dev/null; then
                # A sudoers refusal ends the loop: nothing is left to keep alive.
                # (This subshell cannot set the run's flags: the next privileged
                # path meets the refusal in sudo_refresh and is handled there.)
                keep_err=""
                keep_err="$(sudo -n -v 2>&1)" || { sudo_refused_by_policy "$keep_err" && exit 0; true; }
            fi
        done
    ) &
    SUDO_KEEPALIVE_PID=$!
}

register_tmp_file() {
    local f="$1"
    [[ -z "$f" ]] && return 0
    if [[ -z "${TMP_FILES}" ]]; then
        TMP_FILES="$f"
    else
        TMP_FILES="${TMP_FILES}
$f"
    fi
}

# Defer handled signals while a filesystem resource is being created and
# registered for cleanup. The caller saves its trap definitions first.
PENDING_CLEANUP_SIGNAL=""
defer_cleanup_signals() {
    PENDING_CLEANUP_SIGNAL=""
    trap 'PENDING_CLEANUP_SIGNAL="${PENDING_CLEANUP_SIGNAL:-INT}"' INT
    trap 'PENDING_CLEANUP_SIGNAL="${PENDING_CLEANUP_SIGNAL:-TERM}"' TERM
    trap 'PENDING_CLEANUP_SIGNAL="${PENDING_CLEANUP_SIGNAL:-HUP}"' HUP
}

restore_cleanup_signals() {
    local sig
    if [[ -n "$1" ]]; then eval "$1"; else trap - INT; fi
    if [[ -n "$2" ]]; then eval "$2"; else trap - TERM; fi
    if [[ -n "$3" ]]; then eval "$3"; else trap - HUP; fi
    if [[ -n "$PENDING_CLEANUP_SIGNAL" ]]; then
        sig="$PENDING_CLEANUP_SIGNAL"
        PENDING_CLEANUP_SIGNAL=""
        kill -s "$sig" "$$"
    fi
}

acquire_mutation_lock() {
    local base lock owner="" saved_int saved_term saved_hup
    # Pin cleanup to the same parent if a config directory symlink is retargeted.
    # The sentinel preserves trailing newlines in the resolved directory name.
    if ! base="$(CDPATH='' cd -P -- "${CUSTOM_CONF_DIR}" 2>/dev/null && pwd -P && printf x)"; then
        log_error "$MSG_ERROR_MUTATION_LOCK_CREATE ${CUSTOM_CONF_DIR}/mutation.lock"
        return 1
    fi
    lock="${base%$'\nx'}/mutation.lock"
    saved_int="$(trap -p INT)"
    saved_term="$(trap -p TERM)"
    saved_hup="$(trap -p HUP)"
    defer_cleanup_signals
    if (trap '' INT TERM HUP; exec /bin/mkdir -m 700 -- "$lock" 2>/dev/null); then
        if printf '%s\n' "$$" 2>/dev/null > "$lock/pid"; then
            MUTATION_LOCK_DIR="$lock"
        else
            (trap '' INT TERM HUP; rm -f -- "$lock/pid" && rmdir -- "$lock") 2>/dev/null || true
        fi
    fi
    restore_cleanup_signals "$saved_int" "$saved_term" "$saved_hup"
    [[ -n "$MUTATION_LOCK_DIR" ]] && return 0

    if [[ -d "$lock" && ! -L "$lock" ]]; then
        if [[ -f "$lock/pid" && ! -L "$lock/pid" ]]; then
            IFS= read -r owner 2>/dev/null < "$lock/pid" || owner=""
        fi
        if [[ "$owner" =~ ^[1-9][0-9]*$ ]] && kill -0 "$owner" 2>/dev/null; then
            log_error "$MSG_ERROR_MUTATION_LOCK_BUSY $owner ($lock)"
        else
            log_error "$MSG_ERROR_MUTATION_LOCK_UNVERIFIED $lock"
        fi
    else
        log_error "$MSG_ERROR_MUTATION_LOCK_CREATE $lock"
    fi
    return 1
}

release_mutation_lock() {
    local lock="$MUTATION_LOCK_DIR"
    [[ -n "$lock" ]] || return 0
    # Only remove our own lock, including if cleanup is entered again by a signal.
    (
        trap '' INT TERM HUP
        local owner
        if [[ -d "$lock" && ! -L "$lock" && -f "$lock/pid" && ! -L "$lock/pid" ]] &&
            IFS= read -r owner < "$lock/pid" && [[ "$owner" = "$$" ]]; then
            rm -f -- "$lock/pid" && rmdir -- "$lock"
        fi
    ) 2>/dev/null || true
    MUTATION_LOCK_DIR=""
}

# Every temporary file lives in ONE private directory created on first use, so
# a signal can never strand a loose tm_exc_* file in TMPDIR (#92). The window
# between `mktemp -d` and the assignment of TMP_DIR (the one thing the cleanup
# removes) is never without a handler: INT/TERM/HUP switch atomically from
# on_signal to a recorder, the mktemp child ignores them (so a
# terminal Ctrl-C cannot kill it half-way), then the caller's own handlers are
# put back and the recorded signal is replayed to them (cleanup, exit 128+n).
# Files inside the directory get fixed names and go with it. A TMPDIR holding a
# control character (newline) falls back to /tmp, TMPDIR is resolved once to its
# physical path, and only the exact path returned by mktemp, with the expected
# name, is ever kept or removed.
ensure_tmp_dir() {
    [[ -n "${TMP_DIR}" ]] && return 0
    local base="${TMPDIR:-/tmp}" cdir="" phys="" d="" saved_int saved_term saved_hup
    case "$base" in *[[:cntrl:]]*) base=/tmp ;; esac
    # Resolve TMPDIR once to its physical path: if it is a symbolic link that is
    # retargeted while mktemp runs, the directory is still found (and removed)
    # where it was really created.
    # The sentinel keeps $(...) from eating trailing newlines of the path; a
    # physical path holding a control character falls back to /tmp like a raw one.
    # CDPATH is emptied for this cd: with CDPATH=. a relative TMPDIR makes cd print
    # the resolved path itself, which would corrupt the captured output.
    # A relative path gets a ./ prefix: `cd -- -` still means $OLDPWD in Bash 5.
    cdir="$base"
    case "$cdir" in /*) ;; *) cdir="./$cdir" ;; esac
    if phys="$(CDPATH='' cd -P -- "$cdir" >/dev/null 2>&1 && pwd -P && printf x)"; then
        phys="${phys%x}"
        phys="${phys%$'\n'}"
        case "$phys" in *[[:cntrl:]]*) base=/tmp ;; *) base="$phys" ;; esac
    fi
    saved_int="$(trap -p INT)"
    saved_term="$(trap -p TERM)"
    saved_hup="$(trap -p HUP)"
    defer_cleanup_signals
    d="$(trap '' INT TERM HUP; exec mktemp -d "${base}/tm_exc_work.XXXXXX" 2>/dev/null)" || d=""
    case "$d" in
        "${base}"/tm_exc_work.??????)
            case "$d" in
                *[[:cntrl:]]*) ;;
                *) if [[ -d "$d" && ! -L "$d" ]]; then TMP_DIR="$d"; fi ;;
            esac
            ;;
    esac
    if [[ -z "${TMP_DIR}" && -n "$d" && -d "$d" ]]; then rmdir -- "$d" 2>/dev/null || true; fi
    restore_cleanup_signals "$saved_int" "$saved_term" "$saved_hup"
    [[ -n "${TMP_DIR}" ]]
}

# make_tmp_file <var> <name>: create an empty temporary file <name> in the work
# directory and store its path in <var>. Never call it in a command
# substitution: the directory must be created in the main shell. Fails when the
# directory or the file cannot be created.
make_tmp_file() {
    ensure_tmp_dir || return 1
    : > "${TMP_DIR}/$2" || return 1
    printf -v "$1" '%s' "${TMP_DIR}/$2"
}

cleanup_tmp_files() {
    if [[ -n "${EXPORT_BREWFILE_TMP}" ]]; then
        rm -f -- "${EXPORT_BREWFILE_TMP}" 2>/dev/null || true
    fi
    if [[ -n "${TMP_FILES}" ]]; then
        local f
        while IFS= read -r f; do
            if [[ -n "$f" && -e "$f" ]]; then
                rm -f "$f" 2>/dev/null || true
            fi
        done <<EOF
${TMP_FILES}
EOF
        TMP_FILES=""
    fi
    # The private work directory (see ensure_tmp_dir): only the exact name it
    # was given, never a path split or built from TMPDIR.
    if [[ -n "${TMP_DIR:-}" ]]; then
        case "${TMP_DIR}" in
            *[[:cntrl:]]*) ;;
            */tm_exc_work.??????)
                if [[ -d "${TMP_DIR}" && ! -L "${TMP_DIR}" ]]; then
                    rm -rf -- "${TMP_DIR}" 2>/dev/null || true
                fi
                ;;
        esac
        TMP_DIR=""
    fi
}

cleanup() {
    clear_progress
    sudo_keepalive_stop
    tmux_cleanup
    cleanup_tmp_files
    release_mutation_lock
}

# Stop the run inside the panes before the session is removed. tmux
# kill-session does not give the pane processes time to run their own traps,
# and the inner run's private work directory (with its scan files) would be
# left behind in TMPDIR — exactly what a lost client leaves. Each live pane is
# its own process-group leader, so TERM to that group reaches the wrapper
# (status publication) and the inner run (cleanup), then the wrapper closes the
# session itself. Skipped once the status is published: a dead pane's pid can
# already belong to another process.
tmux_stop_panes() {
    [[ -n "${TMUX_BIN:-}" && -n "${TMUX_SOCK:-}" && -n "${TMUX_SESSION:-}" ]] || return 0
    if [[ -n "${TMP_DIR:-}" && -s "${TMP_DIR}/tmux.rc" ]]; then
        return 0
    fi
    local panes line pid dead i
    panes="$("$TMUX_BIN" -S "${TMUX_SOCK}" list-panes -t "${TMUX_SESSION}" \
        -F '#{pane_dead} #{pane_pid}' 2>/dev/null)" || return 0
    while IFS= read -r line; do
        dead="${line%% *}"
        pid="${line#* }"
        [[ "$dead" = "0" ]] || continue
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        kill -s TERM -- "-${pid}" 2>/dev/null || true
    done <<EOF
${panes}
EOF
    i=0
    while [[ "$i" -lt 20 ]]; do
        "$TMUX_BIN" -S "${TMUX_SOCK}" has-session -t "${TMUX_SESSION}" 2>/dev/null || return 0
        sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    return 0
}

# Remove only the tmux resources this run created: its own dedicated server, on
# a private socket path inside the run's work directory, its session and its
# attached client. Never touches an existing tmux server or session: the socket
# path is made by this run (mktemp -d), so no other server can sit on it.
tmux_cleanup() {
    if [[ -n "${TMUX_SUP_PID:-}" ]]; then
        kill "${TMUX_SUP_PID}" 2>/dev/null || true
        wait "${TMUX_SUP_PID}" 2>/dev/null || true
    fi
    if [[ -n "${TMUX_BIN:-}" && -n "${TMUX_SOCK:-}" ]]; then
        # Stop our own client first: it would otherwise keep reading the
        # terminal while its session disappears.
        if [[ -n "${TMUX_CLIENT_PID:-}" ]]; then
            kill "${TMUX_CLIENT_PID}" 2>/dev/null || true
        fi
        # Let the pane processes clean up before their session goes away.
        tmux_stop_panes
        if [[ -n "${TMUX_SESSION:-}" ]]; then
            "$TMUX_BIN" -S "$TMUX_SOCK" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
        fi
        "$TMUX_BIN" -S "$TMUX_SOCK" kill-server 2>/dev/null || true
        # tmux can leave its socket file behind after kill-server; only this
        # run's path (inside TMP_DIR) is ever removed.
        if [[ -S "${TMUX_SOCK}" ]]; then
            rm -f -- "${TMUX_SOCK}" 2>/dev/null || true
        fi
    fi
    TMUX_CLIENT_PID=""
    TMUX_SUP_PID=""
    TMUX_SOCK=""
    TMUX_SESSION=""
}

# Optional two-pane tmux interface (#14). Launched once, from an explicit --tmux
# flag, an interactive TTY, with tmux present, and never from the child re-exec
# (guard TM_EXCLUSIONS_TMUX_CHILD). Top pane runs the script normally (its
# stdout = progress/state); bottom pane follows the debug log (log_info → FD 5,
# the existing TM_EXCLUSIONS_DEBUG_FIFO contract). Returns 0 when it launched
# (the caller exits with TMUX_CHILD_RC) and 1 when it fell back to a normal run.
tmux_launch() {
    # Never re-arm inside the tmux pane.
    [[ -z "${TM_EXCLUSIONS_TMUX_CHILD:-}" ]] || return 1
    [[ "${TMUX_MODE}" -eq 1 ]] || return 1
    # Interactive terminal only: --quiet and redirected stdout keep their current
    # behavior even with the flag.
    [[ "${QUIET}" -eq 0 ]] || return 1
    [[ -t 1 ]] || return 1
    [[ -t 0 ]] || return 1

    # Resolve the tmux binary. TM_EXCLUSIONS_TMUX_BIN is an escape hatch for
    # tests and unusual installs: an explicit path, or a nonexistent one to
    # force the missing-tmux fallback, instead of the PATH lookup.
    if [[ -n "${TM_EXCLUSIONS_TMUX_BIN:-}" ]]; then
        TMUX_BIN="${TM_EXCLUSIONS_TMUX_BIN}"
    else
        TMUX_BIN="$(command -v tmux 2>/dev/null)" || TMUX_BIN=""
    fi
    if [[ -z "${TMUX_BIN}" || ! -x "${TMUX_BIN}" ]]; then
        log_error "${MSG_TMUX_NOT_FOUND}"
        return 1
    fi

    # Re-exec arguments: the original ones minus the --tmux flag.
    local inner=()
    local a
    for a in "$@"; do
        [[ "$a" = "--tmux" ]] || inner+=("$a")
    done

    ensure_tmp_dir || {
        log_error "${MSG_TMUX_FALLBACK}"
        return 1
    }

    # Debug log target: a regular file, not a FIFO. The inner run appends to it
    # (FD 5) and the log pane follows it with tail -f, so neither a closed pane
    # nor a missing reader can ever block the run on a full pipe.
    local logfile="${TMP_DIR}/debug.log"
    local rc_file="${TMP_DIR}/tmux.rc"
    local wrapper="${TMP_DIR}/tmux_wrapper.sh"
    # Socket path: inside this run's private work directory, so no other tmux
    # server can already own it (a PID-derived server name could be reused) and
    # cleanup can only ever reach this run's server. macOS caps a unix socket
    # path at 104 bytes (including the trailing NUL); the length is measured in
    # bytes, not characters, and a TMPDIR long enough to overflow it keeps the
    # normal single-pane run instead of a broken interface.
    local sock="${TMP_DIR}/s"
    local session="tm-exclusions"
    local sock_bytes
    sock_bytes="$(printf '%s' "${sock}" | LC_ALL=C wc -c)"
    sock_bytes="${sock_bytes//[[:space:]]/}"
    local script_path
    script_path="$(resolve_script_path)"
    if [[ -z "${sock_bytes}" || "${sock_bytes}" -ge 104 ]]; then
        log_error "${MSG_TMUX_FALLBACK}"
        return 1
    fi

    : > "$logfile" 2>/dev/null || {
        log_error "${MSG_TMUX_FALLBACK}"
        return 1
    }

    # Re-exec wrapper (same bash). It runs the script with the original arguments
    # (minus --tmux), records the exit status, then closes our session so
    # attach-session returns. Script path and arguments are %q-quoted for this
    # same bash; every other path travels through the session environment, never
    # through a shell command line (no injection, spaces and special characters
    # safe).
    {
        printf '#!%s\n' "$BASH"
        # The scan status is kept in _rc and written to tmux.rc exactly once, at
        # session close. A signal from the pane (Ctrl-C) after the scan finished
        # therefore keeps the real status, and the second signal the parent's
        # cleanup sends while closing is ignored (finished=1).
        printf '_rc=""\n'
        # The status file is the guard: a signal arriving at any point of
        # publish() cannot leave "published but empty", and a published status
        # is never replaced. The write goes through a temporary file so readers
        # never see a half-written value.
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf 'publish() {\n'
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf '  [ -s "$TM_EXCLUSIONS_TMUX_RC" ] && return 0\n'
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf '  printf %%s "$1" > "$TM_EXCLUSIONS_TMUX_RC.tmp" && mv -f "$TM_EXCLUSIONS_TMUX_RC.tmp" "$TM_EXCLUSIONS_TMUX_RC"\n'
        # shellcheck disable=SC2016  # the closing brace is literal
        printf '}\n'
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf 'finish() {\n'
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf '  trap "" INT TERM HUP\n'
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf '  [ -n "$_rc" ] || _rc="$1"\n'
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf '  publish "$_rc"\n'
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf '  exec "$TM_EXCLUSIONS_TMUX_BIN" -S "$TM_EXCLUSIONS_TMUX_SOCK" kill-session -t "$TM_EXCLUSIONS_TMUX_SESSION"\n'
        # shellcheck disable=SC2016  # the closing brace is literal
        printf '}\n'
        # shellcheck disable=SC2016  # these variables expand in the wrapper
        printf 'trap '\''finish 130'\'' INT\n'
        printf 'trap '\''finish 143'\'' TERM\n'
        printf 'trap '\''finish 129'\'' HUP\n'
        printf 'cd %s 2>/dev/null || _rc=1\n' "$(printf '%q' "$PWD")"
        # shellcheck disable=SC2016  # $_rc is for the generated wrapper, not here
        printf 'if [ -z "$_rc" ]; then\n'
        printf '  %s %s' "$(printf '%q' "$BASH")" "$(printf '%q' "$script_path")"
        local i
        for ((i = 0; i < ${#inner[@]}; i++)); do
            printf ' %s' "$(printf '%q' "${inner[$i]}")"
        done
        # shellcheck disable=SC2016  # $_rc is for the generated wrapper, not here
        printf '\n  _rc=$?\n'
        printf 'fi\n'
        # The status is published as soon as the scan ended: a detach at the
        # closing prompt must not make the parent re-attach and wait again.
        # shellcheck disable=SC2016  # $_rc is for the generated wrapper, not here
        printf 'publish "$_rc"\n'
        # shellcheck disable=SC2016  # the wrapper's shell expands these variables
        printf 'if [ -t 0 ] && [ -z "${TM_EXCLUSIONS_TMUX_NO_HOLD:-}" ]; then\n'
        # shellcheck disable=SC2016  # the wrapper's shell expands the message variable
        printf '  printf "%%s\\n" "$TM_EXCLUSIONS_TMUX_DONE_MSG"\n'
        printf '  read -r _key 2>/dev/null || true\n'
        printf 'fi\n'
        printf 'finish 0\n'
    } > "$wrapper" || {
        log_error "${MSG_TMUX_FALLBACK}"
        return 1
    }
    chmod +x "$wrapper" || {
        log_error "${MSG_TMUX_FALLBACK}"
        return 1
    }

    : > "$rc_file" 2>/dev/null || true

    # Track the resources before launching so a signal during new-session still
    # reaches tmux_cleanup (it only ever removes this run's own socket/session).
    TMUX_SOCK="$sock"
    TMUX_SESSION="$session"

    local launch_rc=0 left_pane term_size term_rows=24 term_cols=80
    # A detached session starts at 80x24 until the client attaches, and the
    # top pane would measure half of that. Create it at the terminal's size.
    { term_size="$(stty size <&3 2>/dev/null || true)"; } 3>&1
    case "$term_size" in
        [1-9]*' '[1-9]*)
            term_rows="${term_size%% *}"
            term_cols="${term_size##* }"
            ;;
    esac
    case "$term_rows$term_cols" in *[!0-9]*) term_rows=24; term_cols=80 ;; esac
    # Pass the child/pane environment only to the tmux process that creates the
    # session (never to this shell), so a failed launch cannot leave
    # TM_EXCLUSIONS_DEBUG_FIFO (or any other variable) set for the fallback run.
    # shellcheck disable=SC2016  # the pane shell expands $TM_EXCLUSIONS_TMUX_WRAPPER
    left_pane="$(env TM_EXCLUSIONS_TMUX_CHILD=1 \
        TM_EXCLUSIONS_DEBUG_FIFO="$logfile" \
        TM_EXCLUSIONS_TMUX_LOG="$logfile" \
        TM_EXCLUSIONS_TMUX_WRAPPER="$wrapper" \
        TM_EXCLUSIONS_TMUX_RC="$rc_file" \
        TM_EXCLUSIONS_TMUX_BIN="$TMUX_BIN" \
        TM_EXCLUSIONS_TMUX_SOCK="$sock" \
        TM_EXCLUSIONS_TMUX_SESSION="$session" \
        TM_EXCLUSIONS_TMUX_DONE_MSG="$MSG_TMUX_DONE" \
        "$TMUX_BIN" -S "$sock" start-server \; set-option -gw remain-on-exit on \; \
        new-session -d -x "$term_cols" -y "$term_rows" -P -F '#{pane_id}' -s "$session" \
        'exec "$TM_EXCLUSIONS_TMUX_WRAPPER"')" || launch_rc=$?
    if [[ "$launch_rc" -ne 0 ]]; then
        log_error "${MSG_TMUX_FALLBACK}"
        tmux_cleanup
        return 1
    fi

    # From here on the inner run has started: never fall back to a normal run,
    # that would scan everything a second time. Every later failure is reported
    # and the inner status (or a failure) is propagated.
    #
    # The private server retains dead panes before starting the wrapper.
    # A failed probe can be transient; only a confirmed death closes the session.
    if [[ -n "$left_pane" ]]; then
        (
            local pane_state dead status signal signal_number
            while :; do
                if pane_state="$("$TMUX_BIN" -S "$sock" display-message -p -t "$left_pane" \
                    '#{pane_dead}|#{pane_dead_status}|#{pane_dead_signal}' 2>/dev/null)"; then
                    IFS='|' read -r dead status signal <<< "$pane_state"
                    [[ "$dead" = "1" ]] && break
                fi
                sleep 1
            done
            if [[ -z "$status" && -n "$signal" ]] &&
                signal_number="$(kill -l "$signal" 2>/dev/null)"; then
                case "$signal_number" in
                    ''|*[!0-9]*) ;;
                    *) status=$((128 + signal_number)) ;;
                esac
            fi
            case "$status" in
                ''|*[!0-9]*) ;;
                *) if [[ ! -s "$rc_file" ]]; then printf '%s' "$status" > "$rc_file" 2>/dev/null || true; fi ;;
            esac
            "$TMUX_BIN" -S "$sock" kill-session -t "$session" 2>/dev/null || true
        ) &
        TMUX_SUP_PID=$!
    fi

    # Log pane (bottom, full width): follow the debug log. A missing or closed pane costs
    # only the log view: the inner run keeps appending to the file and can
    # never block, so no fallback reader is needed.
    # shellcheck disable=SC2016  # the pane shell expands $TM_EXCLUSIONS_TMUX_LOG
    if ! "$TMUX_BIN" -S "$sock" split-window -d -t "$session" -v \
        'tail -n +1 -f -- "$TM_EXCLUSIONS_TMUX_LOG"' 2>/dev/null; then
        log_error "${MSG_TMUX_NO_PANE}"
    fi

    # Attach until the wrapper closes the session. The client runs in the
    # background (same process group, stdin re-opened on the terminal) so that
    # a signal interrupts `wait` and reaches the cleanup: a foreground
    # attach-session defers TERM until the user detaches. Re-attach on a plain
    # detach (Ctrl-b d) while the inner run is still going.
    local client_pid="" attach_rc=0
    # The terminal device of this run: a background command would otherwise
    # read /dev/null. tmux needs a read-write handle on that terminal: a plain
    # "<" reopen is read-only, and the client then attaches without ever
    # drawing the panes (no error, no output). "<>" opens it read-write, like
    # an inherited terminal. /dev/tty is deliberately not used as a fallback:
    # it is not this session's device and tmux 3.8 refuses it.
    local tty_dev="" attach_err="${TMP_DIR}/tmux_attach.err"
    tty_dev="$(tty 2>/dev/null)" || tty_dev=""
    case "$tty_dev" in /dev/*) ;; *) tty_dev="" ;; esac
    while :; do
        # Client stderr goes to a file, not /dev/null: a client that cannot
        # attach has to say why instead of leaving the screen blank.
        if [[ -n "$tty_dev" ]]; then
            "$TMUX_BIN" -S "$sock" attach-session -t "$session" \
                <>"$tty_dev" 2>"$attach_err" &
        else
            "$TMUX_BIN" -S "$sock" attach-session -t "$session" 2>"$attach_err" &
        fi
        client_pid=$!
        TMUX_CLIENT_PID="$client_pid"
        attach_rc=0
        wait "$client_pid" || attach_rc=$?
        TMUX_CLIENT_PID=""
        [[ -s "$rc_file" ]] && break
        if "$TMUX_BIN" -S "$sock" has-session -t "$session" 2>/dev/null; then
            [[ "$attach_rc" -eq 0 ]] && continue
            # The interface is gone while the run is still going: stop it and
            # report, rather than starting a second scan. The client's own
            # message explains a failed attach; it would otherwise stay in the
            # file unseen.
            if [[ -s "$attach_err" ]]; then
                log_error "$(head -n 1 "$attach_err" 2>/dev/null)"
            fi
            log_error "${MSG_TMUX_ATTACH_LOST}"
            tmux_cleanup
            TMUX_CHILD_RC=1
            return 0
        fi
        break
    done

    local child_rc=1
    if [[ -s "$rc_file" ]]; then
        child_rc="$(cat "$rc_file" 2>/dev/null || echo 1)"
        case "$child_rc" in ''|*[!0-9]*) child_rc=1 ;; esac
    else
        # The wrapper never wrote the inner status (attach-session returned
        # without it, or the session died early): assume failure and say so.
        child_rc=1
        log_error "${MSG_TMUX_NO_STATUS}"
    fi

    tmux_cleanup
    TMUX_CHILD_RC="$child_rc"
    return 0
}

on_signal() {
    local sig="$1"
    cleanup
    trap - "$sig" EXIT
    kill -s "$sig" "$$"
}

# True when a Time Machine mutation on this path needs `sudo tmutil … -p` (a
# fixed-path exclusion). The route follows the write permission, not the
# location: a path under $HOME, or one outside it that the user can write
# (/opt/homebrew/Cellar on Apple Silicon), takes the extended-attribute
# exclusion of plain `tmutil addexclusion`, with no sudo. `-w` is always true
# for root, so it tells nothing there: root keeps the fixed-path route outside
# $HOME. A path that no longer exists is not writable either, which keeps
# `--uninstall --force` on the fixed-path removal (an attribute needs the item).
path_needs_privilege() {
    local path="$1"
    path_under_home "$path" && return 1
    [[ "${EUID}" -ne 0 && -w "$path" ]] && return 1
    return 0
}

# Refresh sudo timestamp once before privileged tmutil calls (TTY may prompt)
sudo_prepare_for_path() {
    local path="$1"
    if ! path_needs_privilege "$path"; then
        return 0
    fi
    if [[ "${HAS_TMUTIL}" -eq 0 ]]; then
        return 0
    fi
    sudo_refresh
}

# Start the keepalive and refresh the sudo timestamp (TTY may prompt: sudo reads
# the password from the terminal, not from the loop's stdin). Returns 1 when the
# refresh fails; later paths then stop prompting (see sudo_usable).
sudo_refresh() {
    local err=""
    # After a policy refusal sudo is not asked again (see sudo_usable).
    [[ "${SUDO_POLICY_DENIED}" -eq 0 ]] || return 1
    sudo_keepalive_start
    if err="$(sudo -v 2>&1)"; then return 0; fi
    SUDO_PROMPT_FAILED=1
    if sudo_refused_by_policy "$err"; then
        # sudoers refuses this user before any tmutil call: same handling as a
        # refused tmutil (window fallback, or sudo's line as the error).
        sudo_policy_fallback || true
        SUDO_REFRESH_REFUSED=1
    fi
    return 1
}

# After sudo_refresh failed for a change ($1 = add|remove, $2 = path): returns 4
# when the refusal switched the run to the authorization window and the change
# was queued, 1 with sudo's refusal line in add_stderr / REMOVE_STDERR when no
# window can open (the first refused path only), 3 (Blocked) otherwise.
sudo_refresh_failed() {
    [[ "${SUDO_REFRESH_REFUSED}" -eq 1 ]] || return 3
    SUDO_REFRESH_REFUSED=0
    if [[ "${PRIV_ROUTE}" = admin-dialog ]]; then
        admin_queue_push "$1" "$2"
        return 4
    fi
    if [[ "$1" = add ]]; then add_stderr="$SUDO_REFUSAL_LINE"; else REMOVE_STDERR="$SUDO_REFUSAL_LINE"; fi
    return 1
}

# True when sudo can run without blocking: cached/passwordless credentials, or a
# terminal to prompt on (INTERACTIVE_TTY, decided once in main). False in
# non-interactive runs without them (cron, launchd, CI / smoke). Only `sudo -n`
# runs here, so dry-run can call it and never prompts.
sudo_usable() {
    # The authorization window is the prompt: nothing to check before it opens.
    [[ "${PRIV_ROUTE}" = admin-dialog ]] && return 0
    [[ "${SUDO_POLICY_DENIED}" -eq 0 ]] || return 1
    if sudo -n true 2>/dev/null; then
        return 0
    fi
    # `none` never prompts: only cached or passwordless sudo counts.
    [[ "${PRIV_ROUTE}" = none ]] && return 1
    if [[ "${INTERACTIVE_TTY}" -eq 1 && "${SUDO_PROMPT_FAILED}" -eq 0 ]]; then
        return 0
    fi
    return 1
}

# Pick how privileged tmutil calls get their rights, once per run (sets
# PRIV_ROUTE). TM_EXCLUSIONS_PRIV_ROUTE=auto|sudo|admin-dialog|none (default auto).
# auto keeps `sudo` (unchanged) for sudoers, non-interactive runs and sessions
# without a GUI, and picks `admin-dialog` only for an interactive user who is
# neither a sudoer nor an admin-group member, in a graphical (Aqua) session.
# `none` never prompts: only cached or passwordless sudo counts.
priv_route() {
    local want="${TM_EXCLUSIONS_PRIV_ROUTE:-auto}" user="${USER:-}"
    PRIV_ROUTE=sudo
    case "$want" in
        sudo|none) PRIV_ROUTE="$want"; return 0 ;;
        admin-dialog)
            if command -v osascript >/dev/null 2>&1; then PRIV_ROUTE=admin-dialog; fi
            return 0
            ;;
    esac
    [[ "${HAS_TMUTIL}" -eq 1 && "${INTERACTIVE_TTY}" -eq 1 ]] || return 0
    command -v osascript >/dev/null 2>&1 || return 0
    if sudo -n true 2>/dev/null; then return 0; fi
    [[ -n "$user" ]] || user="$(id -un 2>/dev/null)" || return 0
    if dseditgroup -o checkmember -m "$user" admin >/dev/null 2>&1; then return 0; fi
    [[ "$(launchctl managername 2>/dev/null)" = Aqua ]] || return 0
    PRIV_ROUTE=admin-dialog
}

# True when sudo's own message says the sudoers policy refuses the command for
# this user (not a sudoer, or a rule that does not cover tmutil), as opposed to
# a tmutil failure. $1 = the captured stderr. On a match, SUDO_REFUSAL_LINE
# holds sudo's refusal line (the part worth reporting, whatever warnings precede it).
SUDO_REFUSAL_LINE=""
sudo_refused_by_policy() {
    # Only sudo's own lines count: "Sorry, user X is not allowed to execute …",
    # "Sorry, user X may not run sudo …", "X is not allowed to run sudo on H.",
    # "X is not in the sudoers file[.]" with X a single word without "/". A
    # tmutil message that merely quotes a path with such words is no refusal.
    local line tok rest
    SUDO_REFUSAL_LINE=""
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in
            "Sorry, user "*" is not allowed to execute "*|"Sorry, user "*" may not run sudo "*)
                SUDO_REFUSAL_LINE="$line"; return 0 ;;
        esac
        tok="${line%% *}"
        case "$tok" in ''|*/*) continue ;; esac
        rest="${line#"$tok "}"
        case "$rest" in
            "is not allowed to run sudo on "*|"is not in the sudoers file"|"is not in the sudoers file."*)
                SUDO_REFUSAL_LINE="$line"; return 0 ;;
        esac
    done <<EOF
$1
EOF
    return 1
}

# After sudoers refused a privileged tmutil call: later paths must not retry it
# (SUDO_POLICY_DENIED blocks them in sudo_usable and sudo_refresh, even when
# `sudo -n true` still passes). Returns 0 after switching to
# the authorization window, which needs an auto route, an interactive run, a
# graphical session and osascript; returns 1 otherwise (explicit sudo/none route
# included: the user's choice is kept).
sudo_policy_fallback() {
    SUDO_PROMPT_FAILED=1
    SUDO_POLICY_DENIED=1
    # The credential refresh loop has nothing left to keep alive.
    sudo_keepalive_stop
    case "${TM_EXCLUSIONS_PRIV_ROUTE:-auto}" in auto) ;; *) return 1 ;; esac
    [[ "${INTERACTIVE_TTY}" -eq 1 ]] || return 1
    command -v osascript >/dev/null 2>&1 || return 1
    [[ "$(launchctl managername 2>/dev/null)" = Aqua ]] || return 1
    PRIV_ROUTE=admin-dialog
    return 0
}

# Queue one privileged change for the single authorization window (op: add or
# remove). process_path completes the entry (display path, size, rule context).
admin_queue_push() {
    local i
    ADMIN_Q_DUP=0
    # Same (op, target) already queued: counted once (admin_queue_complete and
    # the caller then skip it, like the sudo route's second, silent pass).
    for ((i = 0; i < ADMIN_Q_COUNT; i++)); do
        if [[ "${ADMIN_Q_OP[i]}" = "$1" && "${ADMIN_Q_TARGET[i]}" = "$2" ]]; then
            ADMIN_Q_DUP=1
            return 0
        fi
    done
    ADMIN_Q_OP[ADMIN_Q_COUNT]="$1"
    ADMIN_Q_TARGET[ADMIN_Q_COUNT]="$2"
    ADMIN_Q_COUNT=$((ADMIN_Q_COUNT + 1))
}

# Privileged paths need sudo + tmutil -p; skip when non-interactive and no cached sudo (CI / smoke).
privileged_tmutil_ok() {
    local path="$1"
    path_needs_privilege "$path" || return 0
    if [[ "${HAS_TMUTIL}" -eq 0 ]]; then
        return 0
    fi
    sudo_usable
}

# True when we would need sudo+tmutil for this path but cannot (non-interactive smoke/CI).
cannot_privileged_tmutil() {
    local path="$1"
    [[ "${HAS_TMUTIL}" -eq 1 ]] || return 1
    path_needs_privilege "$path" || return 1
    privileged_tmutil_ok "$path" && return 1
    return 0
}

# Bundle payloads can look like caches. Uninstall still needs to reach them.
# A real bundle has <x>.app/Contents/Info.plist; a folder that is only named
# *.app (a domain-named repository) is not one. Match ".app" and "Contents"
# without regard to case, as on a typical macOS volume.
pattern_in_app_bundle() {
    [[ "$MODE" != uninstall ]] || return 1
    case "$1" in
        *.[aA][pP][pP]/[Cc][Oo][Nn][Tt][Ee][Nn][Tt][Ss]/*) ;;
        *) return 1 ;;
    esac
    local d="${1%/*}" contents
    while [[ -n "$d" && "$d" != / ]]; do
        case "$d" in
            *.[aA][pP][pP])
                # The same bundle must hold the path and the plist: a nested
                # *.app without a plist does not borrow its parent's.
                case "$1" in
                    "$d/"[Cc][Oo][Nn][Tt][Ee][Nn][Tt][Ss]/*)
                        contents="${1#"$d/"}"
                        [[ -f "$d/${contents%%/*}/Info.plist" ]] && return 0 ;;
                esac ;;
        esac
        d="${d%/*}"
    done
    return 1
}

# Return 2 for a bundle match, which has its own report and trace reason.
pattern_match_allowed() {
    local pat="$1"
    local dir="$2"
    if pattern_in_app_bundle "$dir"; then return 2; fi
    local parent
    parent="$(dirname "$dir")"

    case "$pat" in
        target)
            if [[ -f "${parent}/Cargo.toml" \
                || -f "${parent}/pom.xml" \
                || -f "${parent}/build.gradle" \
                || -f "${parent}/build.gradle.kts" ]]; then
                return 0
            fi
            return 1
            ;;
        worktrees)
            case "$dir" in
                */.git/worktrees|*/.git/worktrees/*|*/.cursor/*) return 0 ;;
            esac
            if [[ -f "${parent}/HEAD" && ( -d "${parent}/worktrees" || -f "${parent}/commondir" ) ]]; then
                return 0
            fi
            return 1
            ;;
        site-packages)
            # Allow only the canonical Python install shape:
            # .../lib/pythonX.Y/site-packages (pip's output dir, always
            # regenerable). Common matches: ~/.<tool>/lib/python3.14/...,
            # /opt/homebrew/lib/python3.X/..., ~/.pyenv/versions/.../lib/...
            # The lib/ grandparent guard rejects bare <tool>/pythonX/site-packages
            # layouts that would match by parent name alone.
            local grandparent
            grandparent="${parent%/*}"
            case "${parent##*/}" in
                python[0-9]*)
                    case "${grandparent##*/}" in
                        lib) return 0 ;;
                    esac
                    ;;
            esac
            return 1
            ;;
        .gradle)
            # Earlier versions excluded every match: --uninstall must still
            # reach them (removing an exclusion never loses data).
            [[ "${MODE}" = "uninstall" ]] && return 0
            # The Gradle user home holds gradle.properties (signing
            # credentials, tokens) and init.d scripts; its caches/ and
            # wrapper/ are covered by static rules. Never the whole tree,
            # even when $HOME itself is a Gradle project.
            [[ "$dir" = "${HOME}/.gradle" ]] && return 1
            # Project-level Gradle cache only: it sits next to a build or
            # settings script, or the wrapper.
            if [[ -f "${parent}/settings.gradle" \
                || -f "${parent}/settings.gradle.kts" \
                || -f "${parent}/build.gradle" \
                || -f "${parent}/build.gradle.kts" \
                || -f "${parent}/gradlew" ]]; then
                return 0
            fi
            return 1
            ;;
        venv|virtualenv)
            # These names collide with real source trees (CPython's Lib/venv,
            # the virtualenv package, the oh-my-zsh `virtualenv` plugin). A
            # real environment has pyvenv.cfg (venv, virtualenv >= 20) or
            # bin/activate (legacy virtualenv). Earlier versions excluded
            # every match, so --uninstall still reaches the look-alikes.
            [[ "${MODE}" = "uninstall" ]] && return 0
            if [[ -f "${dir}/pyvenv.cfg" || -f "${dir}/bin/activate" ]]; then
                return 0
            fi
            return 1
            ;;
        Pods)
            # CocoaPods installs next to the Podfile; a bare "Pods" folder
            # elsewhere is someone's data. Earlier versions excluded every
            # match, so --uninstall still reaches them.
            [[ "${MODE}" = "uninstall" ]] && return 0
            if [[ -f "${parent}/Podfile" || -f "${parent}/Podfile.lock" ]]; then
                return 0
            fi
            return 1
            ;;
        .output)
            # Nuxt / Nitro build output sits at the root of a JS project. The
            # name alone is too generic, and a package.json only proves an npm
            # project, which may keep user data under .output: require the
            # Nitro build marker. Earlier versions excluded every match, so
            # --uninstall still reaches them.
            [[ "${MODE}" = "uninstall" ]] && return 0
            if [[ -f "${dir}/nitro.json" ]]; then
                return 0
            fi
            return 1
            ;;
        _build)
            # Uninstall can remove a previous exclusion after markers disappear.
            [[ "${MODE}" = "uninstall" ]] && return 0
            [[ -f "${parent}/mix.exs" ]]
            ;;
        deps)
            [[ "${MODE}" = "uninstall" ]] && return 0
            [[ -f "${parent}/mix.exs" && -f "${parent}/mix.lock" ]]
            ;;
        CMakeFiles)
            [[ "${MODE}" = "uninstall" ]] && return 0
            [[ -f "${parent}/CMakeCache.txt" ]]
            ;;
        .dart_tool)
            [[ "${MODE}" = "uninstall" ]] && return 0
            [[ -f "${parent}/pubspec.yaml" && -f "${dir}/package_config.json" ]]
            ;;
        .zig-cache|zig-out)
            [[ "${MODE}" = "uninstall" ]] && return 0
            [[ -f "${parent}/build.zig" ]]
            ;;
        elm-stuff)
            [[ "${MODE}" = "uninstall" ]] && return 0
            [[ -f "${parent}/elm.json" ]]
            ;;
        .godot)
            [[ "${MODE}" = "uninstall" ]] && return 0
            [[ -f "${parent}/project.godot" ]]
            ;;
        *)
            return 0
            ;;
    esac
}

resolve_default_conf() {
    local script_dir candidate

    if [[ -n "${TM_EXCLUSIONS_DEFAULT_CONF:-}" ]]; then
        echo "${TM_EXCLUSIONS_DEFAULT_CONF}"
        return 0
    fi

    script_dir="$(resolve_script_dir)"
    for candidate in \
        "${script_dir}/config/default.conf" \
        "${script_dir}/../share/tm-exclusions/default.conf" \
        "/usr/local/share/tm-exclusions/default.conf" \
        "/opt/homebrew/share/tm-exclusions/default.conf" \
        "/usr/share/tm-exclusions/default.conf"
    do
        if [[ -f "${candidate}" ]]; then
            echo "${candidate}"
            return 0
        fi
    done

    echo "${script_dir}/config/default.conf"
}

# Detect language from environment or override
detect_language() {
    local loc=""

    if [[ -n "${LANG_OVERRIDE}" ]]; then
        case "${LANG_OVERRIDE}" in
            en|fr) CURRENT_LANG="${LANG_OVERRIDE}" ;;
            *) CURRENT_LANG="en" ;;
        esac
    else
        if [[ -n "${LC_ALL:-}" ]]; then
            loc="${LC_ALL}"
        elif [[ -n "${LC_MESSAGES:-}" ]]; then
            loc="${LC_MESSAGES}"
        elif [[ -n "${LC_CTYPE:-}" ]]; then
            loc="${LC_CTYPE}"
        elif [[ -n "${LANG:-}" ]]; then
            loc="${LANG}"
        fi
        if [[ "${loc}" == fr* ]]; then
            CURRENT_LANG="fr"
        else
            CURRENT_LANG="en"
        fi
    fi

    load_i18n "${CURRENT_LANG}"
}

# Check if running on macOS with tmutil available
HAS_TMUTIL=0
check_environment() {
    if [[ "$(uname -s 2>/dev/null)" != "Darwin" ]]; then
        log_error "${MSG_ERROR_NOT_MACOS}"
    fi
    if command -v tmutil >/dev/null 2>&1; then
        HAS_TMUTIL=1
    else
        log_error "${MSG_ERROR_NO_TMUTIL}"
    fi
}

# ---------------------------------------------------------------------------
# tmutil wrappers (mockable for testing / non-macOS)
# ---------------------------------------------------------------------------
# Parallel status prefetch. One `tmutil isexcluded` costs 0.07-0.15 s (an XPC
# round trip to the Time Machine daemon, slower while a backup runs), and a run
# checks around a thousand paths. Reading a status is side-effect free, so the
# candidate list is read once with several tmutil processes, then every decision
# finds its answer in STATUS_CACHE instead of paying the round trip again.
# Writes (addexclusion/removeexclusion) stay one at a time, in order.
# TM_EXCLUSIONS_STATUS_JOBS caps the parallelism (1 = sequential).
STATUS_JOBS="${TM_EXCLUSIONS_STATUS_JOBS:-4}"
STATUS_CACHE=""

# Read the status of every path listed in $1 (one per line) in parallel and
# store "<path><TAB><0|1|2>" in STATUS_CACHE. A path whose status cannot be read
# records 2, the same value tm_is_excluded returns on failure. Any failure
# leaves STATUS_CACHE empty, so callers keep the one-call-per-path behaviour.
status_prefetch_file() {
    [[ "${HAS_TMUTIL}" -eq 1 ]] || return 0
    ensure_tmp_dir || return 0
    local list="$1" out="${TMP_DIR}/status.prefetch" helper="${TMP_DIR}/status_prefetch.sh"
    local jobs="$STATUS_JOBS" count=0
    [[ -n "${list}" && -s "${list}" ]] || return 0
    case "$jobs" in ''|*[!0-9]*|0) jobs=4 ;; esac
    count="$(wc -l < "$list" 2>/dev/null)"
    count="${count//[[:space:]]/}"
    [[ -n "$count" && "$count" -gt 0 ]] || return 0
    cat > "$helper" <<'PREFETCH'
#!/bin/sh
rc=0
result="$(tmutil isexcluded "$1" 2>/dev/null)" || rc=$?
if [ "$rc" -ne 0 ]; then
    printf '%s	2
' "$1"
    exit 0
fi
case "$result" in
    "[Excluded]"[[:blank:]]*) printf '%s	0
' "$1" ;;
    "[Included]"[[:blank:]]*) printf '%s	1
' "$1" ;;
    *) printf '%s	2
' "$1" ;;
esac
PREFETCH
    chmod +x "$helper" 2>/dev/null || return 0
    : > "$out" 2>/dev/null || return 0
    if [[ "${UI}" -eq 1 ]]; then start_activity "${MSG_UI_CHECK} ${count}"; fi
    if ! tr '\n' '\0' < "$list" | xargs -0 -n 1 -P "$jobs" "$helper" >> "$out" 2>/dev/null; then
        : > "$out"
        if [[ "${UI}" -eq 1 ]]; then clear_progress; fi
        return 0
    fi
    if [[ "${UI}" -eq 1 ]]; then clear_progress; fi
    [[ -s "$out" ]] || return 0
    STATUS_CACHE="$out"
    return 0
}

# Fill <list> (arg 1) with the existing, listable paths of the newline list in
# arg 2. A name with a newline cannot travel in this file at all (the scan skips
# those paths too), so it keeps the one-call-per-path fallback.
status_prefetch_list() {
    local list="$1" paths="$2" p
    ensure_tmp_dir || return 1
    : > "$list" || return 1
    while IFS= read -r p; do
        [[ -n "$p" && -e "$p" ]] || continue
        case "$p" in *$'\n'*) continue ;; esac
        printf '%s\n' "$p" >> "$list"
    done <<EOF
${paths}
EOF
    return 0
}

# Drop the status cache: later phases (verification, migration) must read the
# real status again, since the writes of the processed paths changed it.
status_prefetch_reset() {
    STATUS_CACHE=""
    return 0
}

# Read one status from tmutil, never from STATUS_CACHE: 0 = excluded,
# 1 = included, 2 = unknown. `tmutil isexcluded` answers [Excluded] for both
# kinds of exclusion (the extended attribute on the item and the fixed-path
# entry set with `-p`), so callers need no per-kind lookup.
tm_read_status() {
    local path="$1" result=""
    result="$(tmutil isexcluded "$path" 2>/dev/null)" || return 2
    case "$result" in
        "[Excluded]"[[:blank:]]*) return 0 ;;
        "[Included]"[[:blank:]]*) return 1 ;;
        *) return 2 ;;
    esac
}

tm_is_excluded() {
    local path="$1" cached=""
    if [[ -n "${STATUS_CACHE:-}" && -s "${STATUS_CACHE}" ]]; then
        # The path travels through ENVIRON (`awk -v` would interpret escapes such
        # as \141) and is compared byte for byte with everything before the
        # final TAB + status: a name that itself holds a TAB cannot match its
        # neighbour. LC_ALL=C keeps length/substr on bytes.
        cached="$(TMX_CACHE_PATH="$path" LC_ALL=C awk '
            BEGIN { p = ENVIRON["TMX_CACHE_PATH"] }
            {
                n = length($0)
                if (n < 3 || substr($0, n - 1, 1) != "\t") next
                if (substr($0, 1, n - 2) == p) { print substr($0, n); exit }
            }' "$STATUS_CACHE" 2>/dev/null)"
        case "$cached" in
            0) return 0 ;;
            1) return 1 ;;
            2) return 2 ;;
        esac
    fi
    if [[ "${HAS_TMUTIL}" -eq 1 ]]; then
        tm_read_status "$path"
    else
        # Simulation: never excluded
        return 1
    fi
}

# True when an ancestor is excluded (0), false when none is (1), unknown
# when its status cannot be read (2). The parent's status covers the chain.
tm_parent_excluded() {
    local path="${1%/}" parent
    [[ -n "$path" ]] || return 1
    parent="$(dirname "$path")"
    [[ "$parent" != "$path" ]] || return 1
    tm_read_status "$parent"
}

tm_link_target() {
    local target="${1%/}" link n=0
    while [[ -L "$target" ]]; do
        [[ "$n" -lt 40 ]] || return 1
        n=$((n + 1))
        link="$(readlink "$target")" || return 1
        case "$link" in
            /*) target="$link" ;;
            *) target="$(dirname "$target")/$link" ;;
        esac
        while [[ "$target" != / && "$target" == */ ]]; do
            target="${target%/}"
        done
    done
    printf '%s\n' "$target"
}

# Returns 0 when the exclusion is added, 1 on failure, 3 when the addition
# needs sudo and sudo cannot run without blocking, 4 when it was queued for the
# admin authorization window (see admin_dialog_flush). Each tmutil call leaves its
# stderr in process_path's add_stderr (stdout and status are preserved); when
# the fixed-path fallback runs, its message replaces the first call's.
tm_add_exclusion() {
    local path="$1" refresh_rc=0
    add_stderr=""
    if [[ "${HAS_TMUTIL}" -eq 1 ]]; then
        if ! path_needs_privilege "$path"; then
            trace_event TMUTIL "addexclusion $path"
            { add_stderr="$(tmutil addexclusion "$path" 2>&1 >&3)"; } 3>&1 && return 0
            path_under_home "$path" && return 1
            # Writable by `-w`, yet the attribute cannot be set (ACL, SIP, an
            # admin-group quirk): fall back to the fixed-path route.
            if [[ "${PRIV_ROUTE}" = admin-dialog ]]; then
                admin_queue_push add "$path"
                return 4
            fi
            sudo_usable || return 3
            sudo_refresh || { refresh_rc=0; sudo_refresh_failed add "$path" || refresh_rc=$?; return "$refresh_rc"; }
        else
            if ! privileged_tmutil_ok "$path"; then
                return 3
            fi
            if [[ "${PRIV_ROUTE}" = admin-dialog ]]; then
                admin_queue_push add "$path"
                return 4
            fi
            sudo_prepare_for_path "$path" || { refresh_rc=0; sudo_refresh_failed add "$path" || refresh_rc=$?; return "$refresh_rc"; }
        fi
        trace_event TMUTIL "sudo addexclusion -p $path"
        local add_rc=0
        { add_stderr="$(sudo tmutil addexclusion -p "$path" 2>&1 >&3)"; } 3>&1 || add_rc=$?
        if [[ "$add_rc" -ne 0 ]] && sudo_refused_by_policy "$add_stderr"; then
            # sudoers refuses this command for this user: do not repeat it for
            # every path. Use the authorization window when possible.
            if sudo_policy_fallback; then
                admin_queue_push add "$path"
                return 4
            fi
            # No window: this path reports sudo's own refusal line (not the
            # warnings before it) as an error, the following ones are blocked
            # without another attempt.
            add_stderr="$SUDO_REFUSAL_LINE"
        fi
        return "$add_rc"
    else
        trace_event TMUTIL "addexclusion $path (simulated)"
        return 0
    fi
}

# Verify a successful fixed-path removal. If the parent is excluded, tmutil
# cannot verify the fixed-path entry independently of inheritance. Trust the
# removal's exit status in that case, and check for a remaining sticky exclusion.
tm_verify_fixed_removal() {
    local path="$1" attrs
    tm_read_status "$path"
    case "$?" in
        1) return 0 ;;
        2) return 1 ;;
    esac
    tm_parent_excluded "$path" || return 1
    attrs="$(xattr "$path" 2>/dev/null)" || return 1
    case $'\n'"$attrs"$'\n' in
        *$'\ncom.apple.metadata:com_apple_backup_excludeItem\n'*) return 1 ;;
    esac
    return 0
}

# Returns 0 when the exclusion is removed, 1 on failure, 3 when sudo is
# unavailable, 4 when it was queued for the admin authorization window.
tm_remove_exclusion() {
    local path="$1" refresh_rc=0 target rc=0 plain=0 target_status=1
    REMOVE_STDERR=""
    if [[ "${HAS_TMUTIL}" -ne 1 ]]; then
        trace_event TMUTIL "removeexclusion $path (simulated)"
        return 0
    fi
    if path_under_home "$path"; then
        trace_event TMUTIL "removeexclusion $path"
        tmutil removeexclusion "$path" 2>/dev/null
        return $?
    fi
    if ! path_needs_privilege "$path"; then
        plain=1
        trace_event TMUTIL "removeexclusion $path"
        tmutil removeexclusion "$path" 2>/dev/null || rc=$?
    fi

    # Check the target before using the lexical parent to infer inheritance.
    # An excluded target is the path for the fixed-path decision and removal.
    if [[ -L "${path%/}" && -e "$path" ]]; then
        target="$(tm_link_target "$path")" || return 1
        target_status=0
        tm_read_status "$target" || target_status=$?
        case "$target_status" in
            0) path="$target" ;;
            2) return 1 ;;
        esac
    fi
    if [[ "$plain" -eq 1 ]]; then
        if [[ "$target_status" -ne 0 ]] && ! tm_read_status "$path"; then
            return "$rc"
        fi
        # An excluded or unreadable parent can account for the status. Only
        # try the privileged fallback when the parent is known to be included.
        tm_parent_excluded "$path"
        case "$?" in
            0|2) return "$rc" ;;
        esac
    fi
    if [[ "${PRIV_ROUTE}" = admin-dialog ]]; then
        admin_queue_push remove "$path"
        return 4
    fi
    sudo_usable || return 3
    sudo_refresh || { refresh_rc=0; sudo_refresh_failed remove "$path" || refresh_rc=$?; return "$refresh_rc"; }
    trace_event TMUTIL "sudo removeexclusion -p $path"
    local rm_err="" rm_rc=0
    rm_err="$(sudo tmutil removeexclusion -p "$path" 2>&1 >/dev/null)" || rm_rc=$?
    if [[ "$rm_rc" -ne 0 ]]; then
        if sudo_refused_by_policy "$rm_err"; then
            if sudo_policy_fallback; then
                admin_queue_push remove "$path"
                return 4
            fi
            rm_err="$SUDO_REFUSAL_LINE"
        fi
        REMOVE_STDERR="$rm_err"
        return 1
    fi
    tm_verify_fixed_removal "$path"
}

# ---------------------------------------------------------------------------
# Config loading
# ---------------------------------------------------------------------------
# Append one path to CONF_PATHS (newline-delimited).
append_conf_path() {
    local p="$1"
    [[ -z "$p" ]] && return 0
    CONF_RULES+="path|${p}|${RULE_CATEGORY}|${RULE_CONTEXT}
"
    if [[ -z "${CONF_PATHS}" ]]; then
        CONF_PATHS="${p}"
    else
        CONF_PATHS+=$'\n'"${p}"
    fi
}

# Append a path-rule target. Glob metacharacters (* ? [) are expanded against
# the filesystem at load time so versioned folders such as
# JetBrains/*/plugins resolve to concrete directories. Unmatched globs are
# dropped — a literal '*' must never be passed to tmutil.
append_conf_path_target() {
    local target="$1"
    case "$target" in
        *'*'*|*'?'*|*'['*)
            local glob_out glob_match
            glob_out="$(compgen -G "$target" || true)"
            [[ -z "$glob_out" ]] && return 0
            while IFS= read -r glob_match; do
                [[ -z "$glob_match" ]] && continue
                append_conf_path "$glob_match"
            done <<EOF
${glob_out}
EOF
            ;;
        *)
            append_conf_path "$target"
            ;;
    esac
}

# Category name from a `#@<Name>` marker line: surrounding whitespace is trimmed
# and control characters / `|` (the CONF_RULES delimiter) are neutralized.
parse_category_marker() {
    local name="${1#\#@}"
    name="${name//[[:cntrl:]]/ }"
    name="${name//|//}"
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
    printf '%s' "$name"
}

# Keep the target syntax in sync with scripts/check-conf.sh.
valid_pattern_if_rule() {
    [[ -n "$2" && "$2" != *$'\r'* ]] || return 1
    case "$1" in
        */*/*|./*|../*|*/.|*/..|*$'\t'*|*$'\r'*) return 1 ;;
        ?*/?*) return 0 ;;
    esac
    return 1
}

parse_config_file() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        return 0
    fi

    # Each file starts in the default category: a `#@` section never leaks from
    # default.conf into custom.conf, so rules there are never mislabeled (#46).
    RULE_CATEGORY=""
    local line_num=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_num=$((line_num + 1))
        # Skip empty lines and comments; `#@<Name>` starts a category section
        case "$line" in
            "#@"*) RULE_CATEGORY="$(parse_category_marker "$line")"; continue ;;
            ""|\#*) continue ;;
        esac

        # Parse type|target|reason
        local entry_type entry_target entry_reason
        entry_type="${line%%|*}"
        local rest="${line#*|}"
        entry_target="${rest%%|*}"
        # No third field (`setting|report_path`) must not reuse the key as the value.
        if [[ "$rest" != *'|'* ]]; then
            entry_reason=""
        else
            entry_reason="${rest#*|}"
        fi

        # Validate the raw target before expansion: a typo such as
        # `$HOMEE/VMs` or `~other` would otherwise expand into a real absolute
        # path and silently protect the wrong tree.
        # shellcheck disable=SC2088,SC2016
        case "$entry_target" in
            /*|\~|\~/*|\$HOME|\$HOME/*) ;;
            *)
                if [[ "$entry_type" = keep ]]; then
                    RULE_CONTEXT="${file}:${line_num} | ${entry_type}|${entry_target} | ${entry_reason}"
                    record_error "$MSG_INVALID_KEEP ${file}:${line_num}"
                    continue
                fi
                ;;
        esac

        local home_token="\$HOME"
        # Both halves of a pattern-if target are literal basename globs.
        if [[ "$entry_type" != pattern-if ]]; then
            case "$entry_target" in
                "~"*) entry_target="${HOME}${entry_target#\~}" ;;
            esac
            entry_target="${entry_target//${home_token}/$HOME}"
        fi

        RULE_CONTEXT="${file}:${line_num} | ${entry_type}|${entry_target} | ${entry_reason}"
        case "$entry_type" in
            keep)
                if [[ "$entry_target" != /* || "$entry_target" == *$'\t'* ]]; then
                    record_error "$MSG_INVALID_KEEP ${file}:${line_num}"
                    continue
                fi
                local keep_path
                if ! keep_path="$(normalize_path "$entry_target")"; then
                    record_error "$MSG_INVALID_KEEP ${file}:${line_num}"
                    continue
                fi
                CONF_KEEPS="${CONF_KEEPS}${keep_path}
"
                CONF_RULES="${CONF_RULES}keep|${keep_path}|${RULE_CATEGORY}|${RULE_CONTEXT}
"
                ;;
            path)
                append_conf_path_target "$entry_target"
                ;;
            pattern|pattern-if)
                local scan_pattern="$entry_target"
                if [[ "$entry_type" = pattern-if ]]; then
                    if ! valid_pattern_if_rule "$entry_target" "$entry_reason"; then
                        record_error "$MSG_INVALID_PATTERN_IF ${file}:${line_num}"
                        continue
                    fi
                    scan_pattern="pattern-if|${entry_target}"
                fi
                CONF_RULES="${CONF_RULES}${entry_type}|${entry_target}|${RULE_CATEGORY}|${RULE_CONTEXT}
"
                CONF_PATTERNS="${CONF_PATTERNS}${CONF_PATTERNS:+$'\n'}${scan_pattern}"
                ;;
            prune)
                # Keep literal names for find -path; directory separators at
                # the end do not change the zone, including the root itself.
                while [[ "$entry_target" == ?*/ ]]; do entry_target="${entry_target%/}"; done
                local prune_rule="prune|${entry_target}|${RULE_CATEGORY}|${RULE_CONTEXT}
"
                CONF_RULES="${CONF_RULES}${prune_rule}"
                CONF_PRUNE_RULES="${CONF_PRUNE_RULES}${prune_rule}"
                if [[ -z "${CONF_PRUNES}" ]]; then
                    CONF_PRUNES="${entry_target}"
                else
                    CONF_PRUNES="${CONF_PRUNES}
${entry_target}"
                fi
                ;;
            setting)
                # Preferences (not Time Machine rules). Last occurrence wins.
                # Keys live in the target field; values in the reason field.
                case "$entry_target" in
                    report_path)
                        if [[ -z "$entry_reason" ]]; then
                            log_error "${MSG_ERROR_EMPTY_REPORT_PATH} ${file}:${line_num}"
                        else
                            case "$entry_reason" in
                                "~"*) entry_reason="${HOME}${entry_reason#\~}" ;;
                            esac
                            entry_reason="${entry_reason//${home_token}/$HOME}"
                            CONF_REPORT_PATH="$entry_reason"
                        fi
                        ;;
                    scan_images)
                        case "$entry_reason" in
                            true|1|yes) CONF_SCAN_IMAGES=1 ;;
                            false|0|no) CONF_SCAN_IMAGES=0 ;;
                            *) record_error "$MSG_INVALID_IMAGES ${file}:${line_num}" ;;
                        esac
                        ;;
                    inventory)
                        case "$entry_reason" in
                            true|1|yes) CONF_INVENTORY=1 ;;
                            false|0|no) CONF_INVENTORY=0 ;;
                            *)
                                log_error "${MSG_ERROR_INVALID_INVENTORY} '${entry_reason}' at ${file}:${line_num} ${MSG_ERROR_INVALID_DESKTOP_REPORT_HINT}"
                                ;;
                        esac
                        ;;
                    desktop_report)
                        case "$entry_reason" in
                            true|1|yes)
                                CONF_DESKTOP_REPORT=1
                                ;;
                            false|0|no)
                                CONF_DESKTOP_REPORT=0
                                ;;
                            *)
                                log_error "${MSG_ERROR_INVALID_DESKTOP_REPORT} '${entry_reason}' at ${file}:${line_num} ${MSG_ERROR_INVALID_DESKTOP_REPORT_HINT}"
                                ;;
                        esac
                        ;;
                    *)
                        log_error "${MSG_ERROR_UNKNOWN_SETTING} '${entry_target}' at ${file}:${line_num}"
                        ;;
                esac
                ;;
            *)
                log_error "Warning: Unknown config entry type '${entry_type}' at ${file}:${line_num}"
                ;;
        esac
    done < "$file"
    RULE_CATEGORY=""
}

load_config() {
    CONF_PATHS=""
    CONF_PATTERNS=""
    CONF_PRUNES=""
    CONF_KEEPS=""
    CONF_RULES=""
    CONF_PRUNE_RULES=""
    CONF_SCAN_IMAGES=0
    CONF_REPORT_PATH=""
    CONF_DESKTOP_REPORT=0
    CONF_INVENTORY=0

    # The default catalog is required, even on a first run without custom rules.
    local default_conf
    default_conf="$(resolve_default_conf)"
    if [[ -f "$default_conf" && -r "$default_conf" ]]; then
        parse_config_file "$default_conf"
    else
        record_error "$MSG_DEFAULT_CONF_UNREADABLE $default_conf"
    fi
    # Merge custom config (path/pattern/prune append; setting last-wins)
    parse_config_file "${CUSTOM_CONF}"
    # Extra config last: rules are additive; settings override earlier files.
    # Users point TM_EXCLUSIONS_EXTRA_CONF to an additional config file.
    if [[ -n "${TM_EXCLUSIONS_EXTRA_CONF:-}" ]]; then
        if [[ -f "${TM_EXCLUSIONS_EXTRA_CONF}" && -r "${TM_EXCLUSIONS_EXTRA_CONF}" ]]; then
            parse_config_file "${TM_EXCLUSIONS_EXTRA_CONF}"
        else
            log_error "Warning: TM_EXCLUSIONS_EXTRA_CONF is set but file is missing or unreadable: ${TM_EXCLUSIONS_EXTRA_CONF}"
        fi
    fi

    RULE_CONTEXT=""
    RULE_CATEGORY=""

    # Derive .bak / .old prune entries from every static path rule so that
    # shadow copies (e.g. ~/.bun.bak from a Bun reinstall) are silently skipped
    # during the dynamic scan without requiring explicit catalog entries.
    # Only path| entries are processed — pattern| and prune| are excluded.
    # Skipped in uninstall mode so prior exclusions under shadow trees can be cleaned up.
    if [[ "${MODE}" != "uninstall" ]]; then
        derive_bak_old_prunes
    fi
}

# For every static 'path' catalog entry P, append P.bak and P.old to
# CONF_PRUNES (if not already present).  These auto-derived prunes only
# affect is_pruned() / scan_dynamic_patterns(); apply_static_paths() is
# not changed — .bak/.old paths are never passed to tmutil addexclusion.
derive_bak_old_prunes() {
    [[ -z "${CONF_PATHS}" ]] && return 0
    local p clean_p suffix new_entries=""
    while IFS= read -r p; do
        [[ -z "$p" ]] && continue
        clean_p="${p%/}"
        for suffix in .bak .old; do
            new_entries="${new_entries}${clean_p}${suffix}
"
        done
    done <<EOF
$(printf '%s\n' "${CONF_PATHS}")
EOF

    # Append and deduplicate once using awk (Bash 3.2 compatible)
    CONF_PRUNES=$(printf '%s\n%s' "${CONF_PRUNES}" "${new_entries}" | awk 'NF && !seen[$0]++')
}

# ---------------------------------------------------------------------------
# Config management commands
# ---------------------------------------------------------------------------
# Status: 0 = created, 1 = already there, 2 = could not be written (read-only
# or missing parent directory). The shell's own redirection error is silenced:
# callers report the failure with MSG_CONFIG_CREATE_FAILED.
write_custom_config_if_absent() {
    if [[ -f "${CUSTOM_CONF}" ]]; then
        return 1
    fi
    cat 2>/dev/null > "${CUSTOM_CONF}" << 'CONF_EOF'
# tm-exclusions custom configuration
# Format: type|target|reason
# Types: path (static path), pattern (directory name for scan), prune (skip during scan)
#        pattern-if (sibling file glob/directory name glob)
#        keep (protect a path and descendants from exclusion)
#        setting (preferences: report_path, desktop_report, scan_images, inventory)
#
# Sections: a line starting with "#@" (e.g. "#@MyCategory") groups the rules
# below it under that name in console output and in the report. Rules before
# any marker are "Uncategorized"; rules added with --add are appended at the
# end of the file, so they join the last section.
#
# Examples:
# path|~/MyLargeDataset|Large dataset not needed in backup
# pattern|.myframework_cache|Framework cache directories
# pattern-if|meson.build/meson-out-*|Meson build output
# prune|~/Archive|Skip dynamic matches in archive directory
# keep|~/VMs|Keep VM data in backups
# setting|scan_images|false
# setting|report_path|~/Documents/tm-exclusions-last.txt
# setting|desktop_report|true
# setting|inventory|true
CONF_EOF
    # The heredoc redirection above is the command's only failure point.
    [[ -f "${CUSTOM_CONF}" ]] || return 2
    return 0
}

# First-run helper for regular runs: a config file that cannot be created (for
# example a read-only HOME) is reported but never stops the run, which only
# needs the built-in catalog.
ensure_custom_conf_exists() {
    local rc=0
    mkdir -p "${CUSTOM_CONF_DIR}" 2>/dev/null || true
    write_custom_config_if_absent || rc=$?
    case "$rc" in
        0) log_info "${MSG_CONFIG_AUTO_CREATED} ${CUSTOM_CONF}" ;;
        2) log_error "${MSG_CONFIG_CREATE_FAILED} ${CUSTOM_CONF}" ;;
    esac
}

cmd_config_init() {
    if [[ -d "${CUSTOM_CONF_DIR}" ]]; then
        log_info "${MSG_CONFIG_EXISTS} ${CUSTOM_CONF_DIR}"
    elif mkdir -p "${CUSTOM_CONF_DIR}" 2>/dev/null; then
        log_info "${MSG_CONFIG_CREATED} ${CUSTOM_CONF_DIR}"
    else
        log_error "${MSG_CONFIG_CREATE_FAILED} ${CUSTOM_CONF_DIR}"
        exit 1
    fi
    local rc=0
    write_custom_config_if_absent || rc=$?
    if [[ "$rc" -eq 2 ]]; then
        log_error "${MSG_CONFIG_CREATE_FAILED} ${CUSTOM_CONF}"
        exit 1
    fi
}

cmd_config_add() {
    local entry_type="$1"
    local entry_path="$2"
    local entry_reason="$3"

    case "${entry_type}" in
        path|pattern|pattern-if|prune|keep) ;;
        *)
            log_error "${MSG_ERROR_INVALID_TYPE}"
            exit 1
            ;;
    esac

    if [[ ! -f "${CUSTOM_CONF}" ]]; then
        log_error "${MSG_CONFIG_NO_FILE}"
        exit 1
    fi

    if [[ "$entry_path$entry_reason" == *$'\n'* || "$entry_path" == *'|'* || "$entry_path" == *$'\t'* ]]; then
        log_error "$MSG_INVALID_RULE"
        exit 1
    fi
    if [[ -z "$entry_path" ]]; then
        log_error "$MSG_ERROR_EMPTY_TARGET"
        exit 1
    fi
    if [[ "$entry_type" = pattern && "$entry_path" == */* ]]; then
        log_error "$MSG_ERROR_PATTERN_SLASH"
        exit 1
    fi
    if [[ "$entry_type" = pattern-if ]] && ! valid_pattern_if_rule "$entry_path" "$entry_reason"; then
        log_error "$MSG_INVALID_PATTERN_IF"
        exit 1
    fi
    # Literal config placeholders are expanded when loading.
    # shellcheck disable=SC2088,SC2016
    if [[ "$entry_type" = keep && "$entry_path" != /* && "$entry_path" != '~' && "$entry_path" != '~/'* && "$entry_path" != '$HOME' && "$entry_path" != '$HOME/'* ]]; then
        log_error "$MSG_INVALID_KEEP"
        exit 1
    fi
    local line rest
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            \#*) continue ;;
            *'|'*) ;;
            *) continue ;;
        esac
        rest="${line#*|}"
        if [[ "${line%%|*}" = "$entry_type" && "${rest%%|*}" = "$entry_path" ]]; then
            log_info "${MSG_CONFIG_ALREADY_PRESENT} ${entry_type}|${entry_path}"
            return 0
        fi
    done < "$CUSTOM_CONF"

    local separator=""
    if [[ -s "$CUSTOM_CONF" ]]; then
        # Command substitution strips a final newline, leaving other bytes intact.
        separator="$(tail -c 1 "$CUSTOM_CONF")"
        [[ -z "$separator" ]] || separator=$'\n'
    fi
    printf '%s%s|%s|%s\n' "$separator" "$entry_type" "$entry_path" "$entry_reason" >> "$CUSTOM_CONF"
    log_info "${MSG_CONFIG_ADDED} ${entry_type}|${entry_path}|${entry_reason}"
}

cmd_config_list() {
    if [[ ! -f "${CUSTOM_CONF}" ]]; then
        log_error "${MSG_CONFIG_NO_FILE}"
        exit 1
    fi

    local found=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            ""|\#*) continue ;;
        esac
        echo "$line"
        found=1
    done < "${CUSTOM_CONF}"

    if [[ "${found}" -eq 0 ]]; then
        log_info "${MSG_CONFIG_EMPTY}"
    fi
}

cmd_config_edit() {
    if [[ ! -f "${CUSTOM_CONF}" ]]; then
        log_error "${MSG_CONFIG_NO_FILE}"
        exit 1
    fi

    local editor="${EDITOR:-vi}"
    local -a editor_cmd
    read -r -a editor_cmd <<< "${editor}"
    exec "${editor_cmd[@]}" "${CUSTOM_CONF}"
}

# Standalone Brewfile export (#220): `brew bundle dump` to an explicit path.
# No scan, no tmutil call, no sudo. The dump goes to a temporary file beside
# the destination and replaces it only after a successful generation, so a
# failed refresh keeps the previous export and no stray file is left behind.
cmd_export_brewfile() {
    local dest="$1"
    local dest_dir
    [[ "$dest" != -* ]] || dest="./$dest"
    if ! command -v brew >/dev/null 2>&1; then
        log_error "${MSG_ERROR_NO_BREW}"
        return 1
    fi
    dest_dir="$(dirname -- "$dest" 2>/dev/null)" || dest_dir=""
    if [[ -z "$dest_dir" || ! -d "$dest_dir" || ! -w "$dest_dir" ]]; then
        log_error "${MSG_ERROR_BREWFILE_WRITE} $dest"
        return 1
    fi
    if [[ -d "$dest" || ( -e "$dest" && ( ! -f "$dest" || ! -w "$dest" ) ) ]]; then
        log_error "${MSG_ERROR_BREWFILE_WRITE} $dest"
        return 1
    fi
    if ! EXPORT_BREWFILE_TMP="$(mktemp "${dest}.tmp.XXXXXX" 2>/dev/null)"; then
        log_error "${MSG_ERROR_BREWFILE_WRITE} $dest"
        return 1
    fi
    if ! HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 \
        brew bundle dump --file="$EXPORT_BREWFILE_TMP" --force >/dev/null 2>&1; then
        log_error "${MSG_ERROR_BREW_DUMP_FAILED}"
        return 1
    fi
    if [[ -d "$dest" ]] || ! mv -f -- "$EXPORT_BREWFILE_TMP" "$dest" 2>/dev/null; then
        log_error "${MSG_ERROR_BREWFILE_WRITE} $dest"
        return 1
    fi
    EXPORT_BREWFILE_TMP=""
    log_info "${MSG_BREWFILE_EXPORTED} $dest"
    return 0
}

# ---------------------------------------------------------------------------
# Exclusion application
# ---------------------------------------------------------------------------
record_error() {
    TOTAL_ERRORS=$((TOTAL_ERRORS + 1))
    log_error "$*"
    add_report_line "ERROR $*"
}

record_blocked() {
    TOTAL_BLOCKED=$((TOTAL_BLOCKED + 1))
    log_error "$*"
    add_report_line "BLOCKED $*"
}

set_rule_context() {
    local type target category context
    RULE_CONTEXT=""
    RULE_CATEGORY=""
    while IFS='|' read -r type target category context; do
        if [[ "$type" = "$1" && "$target" = "$2" ]]; then
            RULE_CONTEXT="$context"
            RULE_CATEGORY="$category"
            return 0
        fi
    done <<EOF
${CONF_RULES}
EOF
}

# Normalize dot components and existing symlink prefixes without requiring realpath.
normalize_path() {
    local path="$1" part normalized="" physical
    local -a parts
    IFS='/' read -r -a parts <<< "$path"
    for part in "${parts[@]}"; do
        case "$part" in
            ''|.) ;;
            ..) normalized="${normalized%/*}" ;;
            *) normalized="${normalized}/$part" ;;
        esac
        if [[ -d "${normalized:-/}" ]]; then
            physical="$(cd -P "${normalized:-/}" 2>/dev/null && pwd)" || return 1
            normalized="${physical%/}"
        fi
    done
    printf '%s\n' "${normalized:-/}"
}

# Existing objects can have different spellings on the same filesystem (case
# and Unicode normalization on APFS). Also walk the parents of an absent leaf:
# a future keep must protect an existing directory that would encompass it.
keep_path_under() {
    local path="$1" ancestor="$2"
    path_under "$path" "$ancestor" && return 0
    [[ -e "$ancestor" ]] || return 1
    while [[ -n "$path" ]]; do
        [[ "$path" -ef "$ancestor" ]] && return 0
        path="${path%/*}"
    done
    return 1
}

# Reject both descendants and ancestors: excluding a parent would defeat keep.
keep_blocks() {
    [[ -n "$CONF_KEEPS" ]] || return 1
    local candidate entry normalized
    if ! candidate="$(normalize_path "$1")"; then
        record_error "$MSG_INVALID_KEEP $1"
        return 0
    fi
    while IFS= read -r entry; do
        [[ -z "$entry" ]] && continue
        # Stored keeps may use symlink or `..` spellings; compare physical paths
        # so an alias cannot smuggle an exclusion past its protected target.
        normalized="$entry"
        if [[ -e "$entry" ]]; then
            normalized="$(normalize_path "$entry")" || normalized="$entry"
        fi
        if keep_path_under "$candidate" "$normalized" || keep_path_under "$normalized" "$candidate"; then
            return 0
        fi
    done <<EOF
${CONF_KEEPS}
EOF
    return 1
}

check_keeps() {
    local path status
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        set_rule_context keep "$path"
        add_report_line "KEEP  $path"
        [[ -e "$path" ]] || continue
        if tm_is_excluded "$path"; then
            record_error "$MSG_KEEP_EXCLUDED $path"
        else
            status=$?
            if [[ "$status" -ne 1 ]]; then record_error "$MSG_CHECK_FAILED $path"; fi
        fi
    done <<EOF
${CONF_KEEPS}
EOF
    RULE_CONTEXT=""
    RULE_CATEGORY=""
}

# Cut $1 to $2 characters and set CAP_TEXT, ending with "..." when cut. A
# byte-oriented locale (C, a LaunchAgent without LANG) counts bytes, so the cut
# must not leave half of a UTF-8 character.
cap_text() {
    local text="$1" max="$2" probe="é"
    CAP_TEXT="$text"
    (( ${#text} > max )) || return 0
    CAP_TEXT="${text:0:max}"
    if (( ${#probe} > 1 )) && [[ "${text:max:1}" == [$'\x80'-$'\xbf'] ]]; then
        while [[ "$CAP_TEXT" == *[$'\x80'-$'\xbf'] ]]; do CAP_TEXT="${CAP_TEXT%?}"; done
        if [[ "$CAP_TEXT" == *[$'\xc0'-$'\xff'] ]]; then CAP_TEXT="${CAP_TEXT%?}"; fi
    fi
    CAP_TEXT="${CAP_TEXT}..."
}

# Dry-run marker for a privileged change: (admin) with the authorization
# window, (sudo) otherwise.
dry_run_priv_suffix() {
    if [[ "${PRIV_ROUTE}" = admin-dialog ]]; then
        printf '%s' "$MSG_DRY_RUN_ADMIN"
    else
        printf '%s' "$MSG_DRY_RUN_SUDO"
    fi
}

# Complete the queue entry pushed by tm_add_exclusion / tm_remove_exclusion with
# what the deferred report needs: display path, size column and size state, and
# the rule category and context in force now.
admin_queue_complete() {
    [[ "${ADMIN_Q_DUP}" -eq 0 ]] || return 0
    local i=$((ADMIN_Q_COUNT - 1))
    ADMIN_Q_PATH[i]="$1"
    ADMIN_Q_SIZE[i]="$2"
    ADMIN_Q_NP[i]="${PATH_SIZE_NP:-}"
    ADMIN_Q_KB[i]="${PATH_SIZE_KB:-}"
    ADMIN_Q_UNSAFE[i]="$SIZE_UNSAFE_NOW"
    ADMIN_Q_CAT[i]="$RULE_CATEGORY"
    ADMIN_Q_CTX[i]="$RULE_CONTEXT"
}

# AppleScript run by admin_dialog_flush. $1 = tmutil path, $2 = privilege
# clause; both exist so tests can run the real osascript with neither a dialog
# nor a privilege. Each command ends with `@@rc:<token>:<index>:<status>` on its own line.
# argv: prompt, per-run token, then (op, target) pairs.
admin_dialog_script() {
    local tmutil="${1:-/usr/bin/tmutil}" priv="${2-with administrator privileges}"
    cat <<APPLESCRIPT
on run argv
    set cmds to ""
    set i to 3
    set idx to 0
    repeat while i < (count of argv)
        if item i of argv is "add" then
            set verb to "addexclusion"
        else
            set verb to "removeexclusion"
        end if
        set cmds to cmds & "$tmutil " & verb & " -p " & quoted form of (item (i + 1) of argv) & " 2>&1; rc=\$?; echo; echo @@rc:" & (item 2 of argv) & ":" & idx & ":\$rc; "
        set idx to idx + 1
        set i to i + 2
    end repeat
    return do shell script cmds without altering line endings with prompt (item 1 of argv) $priv
end run
APPLESCRIPT
}

# Run every queued privileged change in ONE macOS authorization window
# (osascript + `do shell script ... with administrator privileges`; the user
# types an administrator account there, so no sudoers entry or stored secret is
# involved). Paths travel as osascript arguments and are quoted by AppleScript
# (`quoted form of`), never interpolated into shell text by this script. The
# commands run in order and print `@@rc:<token>:<index>:<status>` after each one; a cancelled
# or refused window blocks every queued change (counted as Blocked, not Error).
admin_dialog_flush() {
    [[ "${ADMIN_Q_COUNT}" -gt 0 ]] || return 0
    local i n="${ADMIN_Q_COUNT}" out="" rc=0 line msg="" k=0
    local tok="$RANDOM$RANDOM$$"
    local -a args=("$MSG_ADMIN_DIALOG_PROMPT" "$tok")
    local -a rcs=() msgs=()
    for ((i = 0; i < n; i++)); do
        args+=("${ADMIN_Q_OP[i]}" "${ADMIN_Q_TARGET[i]}")
    done
    trace_event TMUTIL "osascript admin dialog ($n change(s))"
    # stderr is kept (not discarded) to tell a cancelled or refused window from
    # a real osascript failure such as a script compile error.
    local errf="" osa_err="" osa_denied=1
    make_tmp_file errf "osascript-err" 2>/dev/null || errf=""
    out="$(admin_dialog_script | osascript - "${args[@]}" 2>"${errf:-/dev/null}")" || rc=$?
    if [[ "$rc" -ne 0 && -n "$errf" ]]; then
        osa_err="$(LC_ALL=C tr '\000-\037\177' ' ' < "$errf" 2>/dev/null | LC_ALL=C tr -s ' ')"
        osa_err="${osa_err# }"
        osa_err="${osa_err% }"
        cap_text "$osa_err" 200
        osa_err="$CAP_TEXT"
        # Only a diagnostic that is not a known cancel/refusal is an error; an
        # empty one stays the historical "cancelled or refused".
        if [[ -n "$osa_err" ]]; then
            case "$osa_err" in
                *"User canceled"*|*"-128"*|*"-60007"*|*[Aa]uthori[sz]ation*) ;;
                *) osa_denied=0 ;;
            esac
        fi
    fi
    [[ -z "$errf" ]] || rm -f -- "$errf" 2>/dev/null || true
    # `do shell script` hands back CR instead of LF: normalize before reading.
    out="${out//$'\r'/$'\n'}"
    if [[ "$rc" -eq 0 ]]; then
        while IFS= read -r line; do
            # Only `@@rc:<token>:<k>:<status>` with this run's token and the
            # expected index k is a status; anything else (even tmutil output
            # containing @@rc:) is message text.
            if [[ "$line" =~ ^@@rc:([0-9]+):([0-9]+):([0-9]+)$ && "${BASH_REMATCH[1]}" = "$tok" && "${BASH_REMATCH[2]}" = "$k" ]]; then
                rcs[k]="${BASH_REMATCH[3]}"
                msgs[k]="$msg"
                msg=""
                k=$((k + 1))
            else
                msg="${msg:+$msg }$line"
            fi
        done <<RESULTS
$out
RESULTS
    fi
    local path size_col status add_stderr
    for ((i = 0; i < n; i++)); do
        path="${ADMIN_Q_PATH[i]}"
        size_col="${ADMIN_Q_SIZE[i]}"
        RULE_CATEGORY="${ADMIN_Q_CAT[i]}"
        RULE_CONTEXT="${ADMIN_Q_CTX[i]}"
        PATH_SIZE_NP="${ADMIN_Q_NP[i]}"
        PATH_SIZE_KB="${ADMIN_Q_KB[i]}"
        SIZE_UNSAFE_NOW="${ADMIN_Q_UNSAFE[i]}"
        if [[ "$rc" -ne 0 ]]; then
            # Window cancelled or refused: nothing ran for this change.
            if [[ "${ADMIN_Q_OP[i]}" = add ]]; then excl_track_path "$path" B; fi
            if [[ "$osa_denied" -eq 0 ]]; then
                record_error "$MSG_ADMIN_DIALOG_FAILED $path ($osa_err)"
                trace_event ERROR "$path ($MSG_ADMIN_DIALOG_FAILED $osa_err)"
                continue
            fi
            record_blocked "$MSG_ADMIN_DIALOG_DENIED $path"
            trace_event BLOCKED "$path ($MSG_ADMIN_DIALOG_DENIED)"
            continue
        fi
        status="${rcs[i]:-1}"
        if [[ "${ADMIN_Q_OP[i]}" = add ]]; then
            if [[ "$status" = 0 ]]; then
                TOTAL_EXCLUDED=$((TOTAL_EXCLUDED + 1))
                excl_track_path "$path"
                log_path_result apply "$path" "  $MSG_APPLYING $(path_suffix "$size_col" "$path")"
                add_report_line "ADD   $path"
                trace_event ADD "$path"
            else
                excl_track_path "$path" B
                add_stderr="$(printf '%s' "${msgs[i]:-}" | LC_ALL=C tr '\000-\037\177' ' ' | LC_ALL=C tr -s ' ')"
                add_stderr="${add_stderr# }"
                add_stderr="${add_stderr% }"
                cap_text "$add_stderr" 200
                add_stderr="$CAP_TEXT"
                record_error "$MSG_ADD_FAILED $path${add_stderr:+ ($add_stderr)}"
                trace_event ERROR "$MSG_ADD_FAILED $path"
            fi
        elif [[ "$status" = 0 ]] && tm_verify_fixed_removal "${ADMIN_Q_TARGET[i]}"; then
            TOTAL_REMOVED=$((TOTAL_REMOVED + 1))
            log_path_result remove "$path" "  $MSG_REMOVING $(path_suffix "$size_col" "$path")"
            add_report_line "REMOVE $path"
            trace_event REMOVE "$path"
        else
            record_error "$MSG_REMOVE_FAILED $path"
            trace_event ERROR "$path ($MSG_REMOVE_FAILED)"
        fi
    done
    ADMIN_Q_COUNT=0
    ADMIN_Q_OP=(); ADMIN_Q_TARGET=(); ADMIN_Q_PATH=(); ADMIN_Q_SIZE=()
    ADMIN_Q_NP=(); ADMIN_Q_KB=(); ADMIN_Q_UNSAFE=(); ADMIN_Q_CAT=(); ADMIN_Q_CTX=()
    flush_path_results
}

# One decision path for static rules, dynamic matches and discovered paths.
process_path() {
    local path="$1" status size_col="" tm_rc=0 add_stderr="" sudo_suffix=""
    TOTAL_CHECKED=$((TOTAL_CHECKED + 1))
    if keep_blocks "$path"; then
        TOTAL_SKIPPED=$((TOTAL_SKIPPED + 1))
        add_report_line "KEEP  $path ($MSG_KEEP_SKIP)"
        trace_event KEEP "$path ($MSG_KEEP_SKIP)"
        return 0
    fi
    if [[ ! -e "$path" && ! ( "$MODE" = uninstall && "$FORCE" -eq 1 ) ]]; then
        TOTAL_SKIPPED=$((TOTAL_SKIPPED + 1))
        # Absent path: placeholder "-" in the size column, never a failure (#45).
        if du_enabled; then size_col="-"; fi
        log_path_result missing "$path" "  ${MSG_PATH_NOT_FOUND} $(path_suffix "$size_col" "$path")"
        add_report_line "SKIP  ${path} (not found)"
        trace_event SKIP "$path ($MSG_PATH_NOT_FOUND)"
        return 0
    fi
    local forced_missing=0
    if [[ ! -e "$path" && "$MODE" = uninstall && "$FORCE" -eq 1 ]]; then
        forced_missing=1
    fi
    if [[ "$forced_missing" -eq 0 ]]; then
        if tm_is_excluded "$path"; then status=0; else status=$?; fi
        if [[ "$status" -gt 1 ]]; then
            record_error "$MSG_CHECK_FAILED $path"
            trace_event ERROR "$path ($MSG_CHECK_FAILED)"
            return 0
        fi
    else
        # Forced removal of an already-deleted path has no exclusion status to
        # read; skipping the lookup still routes through tm_remove_exclusion so
        # leftover Time Machine records are cleaned and failures are reported.
        status=0
    fi
    # One decision per processed path (no memo): used by the three size helpers.
    SIZE_UNSAFE_NOW=0
    if size_path_unsafe "$path"; then SIZE_UNSAFE_NOW=1; fi
    du_track_path "$path"
    if [[ -z "$TIP_PATH" && -e "$path" ]]; then TIP_PATH="$path"; fi
    # Size computed once here and reused by the report; hidden when SKIP_DU=1.
    # path_size_column sets PATH_SIZE_COL (side effect) — never capture it with $().
    path_size_column "$path"
    size_col="$PATH_SIZE_COL"
    if [[ "$MODE" = uninstall ]]; then
        if [[ "$status" -eq 1 && "$FORCE" -eq 0 ]]; then
            TOTAL_SKIPPED=$((TOTAL_SKIPPED + 1))
            add_report_line "SKIP  $path (not excluded)"
            trace_event SKIP "$path (not excluded)"
        elif cannot_privileged_tmutil "$path"; then
            record_blocked "$MSG_SKIP_PRIVILEGED $path"
            trace_event BLOCKED "$path ($MSG_SKIP_PRIVILEGED)"
        elif [[ "$DRY_RUN" -eq 1 ]]; then
            if [[ "$HAS_TMUTIL" -eq 1 ]] && path_needs_privilege "$path"; then
                sudo_suffix=" $(dry_run_priv_suffix)"
            fi
            TOTAL_REMOVED=$((TOTAL_REMOVED + 1))
            log_path_result remove "$path" "  $MSG_DRY_RUN_PREFIX $MSG_REMOVING $(path_suffix "$size_col" "$path")$sudo_suffix"
            add_report_line "WOULD_REMOVE $path$sudo_suffix"
            trace_event WOULD_REMOVE "$path"
        else
            if tm_remove_exclusion "$path"; then tm_rc=0; else tm_rc=$?; fi
            if [[ "$tm_rc" -eq 0 ]]; then
                TOTAL_REMOVED=$((TOTAL_REMOVED + 1))
                log_path_result remove "$path" "  $MSG_REMOVING $(path_suffix "$size_col" "$path")"
                add_report_line "REMOVE $path"
                trace_event REMOVE "$path"
            elif [[ "$tm_rc" -eq 4 ]]; then
                admin_queue_complete "$path" "$size_col"
                trace_event QUEUED "remove $path"
            elif [[ "$tm_rc" -eq 3 ]]; then
                # A leftover fixed-path exclusion on a user-writable path.
                record_blocked "$MSG_SKIP_PRIVILEGED $path"
                trace_event BLOCKED "$path ($MSG_SKIP_PRIVILEGED)"
            else
                # sudo's refusal (if any) explains the failure: one printable,
                # capped line, like the add path.
                add_stderr="$(printf '%s' "$REMOVE_STDERR" | LC_ALL=C tr '\000-\037\177' ' ' | LC_ALL=C tr -s ' ')"
                add_stderr="${add_stderr# }"
                add_stderr="${add_stderr% }"
                cap_text "$add_stderr" 200
                add_stderr="$CAP_TEXT"
                record_error "$MSG_REMOVE_FAILED $path${add_stderr:+ ($add_stderr)}"
                trace_event ERROR "$path ($MSG_REMOVE_FAILED)"
            fi
        fi
    elif [[ "$status" -eq 0 ]]; then
        TOTAL_ALREADY=$((TOTAL_ALREADY + 1))
        excl_track_path "$path" A
        log_path_result already "$path" "  $MSG_ALREADY $(path_suffix "$size_col" "$path")"
        add_report_line "OK    $path (already excluded)"
        trace_event OK "$path ($MSG_ALREADY)"
    elif [[ "$MODE" = report-only ]]; then
        TOTAL_EXCLUDED=$((TOTAL_EXCLUDED + 1))
        excl_track_path "$path"
        log_path_result need "$path" "  $MSG_REPORT_NEED_EXCLUSION $(path_suffix "$size_col" "$path")"
        add_report_line "NEED  $path (not excluded)"
        trace_event NEED "$path"
    elif cannot_privileged_tmutil "$path"; then
        excl_track_path "$path" B
        record_blocked "$MSG_SKIP_PRIVILEGED $path"
        trace_event BLOCKED "$path ($MSG_SKIP_PRIVILEGED)"
    elif [[ "$DRY_RUN" -eq 1 ]]; then
        if [[ "$HAS_TMUTIL" -eq 1 ]] && path_needs_privilege "$path"; then
            sudo_suffix=" $(dry_run_priv_suffix)"
        fi
        TOTAL_EXCLUDED=$((TOTAL_EXCLUDED + 1))
        excl_track_path "$path"
        log_path_result apply "$path" "  $MSG_DRY_RUN_PREFIX $MSG_APPLYING $(path_suffix "$size_col" "$path")$sudo_suffix"
        add_report_line "WOULD $path$sudo_suffix"
        trace_event WOULD "$path"
    else
        if tm_add_exclusion "$path"; then tm_rc=0; else tm_rc=$?; fi
        if [[ "$tm_rc" -eq 0 ]]; then
            TOTAL_EXCLUDED=$((TOTAL_EXCLUDED + 1))
            excl_track_path "$path"
            log_path_result apply "$path" "  $MSG_APPLYING $(path_suffix "$size_col" "$path")"
            add_report_line "ADD   $path"
            trace_event ADD "$path"
        elif [[ "$tm_rc" -eq 4 ]]; then
            # Counted and reported by admin_dialog_flush after the window.
            admin_queue_complete "$path" "$size_col"
            trace_event QUEUED "add $path"
        elif [[ "$tm_rc" -eq 3 ]]; then
            # The attribute could not be set on a user-writable path and the
            # fixed-path fallback needs sudo.
            excl_track_path "$path" B
            record_blocked "$MSG_SKIP_PRIVILEGED $path"
            trace_event BLOCKED "$path ($MSG_SKIP_PRIVILEGED)"
        else
            excl_track_path "$path" B
            # One printable line: control bytes (CR, LF, ESC, tab...) become a
            # space, runs collapse, and a long diagnostic is cut. High bytes
            # stay, so UTF-8 text survives.
            add_stderr="$(printf '%s' "$add_stderr" | LC_ALL=C tr '\000-\037\177' ' ' | LC_ALL=C tr -s ' ')"
            add_stderr="${add_stderr# }"
            add_stderr="${add_stderr% }"
            cap_text "$add_stderr" 200
            add_stderr="$CAP_TEXT"
            local failure="$MSG_ADD_FAILED $path${add_stderr:+ ($add_stderr)}"
            record_error "$failure"
            trace_event ERROR "$failure"
        fi
    fi
}

# Retirement always removes, even when the current mode is apply.
remove_exclusion() {
    local MODE=uninstall
    process_path "$1"
}

# ---------------------------------------------------------------------------
# Scanning
# ---------------------------------------------------------------------------
is_pruned() {
    local check_path="$1"
    if [[ -z "${CONF_PRUNES}" ]]; then
        return 1
    fi

    local prune_entry
    while IFS= read -r prune_entry; do
        [[ -z "$prune_entry" ]] && continue
        # Check if check_path starts with prune_entry
        if path_under "$check_path" "$prune_entry"; then
            return 0
        fi
    done <<EOF
${CONF_PRUNES}
EOF
    return 1
}

# Prune decisions are scan results, separate from skipped exclusion checks.
# Look up the first covering rule in the explicit prune rules collected at load.
# Auto-derived .bak/.old zones have no explicit config provenance.
record_prune() {
    local path="$1" type target category context
    RULE_CONTEXT=""
    RULE_CATEGORY="$MSG_CATEGORY_PRUNE"
    while IFS='|' read -r type target category context; do
        if path_under "$path" "$target"; then
            RULE_CONTEXT="$context"
            break
        fi
    done <<EOF
${CONF_PRUNE_RULES}
EOF
    TOTAL_PRUNED=$((TOTAL_PRUNED + 1))
    log_path_result prune "$path" "  PRUNE  $path ($MSG_PRUNE_SKIP)"
    add_report_line "PRUNE  $path ($MSG_PRUNE_SKIP)"
    trace_event PRUNE "$path"
}

# Returns 0 if $1 is the same as $2 or a descendant of $2.
# Pure string check — the quoted "$ancestor" expansion is treated literally
# inside the `case` pattern, so paths containing `*`, `?`, or `[…]` are
# matched as plain characters (no glob promotion).
# Trailing slashes are normalized so `/a/b` matches `/a/b/` as the same dir
# and `/a/b/c` is correctly recognized as a descendant of `/a/b/`.
path_under() {
    local descendant="${1%/}"
    local ancestor="${2%/}"
    [[ -z "$descendant" ]] && descendant="/"
    [[ -z "$ancestor" ]] && ancestor="/"
    [[ "$ancestor" = / ]] && return 0
    case "$descendant" in
        "$ancestor"|"$ancestor"/*) return 0 ;;
    esac
    return 1
}

# Returns 0 if $1 is covered by an entry in the kept-paths file ($2).
# An entry covers $1 when $1 == entry, or $1 lies under entry.
is_covered_by_kept() {
    local check="$1"
    local kept_file="$2"
    [[ -z "$kept_file" || ! -s "$kept_file" ]] && return 1
    local entry
    while IFS= read -r entry; do
        [[ -z "$entry" ]] && continue
        path_under "$check" "$entry" && return 0
    done < "$kept_file"
    return 1
}

# Returns 0 when $1 is an existing directory strictly under scan root $2 and
# shallow enough (<= 6 levels, the scan's -maxdepth) to be reached by the
# scan's find; only those are worth a `-path` clause. Anything else simply
# keeps being handled by the post-filters, so a miss here never changes results.
scan_root_reachable() {
    local target="$1" root="${2%/}" rel
    [[ "$target" = "$root"/* && -d "$target" && ! -L "$target" ]] || return 1
    case "$target" in
        *$'\n'*|*/) return 1 ;;
    esac
    rel="${target#"$root"/}"
    [[ "$rel" != */./* && "$rel" != */../* && "$rel" != ./* && "$rel" != ../* ]] || return 1
    local slashes="${rel//[^\/]/}"
    [[ "${#slashes}" -le 5 ]]
}

# Patterns with their own guard in pattern_match_allowed(). A match of such a
# pattern can be dropped while a descendant remains eligible, so its
# subtree must keep being traversed (layer 3 never prunes below it).
# Keep in sync with the case labels of pattern_match_allowed() — a test checks.
pattern_is_guarded() {
    [[ "$1" == 'pattern-if|'* ]] && return 0
    case "$1" in
        target|worktrees|site-packages|.gradle|venv|virtualenv|Pods|.output) return 0 ;;
        _build|deps|CMakeFiles|.dart_tool|.zig-cache|zig-out|elm-stuff|.godot) return 0 ;;
    esac
    return 1
}

# The classifier has extglob disabled, as for the directory basename match.
pattern_marker_matches() {
    local marker_glob="$1" parent="${2%/*}" sibling
    for sibling in "$parent"/* "$parent"/.[!.]* "$parent"/..?*; do
        # shellcheck disable=SC2254
        case "${sibling##*/}" in
            $marker_glob)
                if [[ -f "$sibling" && ! -L "$sibling" ]]; then return 0; fi
                ;;
        esac
    done
    return 1
}

# Count one failed traversal and include its first filesystem diagnostic.
record_scan_failure() {
    local diagnostic=""
    IFS= read -r diagnostic < "$2" || true
    record_error "$MSG_SCAN_FAILED $1${diagnostic:+ ($diagnostic)}"
}

# --trace: list every directory the scan visits, in real time, on the trace
# sink. A separate pass over the same root keeps the single consolidated work
# traversal (#50) untouched, and applies the same prune layers in the same
# order (prune zones, known static exclusions, then unconditional pattern
# names) so the trace shows both the directories that were looked at and where
# the walk stopped: a match such as node_modules is listed once, never its
# children. With TM_EXCLUSIONS_NO_SCAN_PRUNE=1 (or keep rules, or --uninstall)
# the layers the work scan skips are empty here too.
trace_scan_walk() {
    local root="$1" prune_roots="$2" static_roots="$3" uncond_names="${4:-}"
    local walk_errors walk_rc walk_path root_glob pattern_name
    local diagnostic=""
    make_tmp_file walk_errors walk_errors || return 0
    # Same shape as the work expression: newline-containing paths and photo
    # libraries are always pruned (the work scan does the same, whatever
    # TM_EXCLUSIONS_NO_SCAN_PRUNE says), so the walk never lists them either.
    set -- "$root" -maxdepth 6 -path "*"$'\n'"*" -prune -o -iname '*.photoslibrary' -prune -o
    if [[ -n "$prune_roots" || -n "$static_roots" ]]; then
        set -- "$@" '('
        local first=1
        while IFS= read -r root_glob; do
            [[ -z "$root_glob" ]] && continue
            root_glob="$(printf '%s' "$root_glob" | sed 's/[][\*?]/\\&/g')"
            if [[ "$first" -eq 1 ]]; then first=0; else set -- "$@" -o; fi
            set -- "$@" '(' -path "$root_glob" -print -prune ')'
        done <<EOF
${prune_roots}${static_roots}
EOF
        set -- "$@" ')' -o
    fi
    # Layer 3: an unconditional match is listed, then pruned, exactly where the
    # work scan stops (never its children, e.g. node_modules/<package>).
    if [[ -n "$uncond_names" ]]; then
        set -- "$@" '(' -type d '('
        local first_name=1
        while IFS= read -r pattern_name; do
            [[ -z "$pattern_name" ]] && continue
            if [[ "$first_name" -eq 1 ]]; then first_name=0; else set -- "$@" -o; fi
            set -- "$@" -name "$pattern_name"
        done <<EOF
${uncond_names}
EOF
        set -- "$@" ')' -print -prune ')' -o
    fi
    set -- "$@" -type d -print
    # Streamed, not collected: the trace must grow while the walk runs. The `if
    # !` keeps set -e/pipefail from aborting on an unreadable subtree; its
    # find status is traced instead of failing the run.
    walk_rc=0
    if ! find "$@" 2>"$walk_errors" | while IFS= read -r walk_path; do
        trace_event WALK "$walk_path"
    done; then
        walk_rc="${PIPESTATUS[0]}"
    fi
    if [[ "$walk_rc" -ne 0 ]]; then
        IFS= read -r diagnostic < "$walk_errors" || true
        trace_event WALK "error${diagnostic:+ ($diagnostic)}"
    fi
    rm -f "$walk_errors"
}

scan_dynamic_patterns() {
    ui_section "🔍" "${MSG_SCANNING}"

    if [[ -z "${CONF_PATTERNS}" ]]; then
        return 0
    fi

    # We scan from $HOME, respecting prune paths
    local scan_root="${HOME}"

    # Prefix-prune state: every path we decide to keep is appended here so that
    # subsequent candidates falling under it are skipped (issue #23).
    # Seed with CONF_PATHS so dynamic candidates under an already-known static
    # exclusion (e.g. ~/.npm covers ~/.npm/_npx/X/node_modules) are also pruned.
    local kept_file
    make_tmp_file kept_file kept
    # Traversal-pruning inputs (#13). `prune_enabled` is off only for the
    # TM_EXCLUSIONS_NO_SCAN_PRUNE=1 escape hatch (A/B measurements, rollback).
    # Layer 2 roots (known static exclusions) are only collected outside
    # --uninstall, where the kept-prefix filter is bypassed by design.
    local prune_enabled=1 static_roots=""
    [[ "${TM_EXCLUSIONS_NO_SCAN_PRUNE:-0}" = 1 ]] && prune_enabled=0
    if [[ -n "${CONF_PATHS}" ]]; then
        local static_seed
        while IFS= read -r static_seed; do
            [[ -z "$static_seed" ]] && continue
            if ! keep_blocks "$static_seed"; then
                printf '%s\n' "$static_seed" >> "$kept_file"
                if [[ "$prune_enabled" -eq 1 && "${MODE}" != "uninstall" ]] \
                    && scan_root_reachable "$static_seed" "$scan_root"; then
                    static_roots="${static_roots}${static_seed}"$'\n'
                fi
            fi
        done <<EOF
${CONF_PATHS}
EOF
    fi

    # Layer 1 roots: configured prune zones that exist under the scan root.
    local prune_roots="" prune_entry
    if [[ "$prune_enabled" -eq 1 && -n "${CONF_PRUNES}" ]]; then
        while IFS= read -r prune_entry; do
            [[ -z "$prune_entry" ]] && continue
            if scan_root_reachable "$prune_entry" "$scan_root"; then
                prune_roots="${prune_roots}${prune_entry}"$'\n'
            fi
        done <<EOF
${CONF_PRUNES}
EOF
    fi

    # Collect all dynamic matches up-front (across all patterns) so we can sort
    # them globally — lexical sort puts ancestors before descendants because an
    # ancestor path is a strict string prefix of any descendant.
    local all_results
    make_tmp_file all_results all

    # Trace what this pass is about to do, before the first slow call.
    trace_event SCAN "start root=${scan_root} patterns=$(printf '%s\n' "${CONF_PATTERNS}" | awk 'NF {n++} END {print n+0}') prune_zones=$(printf '%s\n' "${prune_roots}" | awk 'NF {n++} END {print n+0}')"

    start_activity "$MSG_UI_PREPARE_SCAN"

    # Single consolidated traversal (#50): build ONE find expression with every
    # configured pattern OR-ed together — \( -name p1 -o -name p2 ... \) — so
    # the tree is walked once instead of once per pattern. The positional
    # parameters double as a Bash 3.2-safe argument vector.
    #
    # Traversal pruning (#13) stops find from descending into subtrees whose
    # matches the post-filters below would discard anyway (same results, fewer
    # directories visited). See docs/ARCHITECTURE.md "Scan pruning layers":
    #   1. prune zones          -path <zone> -print -prune   (all modes)
    #   2. static path rules    -path <path> -prune          (not --uninstall)
    #   3. unconditional match  -name <p> -print -prune      (not --uninstall,
    #      only without `keep` rules and for patterns without a match guard)
    # Everything else is still found, so nested matches needed in --uninstall
    # mode (node_modules/.pnpm/*/node_modules) keep being discovered there.
    set --
    local pattern_name name scan_rule marker_target pattern_index=0 uncond_names="" cond_names="" prune_marker=-1
    local -a scan_patterns scan_names
    scan_patterns=()
    # Assign IDs in C lexical order to preserve rule order when several
    # patterns match the same path.
    local sorted_patterns
    sorted_patterns="$(printf '%s\n' "$CONF_PATTERNS" | LC_ALL=C sort)"
    while IFS= read -r pattern_name; do
        [[ -z "$pattern_name" ]] && continue
        scan_patterns[pattern_index]="$pattern_name"
        name="$pattern_name"
        if [[ "$pattern_name" == 'pattern-if|'* ]]; then name="${pattern_name##*/}"; fi
        scan_names[pattern_index]="$name"
        pattern_index=$((pattern_index + 1))
        if [[ "$prune_enabled" -eq 1 && "${MODE}" != "uninstall" && -z "${CONF_KEEPS}" ]] \
            && ! pattern_is_guarded "$pattern_name"; then
            uncond_names="${uncond_names}${pattern_name}"$'\n'
        else
            cond_names="${cond_names}${name}"$'\n'
        fi
    done <<EOF
${sorted_patterns}
EOF
    if [[ -n "$uncond_names" || -n "$cond_names" ]]; then
        # The classifier and sort use line records. Prune newline-containing
        # paths before find can emit any fragment as a separate record.
        set -- "$scan_root" -maxdepth 6 -path "*"$'\n'"*" -prune -o -iname '*.photoslibrary' -prune -o
        local have_group=0 root_glob
        if [[ -n "$prune_roots" ]]; then
            # Zone roots are printed (one skip line each) then pruned.
            set -- "$@" '(' '('
            local first=1
            while IFS= read -r root_glob; do
                [[ -z "$root_glob" ]] && continue
                root_glob="$(printf '%s' "$root_glob" | sed 's/[][\*?]/\\&/g')"
                if [[ "$first" -eq 1 ]]; then first=0; else set -- "$@" -o; fi
                set -- "$@" -path "$root_glob"
            done <<EOF
${prune_roots}
EOF
            set -- "$@" ')' -print -prune ')'
            have_group=1
        fi
        if [[ -n "$static_roots" ]]; then
            [[ "$have_group" -eq 1 ]] && set -- "$@" -o
            set -- "$@" '(' '('
            local first_static=1
            while IFS= read -r root_glob; do
                [[ -z "$root_glob" ]] && continue
                root_glob="$(printf '%s' "$root_glob" | sed 's/[][\*?]/\\&/g')"
                if [[ "$first_static" -eq 1 ]]; then first_static=0; else set -- "$@" -o; fi
                set -- "$@" -path "$root_glob"
            done <<EOF
${static_roots}
EOF
            set -- "$@" ')' -prune ')'
            have_group=1
        fi
        if [[ -n "$uncond_names" ]]; then
            [[ "$have_group" -eq 1 ]] && set -- "$@" -o
            set -- "$@" '(' -type d '('
            local first_name=1
            while IFS= read -r pattern_name; do
                [[ -z "$pattern_name" ]] && continue
                if [[ "$first_name" -eq 1 ]]; then first_name=0; else set -- "$@" -o; fi
                set -- "$@" -name "$pattern_name"
            done <<EOF
${uncond_names}
EOF
            set -- "$@" ')' -print -prune ')'
            have_group=1
        fi
        if [[ -n "$cond_names" ]]; then
            [[ "$have_group" -eq 1 ]] && set -- "$@" -o
            set -- "$@" '(' -type d '('
            local first_cond=1
            while IFS= read -r pattern_name; do
                [[ -z "$pattern_name" ]] && continue
                if [[ "$first_cond" -eq 1 ]]; then first_cond=0; else set -- "$@" -o; fi
                set -- "$@" -name "$pattern_name"
            done <<EOF
${cond_names}
EOF
            set -- "$@" ')' -print ')'
        fi
    fi

    local tmp_scan scan_errors
    make_tmp_file tmp_scan scan
    make_tmp_file scan_errors scan_errors
    if [[ "$#" -gt 0 ]]; then
        # --trace: the traversal trace runs first (same root, same path-based
        # prune layers), then the single work pass below produces the matches.
        if [[ "$TRACE" -eq 1 ]]; then
            trace_scan_walk "$scan_root" "$prune_roots" "$static_roots" "$uncond_names"
        fi
        start_activity "$MSG_SCANNING" "$scan_root" "$tmp_scan"
        if ! find "$@" > "$tmp_scan" 2>"$scan_errors"; then
            RULE_CONTEXT=""
            RULE_CATEGORY=""
            record_scan_failure "$scan_root" "$scan_errors"
        fi
        clear_progress
    fi

    # Tag each discovered directory with every configured pattern whose glob
    # matches its basename — the same (dir, pattern) pairs the per-pattern
    # `find -name <pattern>` calls produced, so pattern_match_allowed can
    # re-check later. Store each numeric pattern ID (or prune marker) before
    # the separator tab so neither pattern nor path tabs are ambiguous.
    # A `case` pattern is required here, not `[[ == ]]`: on
    # Bash 3.2 `[[ == ]]` interprets extended globs (+(…), @(…), !(…), …) even
    # with extglob off, which would diverge from `find -name` (e.g. a literal
    # `+(cache)` directory). `case` only honors them when extglob is on, so
    # force extglob off around the loop and restore the initial state after.
    local extglob_was_on=0
    if shopt -q extglob; then extglob_was_on=1; fi
    shopt -u extglob
    local found_dir base_name last_update=-1
    while IFS= read -r found_dir; do
        [[ -z "$found_dir" ]] && continue
        # find prints one path per line: a directory name holding a newline is
        # split, and its tail ("b/node_modules") is a path relative to the cwd,
        # not something this scan found. Only paths under the scan root count.
        case "$found_dir" in
            "$scan_root"|"${scan_root%/}"/*) ;;
            *) continue ;;
        esac
        if [[ "$UI" -eq 1 && "$last_update" -ne "$SECONDS" ]]; then
            show_scan_path "$found_dir" "$MSG_UI_CLASSIFY "
            last_update=$SECONDS
        fi
        # A layer-1 zone root printed by the pruned traversal: one skip entry
        # per zone (its nested matches were never visited).
        if [[ -n "$prune_roots" ]]; then
            case $'\n'"$prune_roots" in
                *$'\n'"$found_dir"$'\n'*)
                    printf '%s\t%s\n' "$prune_marker" "$found_dir" >> "$all_results"
                    continue
                    ;;
            esac
        fi
        base_name="${found_dir##*/}"
        local found_match=0
        for pattern_index in "${!scan_patterns[@]}"; do
            pattern_name="${scan_names[pattern_index]}"
            # shellcheck disable=SC2254
            case "$base_name" in
                $pattern_name)
                    scan_rule="${scan_patterns[pattern_index]}"
                    if [[ "$scan_rule" == 'pattern-if|'* ]]; then
                        marker_target="${scan_rule#*|}"
                        pattern_marker_matches "${marker_target%/*}" "$found_dir" || continue
                    fi
                    printf '%s\t%s\n' "$pattern_index" "$found_dir" >> "$all_results"
                    found_match=1
                    ;;
            esac
        done
        if [[ "$found_match" -eq 1 ]]; then trace_event MATCH "$found_dir"; fi
    done < "$tmp_scan"
    if [[ "$extglob_was_on" -eq 1 ]]; then shopt -s extglob; fi
    rm -f "$tmp_scan"

    # Sort by path so that a parent directory precedes its descendants and is
    # therefore kept first; descendants are then dropped by is_covered_by_kept.
    local sorted_results
    make_tmp_file sorted_results sorted
    start_activity "$MSG_UI_SORT"
    LC_ALL=C sort -t$'\t' -k2 -k1,1n "$all_results" > "$sorted_results"
    rm -f "$all_results"

    # Read statuses in parallel before processing the sorted matches. Bundle
    # matches only need a SKIP entry, so leave them out of the status calls.
    local status_list line matched_pattern
    if [[ "${HAS_TMUTIL}" -eq 1 ]] && ensure_tmp_dir; then
        status_list="${TMP_DIR}/status_dynamic"
        while IFS= read -r line; do
            found_dir="${line#*$'\t'}"
            if ! pattern_in_app_bundle "$found_dir"; then
                printf '%s\n' "$found_dir"
            fi
        done < "$sorted_results" > "$status_list" || : > "$status_list"
        status_prefetch_file "$status_list"
        rm -f "$status_list"
    fi

    clear_progress
    local candidate_count=0 candidate_index=0 rule_type rule_target
    if [[ "$UI" -eq 1 ]]; then
        candidate_count="$(wc -l < "$sorted_results")"
        candidate_count=$((candidate_count))
        UI_TOTAL=$candidate_count
    fi
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        pattern_index="${line%%$'\t'*}"
        found_dir="${line#*$'\t'}"

        if [[ "$UI" -eq 1 ]]; then
            candidate_index=$((candidate_index + 1))
            UI_DONE=$((candidate_index - 1))
            progress_draw "$found_dir"
        fi

        if [[ "$pattern_index" = "$prune_marker" ]]; then
            record_prune "$found_dir"
            continue
        fi

        rule_type=pattern
        rule_target="${scan_patterns[pattern_index]}"
        matched_pattern="$rule_target"
        if [[ "$rule_target" == 'pattern-if|'* ]]; then
            rule_type=pattern-if
            rule_target="${rule_target#*|}"
            matched_pattern="${found_dir##*/}"
        fi
        if pattern_match_allowed "$matched_pattern" "$found_dir"; then
            set_rule_context "$rule_type" "$rule_target"
        elif [[ "$?" -eq 2 ]]; then
            set_rule_context "$rule_type" "$rule_target"
            TOTAL_CHECKED=$((TOTAL_CHECKED + 1))
            TOTAL_SKIPPED=$((TOTAL_SKIPPED + 1))
            # Detail line for --verbose only: the grouped summary has no label
            # for a bundle skip, so an event there would leave an empty header.
            if [[ "$VERBOSE" -eq 1 ]]; then
                log_path_result bundle "$found_dir" "  $found_dir ($MSG_SKIP_APP_BUNDLE)"
            fi
            add_report_line "SKIP  $found_dir ($MSG_SKIP_APP_BUNDLE)"
            trace_event SKIP "$found_dir ($MSG_SKIP_APP_BUNDLE)"
            continue
        else
            trace_event SKIP "$found_dir (guard: $matched_pattern)"
            continue
        fi

        # Skip if a config-level prune zone covers this path.
        if is_pruned "$found_dir"; then
            record_prune "$found_dir"
            continue
        fi

        if keep_blocks "$found_dir"; then
            process_path "$found_dir"
            continue
        fi

        # Skip if a previously-kept path (static or earlier dynamic) already
        # covers this one — prevents the redundant child-of-node_modules storm.
        # Bypassed in uninstall mode: each previously-added child exclusion
        # must be removed individually, otherwise descendants of an excluded
        # parent would be left behind in tmutil's exclusion list.
        if [[ "${MODE}" != "uninstall" ]] && is_covered_by_kept "$found_dir" "$kept_file"; then
            trace_event SKIP "$found_dir (covered by a kept parent)"
            continue
        fi

        # Record before applying so later siblings/descendants in the same scan
        # see this path as "already kept". Skipped in uninstall mode so that no
        # descendant is suppressed.
        if [[ "${MODE}" != "uninstall" ]]; then
            printf '%s\n' "$found_dir" >> "$kept_file"
        fi

        process_path "$found_dir"
    done < "$sorted_results"
    if [[ "$UI" -eq 1 && "$candidate_count" -gt 0 ]]; then progress_step; fi
    clear_progress
    trace_event SCAN "end checked=${TOTAL_CHECKED} excluded=${TOTAL_EXCLUDED} already=${TOTAL_ALREADY} skipped=${TOTAL_SKIPPED} errors=${TOTAL_ERRORS} blocked=${TOTAL_BLOCKED}"

    flush_path_results
    status_prefetch_reset
    rm -f "$sorted_results" "$kept_file"
}

apply_static_paths() {
    ui_section "📁" "${MSG_STATIC}"

    if [[ -z "${CONF_PATHS}" ]]; then
        return 0
    fi

    # Read every static status once, in parallel, before any decision: the
    # per-path check then costs a table lookup instead of an XPC round trip.
    if [[ "${HAS_TMUTIL}" -eq 1 ]] && ensure_tmp_dir; then
        local status_list="${TMP_DIR}/status_static"
        status_prefetch_list "$status_list" "${CONF_PATHS}"
        status_prefetch_file "$status_list"
        rm -f "$status_list"
    fi

    trace_event STAGE "static paths"
    progress_start "${CONF_PATHS}"
    local static_path static_category static_context static_rules
    # Index the first category/context once, then emit a path and a metadata line
    # for each CONF_PATHS entry. Expanded glob matches can contain "|".
    static_rules="$(awk -F '|' '
        FILENAME != "-" {
            if ($1 == "path" && !($2 in categories)) {
                categories[$2] = $3
                context = $0
                sub(/^[^|]*[|][^|]*[|][^|]*[|]/, "", context)
                contexts[$2] = context
            }
            next
        }
        length {
            print $0
            print categories[$0] "|" contexts[$0]
        }
    ' /dev/fd/3 - 3<<RULES <<PATHS
${CONF_RULES}
RULES
${CONF_PATHS}
PATHS
)"
    while IFS= read -r static_path && IFS='|' read -r static_category static_context; do
        RULE_CATEGORY="$static_category"
        RULE_CONTEXT="$static_context"
        process_path "$static_path"
        progress_step
    done <<EOF
${static_rules}
EOF
    flush_path_results
    status_prefetch_reset
}

# True when $1 is an active static path| rule. A rule written with a trailing
# slash ($HOME/.gradle/) names the same directory.
retired_path_is_static_rule() {
    local static_rule
    while IFS= read -r static_rule; do
        [[ -z "$static_rule" ]] && continue
        [[ "${static_rule%/}" = "$1" ]] && return 0
    done <<EOF
${CONF_PATHS}
EOF
    return 1
}

# Removal of a retired exclusion, with keep rules out of the way (see
# migrate_retired_exclusions). CONF_KEEPS is restored when the function returns.
remove_retired_exclusion() {
    local CONF_KEEPS=""
    remove_exclusion "$1"
}

# Paths the catalog used to exclude and no longer does: former path| rules, and
# $HOME/.gradle, which the unguarded `.gradle` pattern matched as a whole.
# Apply / dry-run / uninstall drop them from tmutil when still present so an
# upgrade does not keep the old parent exclusion forever. Silent when the
# path is not currently excluded (simulation mode, fresh install, already migrated).
# A path the user still excludes with their own path| rule is left to the
# static pass (kept by apply, removed by --uninstall like any static rule).
# keep rules never block the removal: dropping a parent exclusion is what a
# keep on one of its descendants needs.
migrate_retired_exclusions() {
    local retired_path
    while IFS= read -r retired_path; do
        [[ -z "$retired_path" ]] && continue
        if retired_path_is_static_rule "$retired_path"; then
            continue
        fi
        if [[ ! -e "$retired_path" ]] && [[ "${FORCE}" -eq 0 ]]; then
            continue
        fi
        if tm_is_excluded "$retired_path"; then :; else
            local status=$?
            if [[ "$status" -gt 1 ]]; then
                record_error "$MSG_CHECK_FAILED $retired_path"
                continue
            fi
            [[ "$FORCE" -eq 0 ]] && continue
        fi
        RULE_CONTEXT="$MSG_RETIRED_EXCLUSION"
        RULE_CATEGORY=""
        log_info "  ${MSG_RETIRED_EXCLUSION} ${retired_path}"
        remove_retired_exclusion "$retired_path"
    done <<EOF
${HOME}/Library/Developer/CoreSimulator
${HOME}/.gradle
${HOME}/.cache/huggingface
${HOME}/Library/Application Support/Claude/vm_bundles
${HOME}/Library/Application Support/JetBrains/Toolbox/plugins
EOF
}

# Append one path to EXTRA_PATHS if not already listed (Bash 3.2 — no associative arrays)
extra_paths_append() {
    local x="$1"
    [[ -z "$x" ]] && return 0
    if [[ -n "${EXTRA_PATHS}" ]] && grep -Fqx "$x" <<<"${EXTRA_PATHS}" 2>/dev/null; then
        return 0
    fi
    if [[ -z "${EXTRA_PATHS}" ]]; then
        EXTRA_PATHS="$x"
    else
        EXTRA_PATHS="${EXTRA_PATHS}
$x"
    fi
}

collect_post_scan_paths() {
    EXTRA_PATHS=""
    RULE_CONTEXT=""
    RULE_CATEGORY=""
    local line tmp
    if [[ "${UI}" -eq 1 ]]; then
        start_activity "$MSG_UI_BREW"
    fi

    if command -v brew >/dev/null 2>&1; then
        line="$(brew --cache 2>/dev/null)" || line=""
        if [[ -n "$line" && -e "$line" ]]; then
            extra_paths_append "$line"
        fi
    fi

    clear_progress
    if [[ "$CONF_SCAN_IMAGES" -eq 0 ]]; then return 0; fi
    make_tmp_file tmp disk
    local image_errors rejected_images rejected_path
    make_tmp_file image_errors image_errors
    make_tmp_file rejected_images rejected_images
    # Stream directories and matching images from the same walk, NUL-delimited.
    # VM/disk bundle directories (sparsebundle, UTM, VMware, Parallels) are
    # candidates as a whole, whatever their size, and their contents stay pruned:
    # multi-part disks inside never fall under the size gate. Flat image files are
    # size-gated. A .vbox file is a candidate itself; when it sits in a folder
    # named after it (VirtualBox's <name>/<name>.vbox layout) that folder holds the
    # VM's disks and becomes the candidate instead, unless it is $HOME. Cloud-synced
    # trees (iCloud, File Provider CloudStorage) are pruned so nothing is downloaded.
    # --uninstall walks into UTM/VMware/Parallels bundles as before bundle support,
    # so a disk an older version excluded on its own is still found.
    local -a prune_names=(-name '*.sparsebundle')
    if [[ "$MODE" != uninstall ]]; then
        prune_names+=(-o -name '*.utm' -o -name '*.vmwarevm' -o -name '*.parallels' -o -name '*.pvm')
    fi
    show_scan_path "$HOME"
    if ! find "$HOME" -iname '*.photoslibrary' -prune -o \( -path '*/Mobile Documents/*' -o -path '*/Library/Mobile Documents/*' \
            -o -path '*/Library/CloudStorage/*' \) -prune -o \
        \( -type d -print0 \( \( "${prune_names[@]}" \) -prune \) \) -o \
        \( -type f \( -name '*.vmdk' -o -name '*.qcow2' -o -name '*.raw' -o -name '*.img' \
            -o -name '*.iso' -o -name '*.ova' \) -size +512M -print0 \) -o \
        \( -type f -name '*.vbox' -print0 \) \
        2>"$image_errors" | {
            local candidate vbox_dir home_dir="$HOME"
            while [[ "$home_dir" = */ ]]; do home_dir="${home_dir%/}"; done
            while IFS= read -r -d '' candidate; do
                if [[ -d "$candidate" ]]; then
                    [[ "$candidate" = *$'\n'* ]] || show_scan_path "$candidate"
                    case "$candidate" in
                        *.sparsebundle|*.utm|*.vmwarevm|*.parallels|*.pvm) ;;
                        *) continue ;;
                    esac
                fi
                # The find stream is NUL-delimited but the candidate batch file is
                # newline-delimited (Bash 3.2); a path containing a newline would
                # be split into bogus entries, so reject it explicitly.
                if [[ "$candidate" = *$'\n'* ]]; then
                    # This pipeline runs in a subshell. Keep a printable path
                    # for the parent, which owns the report and the exit status.
                    printf '%q\n' "$candidate" >> "$rejected_images"
                    continue
                fi
                if [[ "$candidate" = *.vbox && -f "$candidate" ]]; then
                    vbox_dir="${candidate%/*}"
                    while [[ "$vbox_dir" = */ ]]; do vbox_dir="${vbox_dir%/}"; done
                    if [[ -n "$vbox_dir" && "$vbox_dir" != "$home_dir" \
                        && "${vbox_dir##*/}.vbox" = "${candidate##*/}" ]]; then
                        # Uninstall also offers the file: it may be excluded on its own.
                        [[ "$MODE" = uninstall ]] && printf '%s/\n' "$candidate" >> "$tmp"
                        candidate="$vbox_dir"
                    fi
                fi
                # Trailing slash: sorted, a candidate is followed by its descendants.
                printf '%s/\n' "$candidate" >> "$tmp"
            done
        }; then
        record_scan_failure "$HOME" "$image_errors"
    fi
    while IFS= read -r rejected_path; do
        record_error "$MSG_SCAN_NEWLINE_PATH $rejected_path"
    done < "$rejected_images"
    clear_progress
    # Cap after dedup: sort -u drops exact duplicates and puts each candidate right
    # before its descendants, which one pass then drops as already covered, unless
    # the ancestor is protected by keep (then it is not excluded and they stay).
    # Uninstall keeps descendants and uses a higher cap (it only removes exclusions):
    # an older version may have excluded only the disk, or a disk past the 50th slot.
    # The cap stays finite: per-path processing cost grows quadratically.
    if ! LC_ALL=C sort -u -o "$tmp" "$tmp"; then
        record_error "$MSG_SCAN_FAILED $HOME"
    fi
    local kept=0 prev="" prev_checked=0 prev_blocked=0 cap="$IMAGE_CAP_APPLY"
    [[ "$MODE" = uninstall ]] && cap="$IMAGE_CAP_UNINSTALL"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        if [[ "$MODE" != uninstall && -n "$prev" && "$line" = "$prev"* ]]; then
            if [[ "$prev_checked" -eq 0 ]]; then
                prev_checked=1
                if keep_blocks "${prev%/}"; then prev_blocked=1; fi
            fi
            [[ "$prev_blocked" -eq 0 ]] && continue
        fi
        prev="$line" prev_checked=0 prev_blocked=0
        kept=$((kept + 1))
        if [[ "$kept" -le "$cap" ]]; then extra_paths_append "${line%/}"; fi
    done < "$tmp"
    if [[ "$kept" -gt "$cap" ]]; then
        if [[ "$MODE" = uninstall ]]; then
            add_report_line "LIMIT $MSG_IMAGE_LIMIT_UNINSTALL"
        else
            add_report_line "LIMIT $MSG_IMAGE_LIMIT"
        fi
    fi
    rm -f "$tmp"
}

apply_extra_paths() {
    if [[ -z "${EXTRA_PATHS}" ]]; then
        return 0
    fi

    ui_section "📦" "${MSG_EXTRA_PATHS}"

    if [[ "${HAS_TMUTIL}" -eq 1 ]] && ensure_tmp_dir; then
        local status_list="${TMP_DIR}/status_extra"
        status_prefetch_list "$status_list" "${EXTRA_PATHS}"
        status_prefetch_file "$status_list"
        rm -f "$status_list"
    fi

    progress_start "${EXTRA_PATHS}"
    local extra_path
    while IFS= read -r extra_path; do
        [[ -z "$extra_path" ]] && continue

        RULE_CONTEXT="$MSG_DISCOVERED | $extra_path"
        RULE_CATEGORY=""
        process_path "$extra_path"
        progress_step
    done <<EOF
${EXTRA_PATHS}
EOF
    flush_path_results
    status_prefetch_reset
}

# ---------------------------------------------------------------------------
# Report destination (CLI > env > config setting > built-in default)
# ---------------------------------------------------------------------------
# There is no CLI flag for the primary report file path; TM_EXCLUSIONS_REPORT
# is the env-level override. --desktop-report is the CLI flag for the Desktop copy.
resolve_report_out_path() {
    if [[ -n "${TM_EXCLUSIONS_REPORT:-}" ]]; then
        printf '%s' "${TM_EXCLUSIONS_REPORT}"
        return
    fi
    if [[ -n "${CONF_REPORT_PATH}" ]]; then
        printf '%s' "${CONF_REPORT_PATH}"
        return
    fi
    printf '%s' "${REPORT_FILE}"
}

# Write a report file readable by its owner only (#149). The report lists
# installed apps, PATH directories and project paths. An existing regular
# file is set to 0600 before it is truncated (a failed chmod leaves it
# untouched); a new file is created under umask 077. An existing non-regular
# target (/dev/null, a FIFO) is written as is, without chmod. Any failure
# returns non-zero (caller records the error).
write_private_report() {
    local dest="$1" content="$2"
    mkdir -p "$(dirname "${dest}")" 2>/dev/null || return 1
    if [[ -f "${dest}" ]]; then
        chmod 600 "${dest}" 2>/dev/null || return 1
    elif [[ ! -e "${dest}" ]]; then
        (umask 077; : > "${dest}") 2>/dev/null || return 1
        chmod 600 "${dest}" 2>/dev/null || return 1
    fi
    printf '%s\n' "${content}" > "${dest}" 2>/dev/null
}

# Archive the previous report before a new one replaces it: an existing
# regular file is renamed to report_YYYYMMDD.txt in the same directory, where
# YYYYMMDD is the date the previous report was written (its mtime). When that
# name is taken (several runs on one day), _2, _3, ... is appended so no
# archive is overwritten. Nothing happens when the destination is absent or is
# not a regular file (/dev/null, a FIFO) or is a symbolic link (the new report
# is written through the link). The previous report is set to 0600 before the
# rename so no world-readable copy is kept. Prints the archive path on success;
# returns non-zero when the rename fails (the caller warns and still writes).
archive_previous_report() {
    local dest="$1" dir stamp archive tmp dest_base n=1
    dest_base="$(printf '%s' "${1##*/}" | tr '[:upper:]' '[:lower:]')"
    # A symbolic link is left alone: the new report is written through it, so
    # renaming the link itself would leave the old report at its target.
    [[ -f "${dest}" && ! -L "${dest}" ]] || return 0
    dir="$(dirname "${dest}")"
    # BSD stat (macOS) first, then GNU date -r FILE; GNU `stat -f` means
    # something else, so only an 8-digit answer is trusted.
    stamp="$(stat -f '%Sm' -t '%Y%m%d' "${dest}" 2>/dev/null)" || stamp=""
    case "${stamp}" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
        *) stamp="$(date -r "${dest}" '+%Y%m%d' 2>/dev/null)" || stamp=""
           case "${stamp}" in
               [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
               *) stamp="$(date '+%Y%m%d')" ;;
           esac ;;
    esac
    # Owner-only before the rename (#149): an older 0644 report must not stay
    # world-readable in an archive that is never pruned. chmod keeps the mtime.
    chmod 600 "${dest}" 2>/dev/null || return 1
    # Step 1: take the previous report out of the way under a private name.
    # The rename is atomic, so of several runs aimed at the same report only
    # one gets it; the others find it gone and have nothing to archive.
    tmp="${dir}/.report_archiving.$$.${RANDOM}"
    while [[ -e "${tmp}" || -L "${tmp}" ]]; do tmp="${tmp}x"; done
    if ! mv -- "${dest}" "${tmp}" 2>/dev/null; then
        [[ -e "${dest}" ]] || return 0
        return 1
    fi
    # Step 2: claim a free archive name. `ln` never replaces an existing name
    # (a regular file, or a dangling symbolic link that -e would miss), so
    # concurrent runs in one directory cannot choose the same archive. A
    # filesystem without hard links falls back to `mv -n` (no clobber).
    while [[ "${n}" -le 1000 ]]; do
        archive="${dir}/report_${stamp}.txt"
        [[ "${n}" -eq 1 ]] || archive="${dir}/report_${stamp}_${n}.txt"
        n=$((n + 1))
        # The report's own name is free at this point (it was just renamed
        # away) but is where the new report goes: never archive onto it.
        # Compared case-insensitively: the default macOS volume folds case, so
        # REPORT_20260102.TXT and report_20260102.txt are the same file.
        if [[ "$(printf '%s' "${archive##*/}" | tr '[:upper:]' '[:lower:]')" = "${dest_base}" ]]; then continue; fi
        if [[ -e "${archive}" || -L "${archive}" ]]; then continue; fi
        if ln -- "${tmp}" "${archive}" 2>/dev/null; then
            rm -f -- "${tmp}" 2>/dev/null || true
            printf '%s' "${archive}"
            return 0
        fi
        # The name was taken meanwhile: try the next one.
        if [[ -e "${archive}" || -L "${archive}" ]]; then continue; fi
        # No hard links here: rename without clobbering.
        mv -n -- "${tmp}" "${archive}" 2>/dev/null || true
        if [[ ! -e "${tmp}" ]]; then
            printf '%s' "${archive}"
            return 0
        fi
    done
    # No archive name could be claimed: put the previous report back.
    mv -n -- "${tmp}" "${dest}" 2>/dev/null || true
    return 1
}

desktop_report_enabled() {
    # CLI flag always enables (there is no --no-desktop-report).
    if [[ "${DESKTOP_REPORT}" -eq 1 ]]; then
        return 0
    fi
    # When the env var is set (even to 0), it overrides config.
    if [[ -n "${TM_EXCLUSIONS_REPORT_DESKTOP+x}" ]]; then
        if [[ "${TM_EXCLUSIONS_REPORT_DESKTOP}" = "1" ]]; then
            return 0
        fi
        return 1
    fi
    if [[ "${CONF_DESKTOP_REPORT}" -eq 1 ]]; then
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Inventory (informational)
# ---------------------------------------------------------------------------
# The inventory is opt-in (#152): --inventory or setting|inventory|true.
# TM_EXCLUSIONS_SKIP_INVENTORY=1 still wins over both (build_inventory_section).
inventory_enabled() {
    [[ "${INVENTORY}" -eq 1 || "${CONF_INVENTORY}" -eq 1 ]]
}

# Width used to wrap the inventory lists: terminal width when the caller
# reports stdout as a terminal ($1 = 1 — evaluated outside any $(...), since
# inside a command substitution [[ -t 1 ]] is always false), otherwise the
# standard report width.
report_columns() {
    local cols=80
    if [[ "${1:-0}" = "1" ]]; then
        cols="$(tput cols 2>/dev/null || printf '80')"
    fi
    case "$cols" in
        ''|*[!0-9]*) cols=80 ;;
    esac
    if [[ "$cols" -lt 20 ]]; then cols=80; fi
    printf '%s' "$cols"
}

# Wrap newline-separated names (stdin) into comma-separated lines no wider
# than $1. Names are never split and the last item of each line carries no
# trailing comma. Only empty lines are dropped: a name made of blanks is kept.
wrap_name_list() {
    awk -v width="$1" '
        length($0) { names[++n] = $0 }
        END {
            line = ""
            for (i = 1; i <= n; i++) {
                if (line == "") {
                    line = names[i]
                } else if (length(line) + 2 + length(names[i]) <= width) {
                    line = line ", " names[i]
                } else {
                    print line
                    line = names[i]
                }
            }
            if (line != "") print line
        }
    '
}

# One wrapped inventory block: "<label> (<count>):" followed by the names,
# indented by two spaces and wrapped so that the indented lines stay within
# $3. $1 is the brew list flag (--cask / --formula).
brew_list_block() {
    local names count wrap_width
    names="$(brew list "$1" 2>/dev/null || true)"
    count="$(printf '%s\n' "$names" | awk 'NF { n++ } END { print n + 0 }')"
    printf '%s (%s):' "$2" "$count"
    if [[ "$count" -gt 0 ]]; then
        # The two-space indent counts toward the line width.
        wrap_width=$(( $3 - 2 ))
        [[ "$wrap_width" -lt 10 ]] && wrap_width=10
        printf '\n%s\n' "$(printf '%s\n' "$names" | wrap_name_list "$wrap_width" | sed 's/^/  /')"
    fi
}

# .app bundles under the given roots, up to two levels deep (e.g.
# /Applications/Foo.app and /Applications/Utilities/Bar.app), NUL-separated so
# any file name (spaces, newlines) survives. Bundles are never descended into,
# so nested helper apps are not listed. Symbolic links are followed (find -L):
# on recent macOS, Safari.app and Feedback Assistant.app are links into the
# cryptex volume, and a folder that is a link may hold apps; only links that
# resolve to a directory count, broken ones are ignored. The depth limit also
# bounds any symlink loop. Missing or unreadable roots are skipped.
list_app_bundles() {
    local root
    for root in "$@"; do
        [[ -d "$root" ]] || continue
        # Trailing slash: also follow a root that is itself a symlink.
        find -L "${root%/}/" -mindepth 1 -maxdepth 2 -type d -name '*.app' -prune -print0 2>/dev/null || true
    done
}

# Inventory of installed applications with their disk usage: "<label> (<n>):"
# then one "  <size><TAB><path>" line per bundle, sorted by path. Sizes come from
# a single `du -sh -H` pass (-H: a link is measured as its target, not as 0B);
# xargs only batches it when the argument list is huge, so the cost stays
# bounded. A bundle whose size cannot be read shows "-": an unreadable
# subdirectory makes du exit non-zero while still printing a PARTIAL total, so
# when the grouped pass fails every bundle is measured again on its own and
# only measurements with a zero status are kept. A path containing a newline
# would break du's line output, so it is always measured by its own du call
# and shown with the newline written as \n. Prints a notice instead when no
# bundle is found.
build_apps_inventory() {
    local -a plain=()
    local p count=0 size sizes="" rows="" disp out grouped_rc=0
    while IFS= read -r -d '' p; do
        count=$((count + 1))
        size=""
        case "$p" in
            *$'\n'*)
                # Only the first output line carries the size; a non-zero
                # status (partial total) means "unknown", and must not abort.
                if out="$(du -sh -H -- "$p" 2>/dev/null)"; then
                    size="${out%%$'\t'*}"
                else
                    size="-"
                fi
                [[ -z "$size" ]] && size="-"
                disp="${p//$'\n'/\\n}"
                ;;
            *)
                plain[${#plain[@]}]="$p"
                disp="$p"
                ;;
        esac
        # "<path>\001<size>", size when already known else empty. The size
        # never contains \001 but a path may (like tabs, newlines): the awk
        # below splits at the LAST \001.
        rows="${rows}${disp}"$'\001'"${size}"$'\n'
    done < <(list_app_bundles "$@")
    if [[ "$count" -eq 0 ]]; then
        printf '%s\n' "${MSG_INVENTORY_APPS_NONE}"
        return 0
    fi
    if [[ "${#plain[@]}" -gt 0 ]]; then
        # NUL-separated so names with spaces are safe. A failing du (xargs
        # exits non-zero) must not abort the report, but its totals may be
        # partial: fall back to one du per bundle and keep only the clean ones.
        sizes="$(printf '%s\0' "${plain[@]}" | xargs -0 du -sh -H -- 2>/dev/null)" || grouped_rc=$?
        if [[ "$grouped_rc" -ne 0 ]]; then
            sizes=""
            for p in "${plain[@]}"; do
                if out="$(du -sh -H -- "$p" 2>/dev/null)"; then
                    sizes="${sizes}${out}"$'\n'
                fi
            done
        fi
    fi
    printf '%s (%s):\n' "${MSG_INVENTORY_APPS}" "$count"
    # Sizes travel through the environment: awk -v would interpret backslashes.
    printf '%s' "$rows" | LC_ALL=C sort | DU_SH_OUT="$sizes" awk '
        BEGIN {
            sep = sprintf("%c", 1)
            n = split(ENVIRON["DU_SH_OUT"], lines, "\n")
            for (i = 1; i <= n; i++) {
                t = index(lines[i], "\t")
                if (t > 1) size[substr(lines[i], t + 1)] = substr(lines[i], 1, t - 1)
            }
        }
        length($0) {
            for (k = length($0); k > 0; k--) if (substr($0, k, 1) == sep) break
            if (k == 0) next
            path = substr($0, 1, k - 1)
            s = substr($0, k + 1)
            if (s == "") s = (path in size ? size[path] : "-")
            printf "  %s\t%s\n", s, path
        }
    '
}

# Physical path of existing directory $1 (symbolic links, "..", "//" and
# trailing slashes resolved): the identity of a directory, whatever its
# spelling. Printed followed by a literal "x" sentinel, which the caller must
# strip (phys="${phys%x}") after its command substitution: $(...) removes
# trailing newlines, which would merge "dir" and a sibling named "dir<LF>".
# One subshell per call.
physical_dir() {
    local out
    out="$(CDPATH='' cd -P -- "$1" >/dev/null 2>&1 && pwd -P && printf x)" || return 1
    printf '%sx' "${out%$'\n'x}"
}

# Colon-separated PATH string ($1) as NUL-separated "<entry>" "<physical path>"
# pairs of usable directories. Duplicates are dropped on the PHYSICAL
# directory, so a symbolic link, "//dir" or "a/../dir" to an already listed
# directory counts once; the first occurrence (and its PATH spelling, minus
# trailing slashes) is kept, in PATH order. Skipped entries are empty (the
# current directory), relative (they depend on the working directory) and not
# an existing directory. NUL-separated so a name with a newline survives.
list_path_dirs() {
    local -a seen=()
    local entry phys i dup
    while IFS= read -r -d ':' entry; do
        [[ "$entry" = /* ]] || continue
        while [[ "$entry" = ?*/ ]]; do entry="${entry%/}"; done
        phys="$(physical_dir "$entry")" || continue
        phys="${phys%x}"
        dup=0
        i=0
        while [[ "$i" -lt "${#seen[@]}" ]]; do
            if [[ "${seen[$i]}" = "$phys" ]]; then dup=1; break; fi
            i=$((i + 1))
        done
        [[ "$dup" -eq 1 ]] && continue
        seen[${#seen[@]}]="$phys"
        printf '%s\0%s\0' "$entry" "$phys"
    done < <(printf '%s:' "$1")
}

# Executable files directly inside directory $1, one name per line, sorted.
# One pass of shell tests over a glob (no find/ls, no fork per file): a
# directory of thousands of tools stays fast. `-f` and `-x` follow symbolic
# links, so a link to an executable (Homebrew's bin/) counts while a broken
# link, a link to a directory or a non-executable file does not. A newline in a
# name is written as \n so every name stays on one line.
list_dir_executables() {
    local f name
    local -a names=()
    for f in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        [[ -f "$f" && -x "$f" ]] || continue
        name="${f##*/}"
        names[${#names[@]}]="${name//$'\n'/\\n}"
    done
    [[ "${#names[@]}" -gt 0 ]] || return 0
    printf '%s\n' "${names[@]}" | LC_ALL=C sort
}

# Survey of the command-line tools installed in the PATH directories.
# $1 is the width of the wrapped lists. Standard system directories
# (TM_EXCLUSIONS_SYSTEM_PATHS, default /bin:/sbin:/usr/bin:/usr/sbin) only get
# their binary count: "[sys] <dir> (<n> binaries — omitted)". Every other
# directory is a toolchain one and gets "[dev] <dir> (<n> binaries):" followed
# by the tool names, wrapped like the Homebrew lists.
build_path_tools_inventory() {
    local width="${1:-80}" sys_dirs dir phys names count word wrap_width found=0
    local s sp is_sys shown
    local -a sys_phys=()
    sys_dirs="${TM_EXCLUSIONS_SYSTEM_PATHS:-/bin:/sbin:/usr/bin:/usr/sbin}"
    # System directories by physical identity, resolved once: an alias of one
    # (symbolic link, "//", "..") is a system directory too.
    while IFS= read -r -d ':' s; do
        [[ "$s" = /* ]] || continue
        sp="$(physical_dir "$s")" || continue
        sp="${sp%x}"
        sys_phys[${#sys_phys[@]}]="$sp"
    done < <(printf '%s:' "$sys_dirs")
    wrap_width=$(( width - 4 ))
    [[ "$wrap_width" -lt 10 ]] && wrap_width=10
    printf '%s:\n' "${MSG_INVENTORY_PATH}"
    while IFS= read -r -d '' dir && IFS= read -r -d '' phys; do
        found=1
        # A newline in the directory name is written as \n (one line each).
        shown="${dir//$'\n'/\\n}"
        names="$(list_dir_executables "$dir")"
        count="$(printf '%s\n' "$names" | awk 'length($0) { n++ } END { print n + 0 }')"
        word="${MSG_INVENTORY_PATH_BINARIES}"
        [[ "$count" -eq 1 ]] && word="${MSG_INVENTORY_PATH_BINARY}"
        is_sys=0
        for s in ${sys_phys[@]+"${sys_phys[@]}"}; do
            if [[ "$s" = "$phys" ]]; then is_sys=1; break; fi
        done
        if [[ "$is_sys" -eq 1 ]]; then
            printf '[sys] %s (%s %s — %s)\n' "$shown" "$count" "$word" "${MSG_INVENTORY_PATH_OMITTED}"
        else
            printf '[dev] %s (%s %s)' "$shown" "$count" "$word"
            if [[ "$count" -gt 0 ]]; then
                printf ':\n%s\n' "$(printf '%s\n' "$names" | wrap_name_list "$wrap_width" | sed 's/^/  /')"
            else
                printf '\n'
            fi
        fi
    done < <(list_path_dirs "${PATH:-}")
    if [[ "$found" -eq 0 ]]; then
        printf '  %s\n' "${MSG_INVENTORY_PATH_NONE}"
    fi
}

build_inventory_section() {
    local stdout_tty="${1:-0}" width path_total path_dirs p oifs
    printf '=== Inventory (informational) ===\n'
    if [[ "${TM_EXCLUSIONS_SKIP_INVENTORY:-}" = "1" ]]; then
        printf '(skipped: TM_EXCLUSIONS_SKIP_INVENTORY=1)\n'
        return 0
    fi
    if [[ -d /Applications ]]; then
        printf '/Applications (top-level): %s\n' \
            "$(find /Applications -maxdepth 1 -mindepth 1 2>/dev/null | wc -l | tr -d '[:space:]' || true)"
    fi
    build_apps_inventory /Applications "${HOME}/Applications"
    if command -v brew >/dev/null 2>&1; then
        width="$(report_columns "$stdout_tty")"
        printf '%s\n' "$(brew_list_block --cask 'Homebrew casks' "$width")"
        printf '%s\n' "$(brew_list_block --formula 'Homebrew formulas' "$width")"
    else
        printf 'Homebrew: not installed (brew not found in PATH), cask/formula lists skipped.\n'
    fi
    path_total="$(printf '%s' "${PATH:-}" | awk -F: '{print NF}')"
    path_dirs=0
    oifs="${IFS}"
    IFS=':'
    for p in ${PATH:-}; do
        [[ -d "$p" ]] && path_dirs=$((path_dirs + 1))
    done
    IFS="${oifs}"
    printf 'PATH: %s existing directories (of %s colon-separated entries)\n' "$path_dirs" "$path_total"
    if [[ "${QUIET}" -eq 0 ]]; then
        build_path_tools_inventory "$(report_columns "$stdout_tty")"
    fi
}

# Interactive runs get the inventory inline (first line of $1 is the report
# header, skipped here in favour of the localized section title).
ui_print_inventory() {
    ui_section "🍺" "${MSG_UI_INVENTORY}"
    printf '%s\n' "$1" | tail -n +2 | while IFS= read -r line; do
        printf '  %s\n' "$line"
    done
}

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
# Details lines grouped under `── Category ──` subheadings, categories in order
# of first appearance and lines in processing order (#46).
group_report_details() {
    if [[ -z "${REPORT_GROUPED}" ]]; then
        printf '%s' "${REPORT_LINES}"
        return 0
    fi
    printf '%s' "${REPORT_GROUPED}" | awk -F '\t' '
        NF >= 2 {
            c = $1
            if (!(c in known)) { known[c] = 1; cats[++nc] = c }
            l = $0
            sub(/^[^\t]*\t/, "", l)
            lines[c, ++rows[c]] = l
        }
        END {
            for (i = 1; i <= nc; i++) {
                c = cats[i]
                if (i > 1) print ""
                print "── " c " ──"
                for (r = 1; r <= rows[c]; r++) print lines[c, r]
            }
        }'
}

generate_report() {
    RULE_CONTEXT=""
    RULE_CATEGORY=""
    local report="" console_report=""
    local dry_run_note=""
    local excluded_label="${MSG_REPORT_EXCLUDED}"
    local inv du_sec size_lines out_path archived_path path_total path_dirs p szk sh total_k desk_copy
    local space_label banner_path report_saved=0 space_line="" tip_path=""
    local ondisk_disp="" blocked_disp="" ondisk_kinds=AN ondisk_line="" blocked_line="" quiet_report=""
    local stdout_tty=0
    # Evaluated here, in the main shell: inside $(...) stdout is a pipe and
    # [[ -t 1 ]] would always be false.
    [[ -t 1 ]] && stdout_tty=1

    if inventory_enabled; then
        start_activity "$MSG_UI_INVENTORY"
        inv="$(build_inventory_section "$stdout_tty")"
        clear_progress
        if [[ "${UI}" -eq 1 ]]; then
            ui_print_inventory "$inv"
        fi
    else
        # Not collected: no per-app du, no `brew list`, no PATH survey (#152).
        # `brew --cache` still runs later, for cache discovery. One line in the
        # saved report says how to enable the inventory; the terminal stays silent.
        inv="=== Inventory (informational) ===
(not collected: add --inventory or setting|inventory|true to include it)"
    fi
    if [[ "${UI}" -eq 1 ]]; then
        ui_section "📝" "$MSG_UI_REPORT"
    fi

    if [ "${DRY_RUN}" -eq 1 ]; then
        dry_run_note=" (dry-run)"
        excluded_label="${MSG_REPORT_WOULD_EXCLUDE}"
    elif [[ "${MODE}" = "report-only" ]]; then
        excluded_label="${MSG_REPORT_NEED_EXCLUSION}"
    fi

    finalize_du_paths
    du_sec=""
    size_lines=""
    if [[ "${TM_EXCLUSIONS_SKIP_DU:-}" = "1" ]]; then
        du_sec="
=== Disk usage (paths touched in this run, present on disk) ===
(skipped: TM_EXCLUSIONS_SKIP_DU=1)"
    elif [[ -n "${DU_PATHS}" ]]; then
        du_sec="
=== Disk usage (paths touched in this run, present on disk) ==="
        while IFS= read -r p; do
            [[ -z "$p" || ! -e "$p" ]] && continue
            # Reuse the size recorded while the path was processed (#45); only an
            # unrecorded path falls back to a fresh du, recorded so du_total_kb
            # does not walk it again. `--` is applied inside du_size_kb;
            # unreadable children must not abort.
            if ! szk="$(du_size_lookup_raw "$p")"; then
                szk="$(du_size_kb "$p" mark)"
                du_size_record "$p" "$szk"
            fi
            case "${szk%!}" in
                ''|*[!0-9]*) continue ;;
            esac
            if [[ "$szk" = *'!' ]]; then
                sh="$(format_size_kb "${szk%!}" floor)"
            else
                sh="$(format_size_kb "$szk")"
            fi
            du_sec+=$'\n'"${sh}"$'\t'"${p}"
        done <<EOF
${DU_PATHS}
EOF
        # The detail total is computed ONCE here (du_total_kb skips paths deleted
        # since their measurement, exactly like the per-path lines above). It
        # sums every listed path whatever its status; the honest per-status
        # figures of the counters are computed below.
        total_k="$(du_total_kb)"
        du_sec="${du_sec}
Total (sum of du -sk, KiB): ${total_k}
"
    fi

    # Disk size per exclusion status (#44, #45), from the sizes recorded while
    # the paths were processed. Computed once; the report counters and the
    # interactive banner both print these exact strings. Not shown in uninstall
    # mode or when du is disabled.
    # - Excluded on disk: paths already excluded plus those added by this run;
    #   in dry-run and audit nothing is added, so only the already excluded.
    # - New this run: simulated in dry-run, "needing exclusion" in audit mode.
    # - Under blocked or failed rules: shown only when such a path was met; an
    #   upper bound, since a blocked rule may cover children already excluded.
    if du_enabled && [[ "${MODE}" != "uninstall" ]]; then
        if [[ "${DRY_RUN}" -eq 1 || "${MODE}" = "report-only" ]]; then ondisk_kinds=A; fi
        space_figure "$ondisk_kinds"
        ondisk_disp="$SPACE_FIG"
        ondisk_line="
${MSG_REPORT_SIZE_ONDISK} ${ondisk_disp}"
        if [[ $((BLKD_TRACKED + BLKD_UNTRACKED)) -gt 0 ]]; then
            space_figure B
            blocked_disp="$SPACE_FIG"
            blocked_line="
${MSG_REPORT_SIZE_BLOCKED} ${blocked_disp}"
        fi
    fi
    excl_space_display
    space_label="${MSG_UI_SPACE_EXCLUDED}"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        space_label="${MSG_UI_SPACE_SIMULATED}"
    elif [[ "${MODE}" = "report-only" ]]; then
        space_label="${MSG_UI_SPACE_NEEDED}"
    fi
    if [[ -n "${SPACE_EXCL_DISP}" ]]; then
        space_line="
${space_label} ${SPACE_EXCL_DISP}"
    fi
    size_lines="${ondisk_line}${space_line}${blocked_line}"

    # Archive the previous report before the new text is assembled, so an
    # archive failure counted by record_error shows in the saved report too.
    out_path="$(resolve_report_out_path)"
    archived_path=""
    if [[ -f "${out_path}" ]]; then
        archived_path="$(archive_previous_report "${out_path}")" || {
            archived_path=""
            record_error "${MSG_ERROR_REPORT_ARCHIVE} ${out_path}"
        }
    fi

    report="${MSG_REPORT_TITLE}
Host: $(hostname 2>/dev/null || echo unknown)
User: $(id -un 2>/dev/null || echo unknown)
${PROGRAM_NAME} $(display_version)
Date: $(date '+%Y-%m-%d %H:%M:%S')
Mode: ${MODE}${dry_run_note}

${MSG_REPORT_CHECKED} ${TOTAL_CHECKED}
${excluded_label} ${TOTAL_EXCLUDED}
${MSG_REPORT_ALREADY} ${TOTAL_ALREADY}
${MSG_REPORT_SKIPPED} ${TOTAL_SKIPPED}
${MSG_REPORT_PRUNED} ${TOTAL_PRUNED}
${MSG_REPORT_ERRORS} ${TOTAL_ERRORS}
${MSG_REPORT_BLOCKED} ${TOTAL_BLOCKED}
${MSG_REPORT_NOT_FOUND} ${TOTAL_NOT_FOUND}${size_lines}"

    if [[ "${MODE}" = "uninstall" ]]; then
        report="${report}
${MSG_REPORT_REMOVED} ${TOTAL_REMOVED}"
    fi

    console_report="$report"

    report="${report}

${inv}"

    if [[ -n "${du_sec}" ]]; then
        report="${report}${du_sec}"
    fi

    if [[ -n "${REPORT_LINES}" ]]; then
        report="${report}

Details:
$(group_report_details)"
    fi

    report="${report}

=== ${MSG_REPORT_RULE_SUMMARY} ==="
    if [[ -n "$RULE_SUMMARY" ]]; then
        local summary
        summary="$(awk '
            NF { if (!($0 in counts)) keys[++n] = $0; counts[$0]++ }
            END { for (i = 1; i <= n; i++) printf "%d\t%s\n", counts[keys[i]], keys[i] }
        ' <<EOF
${RULE_SUMMARY}
EOF
)"
        report+=$'\n'"${summary}"
    else
        report="${report}
${MSG_REPORT_RULE_SUMMARY_EMPTY}"
    fi

    # Write the report before the banner so the banner only advertises a file
    # that really exists (#44).
    if write_private_report "${out_path}" "$report"; then
        report_saved=1
        if [[ -n "${archived_path}" ]]; then
            log_info "${MSG_REPORT_ARCHIVED} ${archived_path}"
        fi
    elif [[ -n "${archived_path}" ]]; then
        # The new report could not be written: put the previous one back so a
        # failed run never leaves the destination empty. A destination that
        # holds content now (published by a concurrent run) is left alone; the
        # previous report then stays in its archive.
        # When it is not put back (content there already, or the move fails),
        # say where the previous report went instead of leaving it unannounced.
        if [[ -s "${out_path}" ]] || ! mv -f -- "${archived_path}" "${out_path}" 2>/dev/null; then
            log_info "${MSG_REPORT_ARCHIVED} ${archived_path}"
        fi
    fi

    if [[ "${UI}" -eq 1 ]]; then
        banner_path=""
        if [[ "$report_saved" -eq 1 ]]; then banner_path="$out_path"; fi
        tip_path="${EXCL_FIRST_PATH:-$TIP_PATH}"
        ui_summary "$excluded_label" "$ondisk_disp" "$space_label" "$SPACE_EXCL_DISP" "$banner_path" "$tip_path" "$blocked_disp"
    elif [[ "$QUIET" -eq 1 ]]; then
        # --quiet stdout keeps its short form: the new-this-run and blocked
        # size lines stay in the saved report file only.
        quiet_report="${report/"$space_line"/}"
        printf '\n%s\n' "${quiet_report/"$blocked_line"/}"
    elif [[ "$VERBOSE" -eq 1 ]]; then
        printf '\n%s\n' "$report"
    else
        printf '\n%s\n' "$console_report"
    fi

    if [[ "$report_saved" -eq 1 ]]; then
        # The interactive banner already shows the report path.
        if [[ "${UI}" -eq 0 ]]; then
            log_info ""
            log_info "${MSG_REPORT_SAVED} ${out_path}"
        fi
    else
        record_error "${MSG_ERROR_REPORT_WRITE} ${out_path}"
        # Keep the detailed results accessible if the compact view cannot link a file.
        if [[ "${UI}" -eq 1 || ( "$VERBOSE" -eq 0 && "$QUIET" -eq 0 ) ]]; then printf '\n%s\n' "$report"; fi
    fi

    if desktop_report_enabled; then
        desk_copy="${HOME}/Desktop/tm-exclusions_last_report.txt"
        if write_private_report "${desk_copy}" "$report"; then
            log_info "${MSG_REPORT_DESKTOP_COPY} ${desk_copy}"
        else
            record_error "${MSG_ERROR_REPORT_WRITE} ${desk_copy}"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Help and version
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Read-only inspection and cleanup commands: --status (#224), --audit (#207,
# #208) and --clean-stale (#232). None of them runs the scan, writes the saved
# run report or touches the configuration; only --clean-stale can change
# Time Machine state, and only after an interactive confirmation.
# ---------------------------------------------------------------------------

# Quote $1 for a POSIX shell: single quotes, each embedded ' written as '\''.
# Tabs and any other byte stay literal inside the quotes, so the result can be
# pasted into a terminal as is.
sh_quote() {
    local s="$1" q="'" bs=$'\\'
    s="${s//$q/${q}${bs}${q}${q}}"
    printf "'%s'" "$s"
}

# Write one result line on stdout unless --quiet.
audit_say() {
    [[ "${QUIET}" -eq 0 ]] || return 0
    printf '%s\n' "$*"
}

# ---- status (#224) --------------------------------------------------------

STATUS_UNKNOWN=0

# Print "<status>  <display>" for the item at absolute path $1. The status comes
# from the existing reader (cache first, then tmutil); an unreadable or
# unrecognized answer is "unknown", never "included".
status_show_item() {
    local abs="$1" shown="$2" rc=0 label
    tm_is_excluded "$abs" || rc=$?
    case "$rc" in
        0) label="$MSG_STATUS_EXCLUDED" ;;
        1) label="$MSG_STATUS_INCLUDED" ;;
        *) label="$MSG_STATUS_UNKNOWN"; STATUS_UNKNOWN=$((STATUS_UNKNOWN + 1)) ;;
    esac
    printf '%s  %s\n' "$label" "$shown"
}

# Write the entries of directory $1 (with a trailing slash), NUL-terminated and
# in byte order: regular names first, then dot names. A glob sees every name
# (spaces, tabs, newlines), hidden ones included, and never "." or "..".
status_list_children() {
    local dir="$1" f
    (
        LC_ALL=C
        for f in "$dir"* "$dir".[!.]* "$dir"..?*; do
            [[ -e "$f" || -L "$f" ]] || continue
            printf '%s\0' "${f#"$dir"}"
        done
    )
}

cmd_status() {
    local target="$1" children="$2" abs dabs ddisp names="" name n=0 list=""
    STATUS_UNKNOWN=0
    if [[ -z "$target" ]]; then
        log_error "$MSG_STATUS_PATH_REQUIRED"
        return 1
    fi
    check_environment
    if [[ "${HAS_TMUTIL}" -ne 1 ]]; then
        return 1
    fi
    if [[ ! -e "$target" && ! -L "$target" ]]; then
        log_error "$MSG_STATUS_NOT_FOUND $target"
        return 1
    fi
    # tmutil is given an absolute path; a trailing slash stays part of it.
    case "$target" in
        /*) abs="$target" ;;
        *) abs="${PWD%/}/$target" ;;
    esac
    status_show_item "$abs" "$target"
    if [[ "$children" -eq 1 ]]; then
        if [[ ! -d "$target" ]]; then
            log_error "$MSG_STATUS_CHILDREN_NOT_DIR $target"
            return 1
        fi
        if [[ ! -r "$target" || ! -x "$target" ]]; then
            log_error "$MSG_STATUS_LIST_FAILED $target"
            return 1
        fi
        dabs="$abs"; ddisp="$target"
        case "$dabs" in */) ;; *) dabs="${dabs}/" ;; esac
        case "$ddisp" in */) ;; *) ddisp="${ddisp}/" ;; esac
        make_tmp_file names status.names || return 1
        status_list_children "$dabs" > "$names" || return 1
        make_tmp_file list status.list || return 1
        while IFS= read -r -d '' name; do
            n=$((n + 1))
            case "$name" in *$'\n'*) continue ;; esac
            printf '%s\n' "${dabs}${name}" >> "$list"
        done < "$names"
        if [[ "$n" -eq 0 ]]; then
            printf '%s\n' "$MSG_STATUS_EMPTY_DIR"
        else
            status_prefetch_file "$list"
            while IFS= read -r -d '' name; do
                status_show_item "${dabs}${name}" "${ddisp}${name}"
            done < "$names"
        fi
    fi
    if [[ "$STATUS_UNKNOWN" -gt 0 ]]; then
        log_error "$MSG_STATUS_UNKNOWN_SUMMARY $STATUS_UNKNOWN"
        return 1
    fi
    return 0
}

# ---- readers shared by --audit, --clean-stale and --export-fixed-paths -----

# Paths carrying the sticky exclusion attribute, from the Spotlight metadata
# index, NUL-delimited on stdout. Status: 0 = answered, 2 = no usable index
# (mdfind missing, indexing disabled), 1 = the query failed. This is the
# wrapper tests stub (a fake `mdfind` first in PATH).
# TM_EXCLUSIONS_MDFIND names another query command (tests).
tm_index_excluded_paths() {
    local finder="${TM_EXCLUSIONS_MDFIND:-mdfind}"
    command -v "$finder" >/dev/null 2>&1 || return 2
    if command -v mdutil >/dev/null 2>&1; then
        case "$(mdutil -s / 2>/dev/null)" in
            *[Dd]isabled*) return 2 ;;
        esac
    fi
    "$finder" -0 'com_apple_backup_excludeItem = "com.apple.backupd"' 2>/dev/null || return 1
}

# Fixed-path exclusions (`tmutil addexclusion -p`) live in the SkipPaths array
# of the system Time Machine preferences. TM_EXCLUSIONS_TM_PLIST points the
# reader at another file (tests); the structured read goes through plutil, one
# array element at a time, so a path with spaces, quotes, commas or
# parentheses is never split by this script.
TM_PREFS_PLIST="${TM_EXCLUSIONS_TM_PLIST:-/Library/Preferences/com.apple.TimeMachine.plist}"
FIXED_STATE=""        # ok | absent | missing | denied | failed
FIXED_PATHS=""        # newline-terminated list, valid single-line absolute paths
FIXED_SKIPPED=0       # entries that cannot be represented in that list

# Read the fixed-path list without elevation. Sets FIXED_STATE, FIXED_PATHS and
# FIXED_SKIPPED; always returns 0. A denied or failed read is never an empty
# list: the caller tells the states apart.
tm_read_fixed_paths() {
    local plist="$TM_PREFS_PLIST" count="" raw="" value="" rc=0 i=0
    FIXED_STATE=""
    FIXED_PATHS=""
    FIXED_SKIPPED=0
    if [[ ! -e "$plist" ]]; then
        FIXED_STATE=missing
        return 0
    fi
    if [[ ! -r "$plist" ]]; then
        FIXED_STATE=denied
        return 0
    fi
    if ! command -v plutil >/dev/null 2>&1; then
        FIXED_STATE=failed
        return 0
    fi
    count="$(plutil -extract SkipPaths raw -expect array -o - "$plist" 2>&1)" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        case "$count" in
            *"Operation not permitted"*|*"Permission denied"*|*"not permitted"*) FIXED_STATE=denied ;;
            *"No value at that key path"*|*"invalid key path"*) FIXED_STATE=absent ;;
            *"No such file"*|*"does not exist"*) FIXED_STATE=missing ;;
            *) FIXED_STATE=failed ;;
        esac
        return 0
    fi
    case "$count" in
        ''|*[!0-9]*) FIXED_STATE=failed; return 0 ;;
    esac
    if [[ "$count" -gt 0 ]] && ! make_tmp_file raw audit.fixed.raw; then
        FIXED_STATE=failed
        return 0
    fi
    while [[ "$i" -lt "$count" ]]; do
        if ! plutil -extract "SkipPaths.${i}" raw -expect string -n -o - "$plist" > "$raw" 2>/dev/null; then
            FIXED_STATE=failed
            FIXED_PATHS=""
            return 0
        fi
        i=$((i + 1))
        # -n suppresses plutil's terminator. Reading through EOF preserves tabs
        # and trailing newlines; a NUL in the plist value is itself invalid.
        if IFS= read -r -d '' value < "$raw"; then
            FIXED_SKIPPED=$((FIXED_SKIPPED + 1))
            continue
        fi
        case "$value" in
            *$'\n'*) FIXED_SKIPPED=$((FIXED_SKIPPED + 1)); continue ;;
            /*) ;;
            *) FIXED_SKIPPED=$((FIXED_SKIPPED + 1)); continue ;;
        esac
        FIXED_PATHS="${FIXED_PATHS}${value}"$'\n'
    done
    FIXED_STATE=ok
    return 0
}

# Explain a fixed-path source that could not be read, on stderr.
audit_fixed_unavailable() {
    case "$FIXED_STATE" in
        missing) log_error "$MSG_FIXED_MISSING" ;;
        denied) log_error "$MSG_FIXED_DENIED"; log_error "$MSG_FIXED_HINT" ;;
        *) log_error "$MSG_FIXED_FAILED"; log_error "$MSG_FIXED_HINT" ;;
    esac
}

cmd_export_fixed_paths() {
    local dest="$1" path paths template rule label shown
    local home_token
    home_token="\$HOME"

    if [[ -e "$dest" || -L "$dest" ]]; then
        log_error "$MSG_FIXED_EXPORT_EXISTS $dest"
        return 1
    fi

    tm_read_fixed_paths
    case "$FIXED_STATE" in
        ok|absent) ;;
        *) audit_fixed_unavailable; return 1 ;;
    esac

    load_config
    [[ "$TOTAL_ERRORS" -eq 0 ]] || return 1
    # Strip trailing slashes while preserving the root path.
    if ! paths="$(printf '%s' "$FIXED_PATHS" | LC_ALL=C sed 's:/*$::; s:^$:/:' | LC_ALL=C sort -u)"; then
        log_error "$MSG_FIXED_EXPORT_BUILD_FAILED"
        return 1
    fi

    printf -v template '# %s\n# %s\n\n' "$MSG_FIXED_EXPORT_HEADER" "$MSG_FIXED_EXPORT_REVIEW"
    if [[ "$FIXED_SKIPPED" -gt 0 ]]; then
        log_error "$MSG_AUDIT_FIXED_SKIPPED $FIXED_SKIPPED"
    fi
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        # Match the path loader's field delimiter, HOME substitution and glob
        # syntax. Control characters also break downstream line/tab records.
        case "$path" in
            *'|'*|*"$home_token"*|*'*'*|*'?'*|*'['*|*[[:cntrl:]]*)
                label="$MSG_FIXED_EXPORT_UNREPRESENTABLE"
                ;;
            *)
                if keep_blocks "$path"; then
                    label="$MSG_FIXED_EXPORT_PROTECTED"
                elif [[ ! -e "$path" ]]; then
                    path_state "$path"
                    if [[ "$PATH_STATE" = missing || -L "$path" ]]; then
                        label="$MSG_FIXED_EXPORT_STALE"
                    else
                        label="$MSG_FIXED_EXPORT_UNKNOWN"
                    fi
                else
                    printf -v rule '#path|%s|%s\n' "$path" "$MSG_FIXED_EXPORT_REASON"
                    template="$template$rule"
                    continue
                fi
                ;;
        esac
        printf -v shown '%q' "$path"
        log_error "$label $shown"
    done <<< "$paths"

    [[ "$TOTAL_ERRORS" -eq 0 ]] || return 1
    # Open only after building the template. Noclobber protects a competing
    # export, and chmod enforces 0600 even in a directory with a default ACL.
    if ! (
        umask 077
        set -C
        exec 3> "$dest" || exit 1
        if ! chmod -- 600 "$dest" || ! printf '%s' "$template" >&3; then
            rm -f -- "$dest"
            exit 1
        fi
    ) 2>/dev/null; then
        log_error "$MSG_FIXED_EXPORT_WRITE_FAILED $dest"
        return 1
    fi
    log_info "$MSG_FIXED_EXPORTED $dest"
}

# Physical directory usable in the newline-delimited audit and cleanup lists.
physical_line_dir() {
    local dir="$1" phys
    case "$dir" in
        ''|*$'\n'*) return 1 ;;
        -) dir=./- ;;
    esac
    phys="$(physical_dir "$dir")" || return 1
    phys="${phys%x}"
    case "$phys" in *$'\n'*) return 1 ;; esac
    printf '%s' "$phys"
}

# stat follows aliases. Bash's OSTYPE distinguishes BSD and GNU stat syntax.
audit_stat() {
    case "$OSTYPE" in
        darwin*) stat -L -f "$1" "$2" 2>/dev/null ;;
        *) stat -L -c "$1" -- "$2" 2>/dev/null ;;
    esac
}

# A leftover directory under /Volumes shares its parent's filesystem. Require
# a device boundary at the physical mount point, including for symlink aliases.
audit_volume_mounted() {
    local volume dev parent_dev
    volume="$(physical_line_dir "$1")" || return 1
    dev="$(audit_stat '%d' "$volume")" || return 1
    parent_dev="$(audit_stat '%d' "${volume%/}/..")" || return 1
    [[ -n "$dev" && -n "$parent_dev" && "$dev" != "$parent_dev" ]]
}

audit_volume_available() {
    local p="$1" rest name
    while [[ "$p" = *//* ]]; do p="${p//\/\//\/}"; done
    # macOS can also expose /Volumes via the APFS Data volume.
    p="${p#/System/Volumes/Data}"
    case "$p" in
        /Volumes/*)
            rest="${p#/Volumes/}"
            name="${rest%%/*}"
            [[ -n "$name" ]] && audit_volume_mounted "/Volumes/$name"
            ;;
        *) return 0 ;;
    esac
}

# Sets PATH_STATE (present | missing | unknown) and PATH_MISSING_PHYS (the
# projected physical target for a confirmed missing path). Unreadable
# directories and unavailable volumes provide no evidence that a target is gone.
path_state() {
    local p="${1%/}" a phys
    PATH_STATE=unknown
    PATH_MISSING_PHYS=""
    case "$1" in
        /*) ;;
        *) return 0 ;;
    esac
    if [[ -z "$p" || -e "$p" || -L "$p" ]]; then
        PATH_STATE=present
        return 0
    fi
    a="${p%/*}"
    while [[ -n "$a" && ! -e "$a" && ! -L "$a" ]]; do a="${a%/*}"; done
    [[ -n "$a" ]] || a=/
    [[ -d "$a" && -r "$a" && -x "$a" ]] || return 0
    ls -A -- "$a" >/dev/null 2>&1 || return 0
    phys="$(physical_line_dir "$a")" || return 0
    phys="${phys%/}${p#"${a%/}"}"
    audit_volume_available "$p" || return 0
    if [[ "$phys" != "$p" ]]; then
        audit_volume_available "$phys" || return 0
    fi
    PATH_MISSING_PHYS="$phys"
    PATH_STATE=missing
    return 0
}

# Same spelling for a path and its /private alias (/var, /tmp, /etc on macOS).
audit_canon_set() {
    case "$1" in
        /private/var|/private/var/*|/private/tmp|/private/tmp/*|/private/etc|/private/etc/*)
            AUDIT_C="${1#/private}" ;;
        *) AUDIT_C="$1" ;;
    esac
}

AUDIT_C=""
AUDIT_PATHSET=""
AUDIT_KEEP=0
AUDIT_MANAGED=0

# Canonical copy of the configured path rules, one per line, built once.
audit_prepare_rules() {
    local p
    AUDIT_PATHSET=""
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        p="${p%/}"
        [[ -n "$p" ]] || p=/
        audit_canon_set "$p"
        AUDIT_PATHSET="${AUDIT_PATHSET}${AUDIT_C}"$'\n'
    done <<EOF
${CONF_PATHS}
EOF
}

# Classify $1 against the loaded rules with the same logic the run uses: a keep
# rule (keep_blocks), a path rule target, or a pattern rule (pattern_match_allowed
# guards, prune zones and the scan depth below $HOME). Sets AUDIT_KEEP and
# AUDIT_MANAGED. For a fixed-only audit entry, only path rules count as managed.
audit_classify() {
    local p="$1" source="${2:-attribute}" c base rel slashes pat
    AUDIT_KEEP=0
    AUDIT_MANAGED=0
    if keep_blocks "$p"; then AUDIT_KEEP=1; fi
    c="${p%/}"
    [[ -n "$c" ]] || c=/
    audit_canon_set "$c"
    c="$AUDIT_C"
    case $'\n'"${AUDIT_PATHSET}" in
        *$'\n'"$c"$'\n'*) AUDIT_MANAGED=1; return 0 ;;
    esac
    [[ "$source" != fixed && -n "${CONF_PATTERNS}" ]] || return 0
    case "$c" in
        "${HOME%/}"/*) rel="${c#"${HOME%/}"/}" ;;
        *) return 0 ;;
    esac
    slashes="${rel//[^\/]/}"
    [[ "${#slashes}" -le 5 ]] || return 0
    base="${c##*/}"
    while IFS= read -r pat; do
        [[ -n "$pat" ]] || continue
        # shellcheck disable=SC2254
        case "$base" in $pat) ;; *) continue ;; esac
        if pattern_match_allowed "$pat" "$p" && ! is_pruned "$p"; then
            AUDIT_MANAGED=1
            return 0
        fi
    done <<EOF
${CONF_PATTERNS}
EOF
    return 0
}

# True when newline-terminated list $1 holds the exact line $2.
list_has() {
    case $'\n'"$1" in
        *$'\n'"$2"$'\n'*) return 0 ;;
    esac
    return 1
}

# Number of lines in a newline-terminated list.
list_count() {
    [[ -n "$1" ]] || { printf '0'; return 0; }
    printf '%s' "$1" | awk 'END { print NR }'
}

# ---- audit (#207, #208) ----------------------------------------------------

AUDIT_ATTR=""
AUDIT_FIXED=""
AUDIT_UNKNOWN=""

# Label of the kind(s) of exclusion on path $1.
audit_kind_label() {
    local a=0 f=0
    if list_has "$AUDIT_ATTR" "$1"; then a=1; fi
    if list_has "$AUDIT_FIXED" "$1"; then f=1; fi
    if [[ "$a" -eq 1 && "$f" -eq 1 ]]; then
        printf '%s' "$MSG_AUDIT_KIND_BOTH"
    elif [[ "$f" -eq 1 ]]; then
        printf '%s' "$MSG_AUDIT_KIND_FIXED"
    else
        printf '%s' "$MSG_AUDIT_KIND_ATTR"
    fi
}

# Print one group: title and count, then the sorted entries. Arg 3 = 1 adds the
# exact removal commands.
audit_print_group() {
    local title="$1" list="$2" cmds="$3" n p kb size sorted=""
    n="$(list_count "$list")"
    if [[ "${QUIET}" -eq 1 && "$n" -eq 0 ]]; then return 0; fi
    audit_say ""
    audit_say "${title}: ${n}"
    [[ "$n" -gt 0 ]] || return 0
    sorted="$(printf '%s' "$list" | LC_ALL=C sort)"
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        size=""
        if [[ "$cmds" -eq 1 ]] && du_enabled && [[ -e "$p" ]]; then
            kb="$(du_size_kb "$p")"
            if [[ -n "$kb" ]]; then size="  ($(format_size_kb "${kb%!}"))"; fi
        fi
        printf '  %s  [%s]%s' "$p" "$(audit_kind_label "$p")" "$size"
        if list_has "$AUDIT_UNKNOWN" "$p"; then printf '  (%s)' "$MSG_AUDIT_STATE_UNKNOWN"; fi
        printf '\n'
        [[ "$cmds" -eq 1 ]] || continue
        if list_has "$AUDIT_ATTR" "$p"; then
            printf '    tmutil removeexclusion %s\n' "$(sh_quote "$p")"
        fi
        if list_has "$AUDIT_FIXED" "$p"; then
            printf '    sudo tmutil removeexclusion -p %s\n' "$(sh_quote "$p")"
        fi
    done <<EOF
${sorted}
EOF
}

# Read-only audit of the exclusions that exist on this Mac, by attribute (from
# the Spotlight index) and by fixed path (system preferences). Never adds or
# removes an exclusion and never calls sudo.
cmd_audit() {
    local index_file="" idx_rc=0 line p st cand="" list="" fixed_listed=0
    local source
    local unrepresentable=0 unconfirmed=0 unverified=0 fixed_only=""
    local g_managed="" g_unmanaged="" g_conflict="" g_stale="" total
    check_environment
    if [[ "${HAS_TMUTIL}" -ne 1 ]]; then
        log_error "$MSG_AUDIT_NO_TMUTIL"
        return 1
    fi
    load_config
    if [[ "$TOTAL_ERRORS" -gt 0 ]]; then
        return 1
    fi

    make_tmp_file index_file audit.index || return 1
    tm_index_excluded_paths > "$index_file" || idx_rc=$?
    if [[ "$idx_rc" -ne 0 ]]; then
        if [[ "$idx_rc" -eq 2 ]]; then
            log_error "$MSG_AUDIT_INDEX_UNAVAILABLE"
        else
            log_error "$MSG_AUDIT_INDEX_FAILED"
        fi
        return 1
    fi

    # Validate complete Spotlight records before building the line-based
    # status list; a newline must never split a path into another candidate.
    while IFS= read -r -d '' line; do
        case "$line" in
            *$'\n'*) unrepresentable=$((unrepresentable + 1)); continue ;;
            /*) ;;
            *) unrepresentable=$((unrepresentable + 1)); continue ;;
        esac
        if [[ ! -e "$line" && ! -L "$line" ]]; then
            unconfirmed=$((unconfirmed + 1))
            continue
        fi
        cand="${cand}${line}"$'\n'
    done < "$index_file"

    # Confirm every candidate with the status reader (parallel prefetch): an
    # index entry the status reader calls included is not an exclusion.
    AUDIT_ATTR=""
    if [[ -n "$cand" ]]; then
        make_tmp_file list audit.list || return 1
        status_prefetch_list "$list" "$cand" || true
        status_prefetch_file "$list"
        while IFS= read -r p; do
            [[ -n "$p" ]] || continue
            if tm_is_excluded "$p"; then st=0; else st=$?; fi
            case "$st" in
                0) AUDIT_ATTR="${AUDIT_ATTR}${p}"$'\n' ;;
                1) unconfirmed=$((unconfirmed + 1)) ;;
                *) unverified=$((unverified + 1)) ;;
            esac
        done <<EOF
${cand}
EOF
    fi

    tm_read_fixed_paths
    AUDIT_FIXED=""
    case "$FIXED_STATE" in
        ok) AUDIT_FIXED="$FIXED_PATHS"; fixed_listed=1 ;;
        absent) fixed_listed=1 ;;
    esac

    # Union of both sources, each path once, kinds kept in AUDIT_ATTR/AUDIT_FIXED.
    fixed_only=""
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        list_has "$AUDIT_ATTR" "$p" || fixed_only="${fixed_only}${p}"$'\n'
    done <<EOF
${AUDIT_FIXED}
EOF
    audit_prepare_rules
    AUDIT_UNKNOWN=""
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        PATH_STATE=present
        if list_has "$AUDIT_FIXED" "$p"; then path_state "$p"; fi
        source=attribute
        if ! list_has "$AUDIT_ATTR" "$p"; then source=fixed; fi
        audit_classify "$p" "$source"
        if [[ "$PATH_STATE" = unknown ]]; then AUDIT_UNKNOWN="${AUDIT_UNKNOWN}${p}"$'\n'; fi
        if [[ "$AUDIT_KEEP" -eq 1 ]]; then
            g_conflict="${g_conflict}${p}"$'\n'
        elif [[ "$AUDIT_MANAGED" -eq 1 ]]; then
            g_managed="${g_managed}${p}"$'\n'
        elif [[ "$PATH_STATE" = missing ]]; then
            g_stale="${g_stale}${p}"$'\n'
        else
            g_unmanaged="${g_unmanaged}${p}"$'\n'
        fi
    done <<EOF
${AUDIT_ATTR}${fixed_only}
EOF

    total=$(( $(list_count "$g_managed") + $(list_count "$g_unmanaged") + $(list_count "$g_conflict") + $(list_count "$g_stale") ))
    audit_say "$MSG_AUDIT_TITLE"
    audit_print_group "$MSG_AUDIT_GROUP_MANAGED" "$g_managed" 0
    audit_print_group "$MSG_AUDIT_GROUP_UNMANAGED" "$g_unmanaged" 1
    audit_print_group "$MSG_AUDIT_GROUP_CONFLICT" "$g_conflict" 1
    audit_print_group "$MSG_AUDIT_GROUP_STALE" "$g_stale" 1
    audit_say ""
    audit_say "${MSG_AUDIT_TOTAL} ${total}"
    audit_say "$MSG_AUDIT_LOWER_BOUND"
    if [[ "$fixed_listed" -eq 1 ]]; then
        if [[ -n "$AUDIT_FIXED" ]]; then
            audit_say "${MSG_AUDIT_FIXED_LISTED} $(list_count "$AUDIT_FIXED")"
        else
            audit_say "$MSG_AUDIT_FIXED_ZERO"
        fi
    else
        audit_fixed_unavailable
        log_error "$MSG_AUDIT_INCOMPLETE"
    fi
    if [[ "$unconfirmed" -gt 0 ]]; then audit_say "${MSG_AUDIT_UNCONFIRMED} ${unconfirmed}"; fi
    if [[ "$unverified" -gt 0 ]]; then log_error "${MSG_AUDIT_UNVERIFIED} ${unverified}"; fi
    if [[ "$unrepresentable" -gt 0 ]]; then log_error "${MSG_AUDIT_INDEX_SKIPPED} ${unrepresentable}"; fi
    if [[ "$FIXED_SKIPPED" -gt 0 ]]; then log_error "${MSG_AUDIT_FIXED_SKIPPED} ${FIXED_SKIPPED}"; fi
    [[ "$TOTAL_ERRORS" -eq 0 ]]
}

# ---- clean-stale (#232) ------------------------------------------------------

# True on a foreground terminal: stdin and stdout are terminals and this
# process group owns it. ps may be unable to tell; the terminal tests then
# decide (a background read stops on SIGTTIN instead of answering).
clean_stale_terminal_ok() {
    [[ "${INTERACTIVE_TTY}" -eq 1 && -t 1 ]] || return 1
    local fg pgid tpgid
    fg="$(ps -o pgid= -o tpgid= -p "$$" 2>/dev/null)" || return 0
    # shellcheck disable=SC2086
    set -- $fg
    pgid="${1:-}"; tpgid="${2:-}"
    case "$pgid$tpgid" in ''|*[!0-9]*) return 0 ;; esac
    [[ "$pgid" = "$tpgid" ]]
}

# Remove one fixed-path exclusion with sudo. Status: 0 = tmutil succeeded.
tm_remove_fixed_entry() {
    if [[ "${PRIV_ROUTE}" = none ]]; then
        trace_event TMUTIL "sudo -n removeexclusion -p $1"
        sudo -n tmutil removeexclusion -p "$1" >/dev/null 2>&1
        return
    fi
    trace_event TMUTIL "sudo removeexclusion -p $1"
    sudo tmutil removeexclusion -p "$1" >/dev/null 2>&1
}

# Print a titled, sorted list of paths with an optional reason column.
clean_stale_print() {
    local title="$1" list="$2" n p
    n="$(list_count "$list")"
    [[ "$n" -gt 0 ]] || return 0
    printf '%s %s\n' "$title" "$n"
    printf '%s' "$list" | LC_ALL=C sort | while IFS= read -r p; do
        printf '  %s\n' "$p"
    done
}

cmd_clean_stale() {
    local root_in="$1" root root_c root_id current_root current_id p reason="" answer=""
    local cand="" skipped="" removed="" failed="" pending="" n
    if ! root="$(physical_line_dir "$root_in")" || ! root_id="$(audit_stat '%d:%i' "$root")"; then
        log_error "$MSG_CLEAN_ROOT_INVALID $root_in"
        return 1
    fi
    audit_canon_set "$root"
    root_c="$AUDIT_C"
    check_environment
    if [[ "${HAS_TMUTIL}" -ne 1 ]]; then
        log_error "$MSG_AUDIT_NO_TMUTIL"
        return 1
    fi
    load_config
    if [[ "$TOTAL_ERRORS" -gt 0 ]]; then
        return 1
    fi
    tm_read_fixed_paths
    case "$FIXED_STATE" in
        ok|absent) ;;
        *)
            audit_fixed_unavailable
            log_error "$MSG_CLEAN_SOURCE_UNAVAILABLE"
            return 1
            ;;
    esac
    audit_prepare_rules

    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        audit_canon_set "${p%/}"
        case "${p%/}" in
            */./*|*/../*|*/.|*/..)
                if path_under "$AUDIT_C" "$root_c"; then
                    skipped="${skipped}${p}  (${MSG_CLEAN_REASON_UNNORMALIZED})"$'\n'
                fi
                continue
                ;;
        esac
        path_state "$p"
        case "$PATH_STATE" in
            present) continue ;;
            unknown)
                if path_under "$AUDIT_C" "$root_c"; then
                    skipped="${skipped}${p}  (${MSG_CLEAN_REASON_UNCLEAR})"$'\n'
                fi
                continue
                ;;
        esac
        if [[ "$PATH_MISSING_PHYS" = "$root" ]] || ! path_under "$PATH_MISSING_PHYS" "$root"; then
            continue
        fi
        audit_classify "$p"
        if [[ "$AUDIT_MANAGED" -eq 1 ]]; then
            skipped="${skipped}${p}  (${MSG_CLEAN_REASON_MANAGED})"$'\n'
            continue
        fi
        cand="${cand}${p}"$'\n'
    done <<EOF
${FIXED_PATHS}
EOF

    audit_say "${MSG_CLEAN_TITLE} ${root}"
    n="$(list_count "$cand")"
    if [[ "$n" -eq 0 ]]; then
        printf '%s\n' "$MSG_CLEAN_NONE"
        clean_stale_print "$MSG_CLEAN_SKIPPED" "$skipped"
        return 0
    fi
    clean_stale_print "$MSG_CLEAN_CANDIDATES" "$cand"
    clean_stale_print "$MSG_CLEAN_SKIPPED" "$skipped"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '%s\n' "$MSG_CLEAN_DRY_RUN_NOTE"
        return 0
    fi
    # Resolve the privilege route before asking anything. Removing a fixed-path
    # entry only works through sudo: a forced admin-dialog cannot do it and is
    # refused rather than silently replaced; `none` keeps `sudo -n` end to end.
    case "${TM_EXCLUSIONS_PRIV_ROUTE:-auto}" in
        admin-dialog)
            log_error "$MSG_CLEAN_ROUTE_UNSUPPORTED"
            return 1
            ;;
        none) PRIV_ROUTE=none ;;
        *) PRIV_ROUTE=sudo ;;
    esac
    if ! clean_stale_terminal_ok; then
        log_error "$MSG_CLEAN_NEEDS_TERMINAL"
        return 1
    fi
    printf '%s' "$MSG_CLEAN_PROMPT"
    IFS= read -r answer || answer=""
    case "$answer" in
        y|Y|yes|Yes|YES|o|O|oui|Oui|OUI) ;;
        *)
            printf '\n%s\n' "$MSG_CLEAN_DECLINED"
            return 1
            ;;
    esac

    # Confirmed: only now ask for administrator rights.
    mkdir -p "${CUSTOM_CONF_DIR}" 2>/dev/null || true
    acquire_mutation_lock || return 1
    if [[ "${PRIV_ROUTE}" = none ]]; then
        # Never prompts: only cached or passwordless sudo counts.
        if ! sudo -n true 2>/dev/null; then
            log_error "$MSG_CLEAN_NO_SUDO"
            return 1
        fi
    elif ! sudo_usable || ! sudo_refresh; then
        log_error "$MSG_CLEAN_NO_SUDO"
        return 1
    fi
    # Re-read the exact entry and recheck the filesystem for every removal,
    # including changes made while another removal was running.
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        tm_read_fixed_paths
        case "$FIXED_STATE" in
            ok|absent) ;;
            *)
                audit_fixed_unavailable
                failed="${failed}${p}  (${MSG_CLEAN_REASON_SOURCE_UNAVAILABLE})"$'\n'
                continue
                ;;
        esac
        if ! list_has "$FIXED_PATHS" "$p"; then
            skipped="${skipped}${p}  (${MSG_CLEAN_REASON_NOT_LISTED})"$'\n'
            continue
        fi
        if ! current_root="$(physical_line_dir "$root_in")" || [[ "$current_root" != "$root" ]] ||
            ! current_id="$(audit_stat '%d:%i' "$current_root")" || [[ "$current_id" != "$root_id" ]]; then
            skipped="${skipped}${p}  (${MSG_CLEAN_REASON_ROOT_CHANGED})"$'\n'
            continue
        fi
        path_state "$p"
        if [[ "$PATH_STATE" != missing ]]; then
            reason="$MSG_CLEAN_REASON_REAPPEARED"
            [[ "$PATH_STATE" = unknown ]] && reason="$MSG_CLEAN_REASON_UNCLEAR"
            skipped="${skipped}${p}  (${reason})"$'\n'
            continue
        fi
        if [[ "$PATH_MISSING_PHYS" = "$root" ]] || ! path_under "$PATH_MISSING_PHYS" "$root"; then
            skipped="${skipped}${p}  (${MSG_CLEAN_REASON_OUTSIDE})"$'\n'
            continue
        fi
        if tm_remove_fixed_entry "$p"; then
            pending="${pending}${p}"$'\n'
        else
            failed="${failed}${p}  (${MSG_CLEAN_REASON_TMUTIL_FAILED})"$'\n'
        fi
    done <<EOF
${cand}
EOF

    # Verify against the fixed-path list itself.
    tm_read_fixed_paths
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        if [[ "$FIXED_STATE" != ok && "$FIXED_STATE" != absent ]] || list_has "$FIXED_PATHS" "$p"; then
            failed="${failed}${p}  (${MSG_CLEAN_REASON_UNVERIFIED})"$'\n'
        else
            removed="${removed}${p}"$'\n'
        fi
    done <<EOF
${pending}
EOF

    printf '\n'
    clean_stale_print "$MSG_CLEAN_REMOVED" "$removed"
    clean_stale_print "$MSG_CLEAN_SKIPPED" "$skipped"
    clean_stale_print "$MSG_CLEAN_FAILED" "$failed"
    # shellcheck disable=SC2059 # localized format, supplied by the locale files
    printf "$MSG_CLEAN_SUMMARY" \
        "$(list_count "$removed")" "$(list_count "$skipped")" "$(list_count "$failed")"
    [[ -z "$failed" ]]
}

show_help() {
    echo "${MSG_HELP_USAGE}"
    echo "${MSG_HELP_DESC}"
    echo ""
    echo "${MSG_HELP_MODES}"
    echo "${MSG_HELP_DEFAULT}"
    echo "${MSG_HELP_DRY_RUN}"
    echo "${MSG_HELP_REPORT}"
    echo "${MSG_HELP_UNINSTALL}"
    echo "${MSG_HELP_AUDIT}"
    echo "${MSG_HELP_STATUS}"
    echo "${MSG_HELP_CHILDREN_NOTE}"
    echo "${MSG_HELP_CLEAN_STALE}"
    echo ""
    echo "${MSG_HELP_OPTIONS}"
    echo "${MSG_HELP_QUIET}"
    echo "${MSG_HELP_VERBOSE}"
    echo "${MSG_HELP_TRACE}"
    echo "${MSG_HELP_FORCE}"
    echo "${MSG_HELP_DESKTOP_REPORT}"
    echo "${MSG_HELP_INVENTORY}"
    echo "${MSG_HELP_EXPORT_BREWFILE}"
    echo "${MSG_HELP_EXPORT_FIXED_PATHS}"
    echo "${MSG_HELP_NO_SIZE}"
    echo "${MSG_HELP_LANG}"
    echo "${MSG_HELP_TMUX}"
    echo "${MSG_HELP_VERSION}"
    echo "${MSG_HELP_HELP}"
    echo "${MSG_HELP_HELP_SHORT}"
    echo ""
    echo "${MSG_HELP_CONFIG}"
    echo "${MSG_HELP_ADD}"
    echo "${MSG_HELP_LIST}"
    echo "${MSG_HELP_EDIT}"
    echo "${MSG_HELP_INIT}"
    echo ""
    echo "${MSG_HELP_TYPES}"
}

# Version shown to the user. VERSION stays the plain release number (make
# version and the release tooling parse it). When the resolved script sits in
# a checkout or worktree of this project (.git, locales/en.sh and
# config/default.conf next to it), build info from the v<VERSION> tag is
# appended: "1.4.1+5 (9171049, dirty)" N commits after the tag, "1.4.1
# (9171049)" on it, "1.4.1 (9171049, untagged)" when the tag is not reachable
# (shallow clone, no tags, other version). Otherwise (make install, Homebrew,
# an unrelated repository), without git, or when git describe fails, the plain
# VERSION is printed. Two read-only git calls per invocation (describe, then
# status for the dirty flag); neither writes into the checkout, .git/index
# included; each caller runs it once.
display_version() {
    local script_dir="" ceiling="" desc="" status="" rest="" count=0 sha="" dirty="" untagged=""
    script_dir="$(resolve_script_dir)" || script_dir=""
    if [[ -n "$script_dir" && -e "$script_dir/.git" \
        && -f "$script_dir/locales/en.sh" && -f "$script_dir/config/default.conf" ]] \
        && command -v git >/dev/null 2>&1; then
        # The ceiling stops git at the script directory: an empty .git there
        # must not make it fall back to an enclosing, unrelated repository.
        # For a script directly under /, the parent is empty: use / itself,
        # which git honours for /foo. Discovery (not an explicit --git-dir)
        # keeps git's safe.directory ownership check and core.worktree.
        ceiling="${script_dir%/*}"
        [[ -n "$ceiling" ]] || ceiling="/"
        # No --dirty on describe: it refreshes the index and rewrites
        # .git/index (even with GIT_OPTIONAL_LOCKS=0), which a read-only
        # command must not do (#171; a root run could leave it root-owned).
        # The dirty flag comes from a second call, status with optional locks
        # disabled: it refreshes in memory only and never writes the index.
        desc="$(unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
            GIT_CEILING_DIRECTORIES="$ceiling" git -C "$script_dir" --no-optional-locks describe --tags --long --always --abbrev=7 \
                --match "v${VERSION}" 2>/dev/null)" || desc=""
        if [[ -n "$desc" ]]; then
            status="$(unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
                GIT_CEILING_DIRECTORIES="$ceiling" git -C "$script_dir" --no-optional-locks status \
                    --porcelain --untracked-files=no 2>/dev/null)" || desc=""
            # A failed status (corrupt or unreadable index) does not establish
            # that the checkout is clean: fall back to the plain VERSION, as
            # describe --dirty failing did before.
            [[ -z "$status" ]] || dirty=", dirty"
        fi
        if [[ "$desc" == "v${VERSION}-"* ]]; then
            rest="${desc#"v${VERSION}-"}"
            if [[ "$rest" =~ ^([0-9]+)-g([0-9a-f]+)$ ]]; then
                count="${BASH_REMATCH[1]}"
                sha="${BASH_REMATCH[2]}"
            fi
        elif [[ "$desc" =~ ^[0-9a-f]+$ ]]; then
            sha="$desc"
            untagged=", untagged"
        fi
    fi
    if [[ -z "$sha" ]]; then
        printf '%s\n' "$VERSION"
    elif [[ "$count" -gt 0 ]]; then
        printf '%s\n' "${VERSION}+${count} (${sha}${dirty})"
    else
        printf '%s\n' "${VERSION} (${sha}${dirty}${untagged})"
    fi
}

show_version() {
    echo "${PROGRAM_NAME} $(display_version)"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
# Select the language and detect standalone-command conflicts before terminal
# config commands can stop parsing. Skip literal operands while scanning for options.
prescan_args() {
    local export_requested="" config_requested=0 inspection_requested=0 info_requested=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --quiet|-q)
                QUIET=1
                ;;
            --lang)
                [[ $# -ge 2 ]] || break
                LANG_OVERRIDE="$2"
                shift
                ;;
            --lang=*)
                LANG_OVERRIDE="${1#*=}"
                ;;
            --help|-h|--version)
                info_requested=1
                ;;
            --list|--edit|--init)
                config_requested=1
                ;;
            --add)
                config_requested=1
                [[ $# -ge 4 ]] || break
                shift 3
                ;;
            --audit)
                inspection_requested=1
                ;;
            --status|--clean-stale)
                inspection_requested=1
                [[ $# -ge 2 ]] || break
                shift
                ;;
            --export-brewfile|--export-fixed-paths)
                export_requested="${1#--}"
                [[ $# -ge 2 ]] || break
                if [[ "$2" != --* ]]; then
                    shift
                fi
                ;;
            --export-brewfile=*|--export-fixed-paths=*)
                export_requested="${1%%=*}"
                export_requested="${export_requested#--}"
                ;;
        esac
        shift
    done
    if [[ -n "$export_requested" ]] &&
        [[ "$config_requested" -eq 1 || "$inspection_requested" -eq 1 || "$info_requested" -eq 1 ]]; then
        EXPORT_CONFIG_CONFLICT="$export_requested"
    fi
    if [[ "$inspection_requested" -eq 1 && "$config_requested" -eq 1 ]]; then
        INSPECTION_CONFIG_CONFLICT=1
    fi
}

parse_args() {
    local lang export_dest
    while [[ $# -gt 0 ]]; do
        if [[ "$CONFIG_CMD" = add && "$1" != --lang && "$1" != --lang=* ]]; then
            log_error "${MSG_ERROR_INVALID_ARG} $1"
            exit 1
        fi
        case "$1" in
            --help|-h)
                CONFIG_CMD="help"
                return 0
                ;;
            --version)
                CONFIG_CMD="version"
                return 0
                ;;
            --dry-run)
                DRY_RUN=1
                ;;
            --report-only|--uninstall)
                if [[ "$MODE" != apply && "$MODE" != "${1#--}" ]]; then
                    log_error "$MSG_ERROR_MODE_CONFLICT"
                    exit 1
                fi
                case "$CONFIG_CMD" in
                    audit|status|clean-stale)
                        log_error "$MSG_ERROR_CMD_CONFLICT"
                        exit 1
                        ;;
                esac
                MODE="${1#--}"
                ;;
            --audit|--status|--clean-stale)
                # Standalone commands: one at a time, never with a run mode.
                if [[ "$MODE" != apply || ( -n "$CONFIG_CMD" && "$CONFIG_CMD" != "${1#--}" ) ]]; then
                    log_error "$MSG_ERROR_CMD_CONFLICT"
                    exit 1
                fi
                CONFIG_CMD="${1#--}"
                case "$1" in
                    --status|--clean-stale)
                        if [[ $# -lt 2 ]]; then
                            log_error "${MSG_ERROR_MISSING_ARGS}"
                            exit 1
                        fi
                        shift
                        if [[ "$CONFIG_CMD" = status ]]; then STATUS_PATH="$1"; else CLEAN_ROOT="$1"; fi
                        ;;
                esac
                ;;
            --children)
                STATUS_CHILDREN=1
                ;;
            --force)
                FORCE=1
                ;;
            --desktop-report)
                DESKTOP_REPORT=1
                ;;
            --inventory)
                INVENTORY=1
                ;;
            --no-size)
                TM_EXCLUSIONS_SKIP_DU=1
                ;;
            --export-brewfile)
                if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
                    log_error "${MSG_ERROR_MISSING_ARGS}"
                    exit 1
                fi
                EXPORT_BREWFILE="$2"
                shift
                ;;
            --export-brewfile=*)
                EXPORT_BREWFILE="${1#*=}"
                if [[ -z "${EXPORT_BREWFILE}" ]]; then
                    log_error "${MSG_ERROR_MISSING_ARGS}"
                    exit 1
                fi
                ;;
            --export-fixed-paths|--export-fixed-paths=*)
                if [[ "$1" == *=* ]]; then
                    export_dest="${1#*=}"
                else
                    if [[ $# -lt 2 || "$2" == --* ]]; then
                        log_error "$MSG_ERROR_MISSING_ARGS"
                        exit 1
                    fi
                    export_dest="$2"
                    shift
                fi
                if [[ -z "$export_dest" ]]; then
                    log_error "$MSG_ERROR_MISSING_ARGS"
                    exit 1
                fi
                if [[ -n "$EXPORT_FIXED_PATHS" ]]; then
                    log_error "$MSG_FIXED_EXPORT_CONFLICT"
                    exit 1
                fi
                EXPORT_FIXED_PATHS="$export_dest"
                ;;
            --verbose|-v)
                VERBOSE=1
                ;;
            --trace)
                TRACE=1
                ;;
            --quiet|-q)
                QUIET=1
                ;;
            --tmux)
                TMUX_MODE=1
                ;;
            --lang|--lang=*)
                if [[ "$1" = --lang ]]; then
                    if [[ $# -lt 2 ]]; then
                        log_error "${MSG_ERROR_MISSING_ARGS}"
                        exit 1
                    fi
                    shift
                    lang="$1"
                else
                    lang="${1#*=}"
                fi
                case "$lang" in
                    en|fr) ;;
                    *)
                        log_error "${MSG_ERROR_INVALID_LANG}"
                        exit 1
                        ;;
                esac
                ;;
            --add)
                if [[ $# -lt 4 ]]; then
                    log_error "${MSG_ERROR_MISSING_ARGS}"
                    exit 1
                fi
                CONFIG_CMD="add"
                CONFIG_ADD_TYPE="$2"
                CONFIG_ADD_PATH="$3"
                CONFIG_ADD_REASON="$4"
                shift 3
                ;;
            --list)
                CONFIG_CMD="list"
                return 0
                ;;
            --edit)
                CONFIG_CMD="edit"
                return 0
                ;;
            --init)
                CONFIG_CMD="init"
                return 0
                ;;
            *)
                log_error "${MSG_ERROR_INVALID_ARG} $1"
                exit 1
                ;;
        esac
        shift
    done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    trap 'cleanup' EXIT
    trap 'on_signal INT' INT
    trap 'on_signal TERM' TERM
    trap 'on_signal HUP' HUP

    # Reserve fd 2 before any scan redirections. Bash 3.2 can reuse a closed
    # fd 2 for a scan work file, where a trace write corrupts the data (#160).
    if ! : >&2; then
        exec 2>/dev/null
    fi

    # Decide interactivity here, in the main shell: the processing loops read
    # heredocs on stdin, so a `-t 0` test inside them is always false (#163).
    if [[ -t 0 ]]; then INTERACTIVE_TTY=1; fi

    prescan_args "$@"
    detect_language

    init_ui

    case "$EXPORT_CONFIG_CONFLICT" in
        export-brewfile) log_error "$MSG_ERROR_EXPORT_CONFLICT"; exit 1 ;;
        export-fixed-paths) log_error "$MSG_FIXED_EXPORT_CONFLICT"; exit 1 ;;
    esac

    if [[ "$INSPECTION_CONFIG_CONFLICT" -eq 1 ]]; then
        log_error "$MSG_ERROR_CMD_CONFLICT"
        exit 1
    fi

    # Parse arguments fully
    parse_args "$@"

    if [[ "$FORCE" -eq 1 && "$CONFIG_CMD" != help && "$CONFIG_CMD" != version ]] &&
        [[ "$MODE" != uninstall || -n "$CONFIG_CMD" ]]; then
        log_error "$MSG_ERROR_FORCE_REQUIRES_UNINSTALL"
        exit 1
    fi

    if [[ "$STATUS_CHILDREN" -eq 1 && "$CONFIG_CMD" != status && "$CONFIG_CMD" != help && "$CONFIG_CMD" != version ]]; then
        log_error "$MSG_STATUS_CHILDREN_REQUIRES_STATUS"
        exit 1
    fi

    if [[ -n "$EXPORT_FIXED_PATHS" ]]; then
        if [[ "$MODE" != apply || "$DRY_RUN" -eq 1 || -n "$CONFIG_CMD" || -n "$EXPORT_BREWFILE" ||
            "$DESKTOP_REPORT" -eq 1 || "$INVENTORY" -eq 1 || "$TMUX_MODE" -eq 1 ]]; then
            log_error "$MSG_FIXED_EXPORT_CONFLICT"
            exit 1
        fi
        cmd_export_fixed_paths "$EXPORT_FIXED_PATHS"
        exit $?
    fi

    # Standalone Brewfile export (#220): no config, no scan, no tmutil call.
    if [[ -n "${EXPORT_BREWFILE}" ]]; then
        if [[ "${MODE}" != apply || "${DRY_RUN}" -eq 1 || -n "${CONFIG_CMD}" || \
            "${INVENTORY}" -eq 1 || "${TMUX_MODE}" -eq 1 ]]; then
            log_error "${MSG_ERROR_EXPORT_CONFLICT}"
            exit 1
        fi
        if cmd_export_brewfile "${EXPORT_BREWFILE}"; then
            exit 0
        else
            exit 1
        fi
    fi

    case "${CONFIG_CMD}" in
        add|list|edit|"")
            ensure_custom_conf_exists
            ;;
    esac

    # Handle config/info commands
    case "${CONFIG_CMD}" in
        help)
            show_help
            exit 0
            ;;
        version)
            show_version
            exit 0
            ;;
        init)
            cmd_config_init
            exit 0
            ;;
        add)
            cmd_config_add "${CONFIG_ADD_TYPE}" "${CONFIG_ADD_PATH}" "${CONFIG_ADD_REASON}"
            exit 0
            ;;
        list)
            cmd_config_list
            exit 0
            ;;
        edit)
            cmd_config_edit
            exit 0
            ;;
        audit|status|clean-stale)
            # Standalone read-only (or confirmed) commands: no scan, no saved
            # report, no config file creation.
            local cmd_rc=0
            case "${CONFIG_CMD}" in
                audit) cmd_audit || cmd_rc=$? ;;
                status) cmd_status "${STATUS_PATH}" "${STATUS_CHILDREN}" || cmd_rc=$? ;;
                *) cmd_clean_stale "${CLEAN_ROOT}" || cmd_rc=$? ;;
            esac
            exit "$cmd_rc"
            ;;
    esac

    # Optional two-pane tmux interface (#14): launch it once and exit with the
    # inner run's status, or fall back to the normal run when tmux_launch
    # declines (non-interactive, --quiet, no tmux, or already the child).
    if [[ "${TMUX_MODE}" -eq 1 ]]; then
        if tmux_launch "$@"; then
            exit "${TMUX_CHILD_RC}"
        fi
    fi

    if [[ -n "${TM_EXCLUSIONS_DEBUG_FIFO:-}" ]]; then
        # FIFO: open read+write so open(2) does not block waiting for a separate reader.
        if [[ -p "${TM_EXCLUSIONS_DEBUG_FIFO}" ]]; then
            if exec 5<>"${TM_EXCLUSIONS_DEBUG_FIFO}"; then
                DEBUG_LOG_FD=1
            else
                DEBUG_LOG_FD=0
            fi
        else
            if exec 5>>"${TM_EXCLUSIONS_DEBUG_FIFO}"; then
                DEBUG_LOG_FD=1
            else
                DEBUG_LOG_FD=0
            fi
        fi
    fi

    if [[ "${DEBUG_LOG_FD}" -eq 1 && "${UI}" -eq 1 && -n "${TM_EXCLUSIONS_TMUX_CHILD:-}" ]]; then
        DEBUG_LOG_STYLED=1
    fi

    # Acquire in the process doing the exclusion pass, after the tmux handoff.
    if [[ "$DRY_RUN" -eq 0 && ( "$MODE" = apply || "$MODE" = uninstall ) ]]; then
        acquire_mutation_lock || return 1
    fi

    # Check environment
    check_environment
    priv_route

    # Load config
    load_config
    if [[ "$TOTAL_ERRORS" -gt 0 ]]; then
        generate_report
        return 1
    fi

    if [[ "${UI}" -eq 1 ]]; then
        printf '\n%s  🛡️  %s%s  v%s\n' "$UI_HEADING" "$PROGRAM_NAME" "$UI_RESET" "$VERSION"
        printf '  %s\n' "$MSG_HELP_DESC"
        local mode_label="$MSG_UI_APPLY"
        case "$MODE" in
            report-only) mode_label="$MSG_UI_AUDIT" ;;
            uninstall) mode_label="$MSG_UI_UNINSTALL" ;;
        esac
        printf '  %s%s%s\n' "$UI_DIM" "$mode_label" "$UI_RESET"
        if [[ "${DRY_RUN}" -eq 1 ]]; then log_info "$MSG_DRY_RUN_PREFIX"; fi
    fi
    ui_section "🔎" "$MSG_UI_DISCOVERY"
    collect_post_scan_paths

    if [[ "${MODE}" != "report-only" ]]; then
        migrate_retired_exclusions
    fi

    check_keeps

    # Execute based on mode
    case "${MODE}" in
        uninstall)
            log_info "${MSG_UNINSTALL_START}"
            if [[ "${FORCE}" -eq 1 ]]; then
                log_info "${MSG_UNINSTALL_FORCE}"
            fi
            apply_static_paths
            scan_dynamic_patterns
            apply_extra_paths
            admin_dialog_flush
            generate_report
            log_info ""
            log_info "${MSG_UNINSTALL_DONE}"
            ;;
        report-only)
            apply_static_paths
            scan_dynamic_patterns
            apply_extra_paths
            admin_dialog_flush
            generate_report
            ;;
        apply|*)
            apply_static_paths
            scan_dynamic_patterns
            apply_extra_paths
            admin_dialog_flush
            generate_report
            ;;
    esac
    # Blocked paths are counted apart from errors but still fail the run.
    [[ $((TOTAL_ERRORS + TOTAL_BLOCKED)) -eq 0 ]]
}

main "$@"
