#!/usr/bin/env bash
# scripts/check-conf.sh
#
# Standalone syntax validator for tm-exclusions `.conf` files (type|target|reason).
# Mirrors the rules enforced by parse_config_file() in tm_exclusions.sh, but
# reports every problem with file:line instead of failing mid-run.
#
# Usage: scripts/check-conf.sh [file ...]
#   With no arguments, validates every config/*.conf in the repository.
#
# Exit status: 0 = all files valid, 1 = at least one syntax error,
#              2 = usage error or unreadable file.
#
# Bash 3.2+ compatible (macOS stock bash).
set -euo pipefail

ROOT="$(
    source_dir="$(dirname -- "${BASH_SOURCE[0]}")" || exit 1
    [[ "$source_dir" != -* ]] || source_dir="./$source_dir"
    CDPATH='' cd -P -- "${source_dir}/.." >/dev/null 2>&1 && pwd
)"
ERRORS=0
FILES=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [file ...]

Validate tm-exclusions config files (type|target|reason).
With no arguments, checks every config/*.conf in the repository.

Checks: known type, pipe-delimited fields, non-empty target and reason,
\$HOME/~ usage, path traversal (..), valid setting keys/values, and that each
disable|<kind>:<target> entry names a rule of the built-in catalog
(TM_EXCLUSIONS_DEFAULT_CONF, else config/default.conf).

Exit status: 0 valid, 1 syntax errors found, 2 usage error.
EOF
}

report() {
  # report <file> <line> <message>
  printf '%s:%s: error: %s\n' "$1" "$2" "$3" >&2
  ERRORS=$((ERRORS + 1))
}

# True when a path-like string contains a '..' path component.
has_traversal() {
  case "$1" in
    ..|../*|*/..|*/../*) return 0 ;;
  esac
  return 1
}

# Validate the $HOME / ~ usage of a path-style target (path, prune, keep).
# Prints an error message on stdout and returns 1 when invalid.
check_path_target() {
  local target="$1"
  # shellcheck disable=SC2088,SC2016
  case "$target" in
    /*|\~|\~/*|\$HOME|\$HOME/*) ;;
    *)
      printf 'target must start with /, ~, ~/, $HOME or $HOME/ (got: %s)' "$target"
      return 1
      ;;
  esac
  # Any '$' other than a leading '$HOME' is a typo ($HOMEE, ${HOME}, $USER...).
  local rest="$target"
  case "$target" in
    \$HOME*) rest="${target#\$HOME}" ;;
  esac
  case "$rest" in
    *\$*)
      printf '%s' "unsupported variable in target; only a leading \$HOME is expanded (got: ${target})"
      return 1
      ;;
  esac
  return 0
}

# Comparison form of a rule target, as the loader computes it: a leading ~ and
# every $HOME token become the real home directory, so the three spellings of one
# location compare equal; path and prune targets ignore trailing slashes.
normalize_target() {
  local kind="$1" target="$2" home_token
  home_token="\$HOME"
  case "$target" in
    \~|\~/*) target="${HOME}${target#\~}" ;;
  esac
  target="${target//${home_token}/$HOME}"
  case "$kind" in
    path|prune) while [[ "$target" == ?*/ ]]; do target="${target%/}"; done ;;
  esac
  printf '%s' "$target"
}

# True when the built-in catalog has a <kind> rule with target <value>.
catalog_has_rule() {
  local kind="$1" want line rest target
  local catalog="${TM_EXCLUSIONS_DEFAULT_CONF:-${ROOT}/config/default.conf}"
  [[ -f "$catalog" && -r "$catalog" ]] || return 1
  want="$(normalize_target "$kind" "$2")"
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      ""|\#*) continue ;;
    esac
    [[ "${line%%|*}" == "$kind" ]] || continue
    rest="${line#*|}"
    target="$(normalize_target "$kind" "${rest%%|*}")"
    [[ "$target" == "$want" ]] && return 0
  done < "$catalog"
  return 1
}

# Validate a disable target "<kind>:<value>" and its match in the catalog.
check_disable_target() {
  local file="$1" num="$2" target="$3" kind value msg
  kind="${target%%:*}"
  value="${target#*:}"
  if [[ "$target" != *:* ]]; then
    report "$file" "$num" "disable target must be <path|pattern|prune>:<target> (got: ${target})"
    return 0
  fi
  case "$kind" in
    path|prune)
      if ! msg="$(check_path_target "$value")"; then
        report "$file" "$num" "$msg"
        return 0
      fi
      ;;
    pattern)
      case "$value" in
        ""|*/*)
          report "$file" "$num" "disable pattern must be a directory name without '/' (got: ${value})"
          return 0
          ;;
      esac
      ;;
    *)
      report "$file" "$num" "unknown disable kind '${kind}' (expected path, pattern or prune)"
      return 0
      ;;
  esac
  if has_traversal "$value"; then
    report "$file" "$num" "path traversal ('..') not allowed in disable target: ${value}"
    return 0
  fi
  if ! catalog_has_rule "$kind" "$value"; then
    report "$file" "$num" "disable ${kind}:${value} matches no built-in rule"
  fi
}

check_line() {
  local file="$1" num="$2" line="$3"

  case "$line" in
    ""|\#*) return 0 ;; # blank, comment, or `#@` section marker
  esac

  case "$line" in
    *$'\r'*)
      report "$file" "$num" "carriage return found (use LF line endings)"
      return 0
      ;;
  esac

  case "$line" in
    *'|'*) ;;
    *)
      report "$file" "$num" "missing '|' delimiter; expected type|target|reason"
      return 0
      ;;
  esac

  local type="${line%%|*}"
  local rest="${line#*|}"
  local target="${rest%%|*}"
  local reason=""
  local has_reason=0
  if [[ "$rest" == *'|'* ]]; then
    has_reason=1
    reason="${rest#*|}"
  fi

  case "$type" in
    path|pattern|pattern-if|prune|keep|disable|setting) ;;
    *)
      report "$file" "$num" "unknown type '${type}' (expected path, pattern, pattern-if, prune, keep, disable or setting)"
      return 0
      ;;
  esac

  if [[ -z "$target" ]]; then
    report "$file" "$num" "empty target field for '${type}'"
    return 0
  fi

  if [[ "$type" != setting ]]; then
    if [[ "$has_reason" -eq 0 || -z "$reason" ]]; then
      report "$file" "$num" "missing reason field; expected ${type}|target|reason"
    fi
  fi

  case "$type" in
    path|prune|keep)
      if [[ "$type" == keep && "$target" == *$'\t'* ]]; then
        report "$file" "$num" "tab character not allowed in keep target"
      fi
      local msg
      if ! msg="$(check_path_target "$target")"; then
        report "$file" "$num" "$msg"
      fi
      if has_traversal "$target"; then
        report "$file" "$num" "path traversal ('..') not allowed in target: ${target}"
      fi
      ;;
    pattern)
      case "$target" in
        */*)
          report "$file" "$num" "pattern must be a directory name without '/' (got: ${target})"
          ;;
      esac
      if has_traversal "$target"; then
        report "$file" "$num" "path traversal ('..') not allowed in pattern: ${target}"
      fi
      ;;
    pattern-if)
      # Keep in sync with valid_pattern_if_rule() in tm_exclusions.sh.
      case "$target" in
        */*/*|./*|../*|*/.|*/..|*$'\t'*|*$'\r'*) ;;
        ?*/?*) return 0 ;;
      esac
      report "$file" "$num" "pattern-if target must be two basename globs: marker-glob/directory-glob"
      ;;
    disable)
      check_disable_target "$file" "$num" "$target"
      ;;
    setting)
      case "$target" in
        report_path)
          if [[ -z "$reason" ]]; then
            report "$file" "$num" "setting report_path requires a value"
          elif has_traversal "$reason"; then
            report "$file" "$num" "path traversal ('..') not allowed in report_path: ${reason}"
          fi
          ;;
        scan_images|desktop_report|inventory)
          case "$reason" in
            true|1|yes|false|0|no) ;;
            *)
              report "$file" "$num" "setting ${target} must be true/1/yes or false/0/no (got: '${reason}')"
              ;;
          esac
          ;;
        *)
          report "$file" "$num" "unknown setting '${target}' (expected report_path, scan_images, desktop_report or inventory)"
          ;;
      esac
      ;;
  esac
  return 0
}

check_file() {
  local file="$1"
  if [[ ! -f "$file" || ! -r "$file" ]]; then
    printf '%s: error: not a readable file\n' "$file" >&2
    return 2
  fi
  local before="$ERRORS" num=0 line label="$file"
  while IFS= read -r line || [[ -n "$line" ]]; do
    num=$((num + 1))
    check_line "$label" "$num" "$line"
  done < "$file"
  FILES=$((FILES + 1))
  if [[ "$ERRORS" -eq "$before" ]]; then
    printf 'OK   %s\n' "$file"
  else
    printf 'FAIL %s (%d error(s))\n' "$file" "$((ERRORS - before))"
  fi
  return 0
}

main() {
  case "${1:-}" in
    -h|--help) usage; exit 0 ;;
  esac

  local targets=()
  if [[ $# -gt 0 ]]; then
    targets=("$@")
  else
    local f
    for f in "$ROOT"/config/*.conf; do
      [[ -e "$f" ]] && targets+=("$f")
    done
    if [[ ${#targets[@]} -eq 0 ]]; then
      echo "Error: no config/*.conf files found under ${ROOT}" >&2
      exit 2
    fi
  fi

  local f rc=0
  for f in "${targets[@]}"; do
    check_file "$f" || rc=2
  done

  if [[ "$rc" -eq 2 ]]; then
    exit 2
  fi
  if [[ "$ERRORS" -gt 0 ]]; then
    printf 'Config validation failed: %d error(s) in %d file(s).\n' "$ERRORS" "$FILES" >&2
    exit 1
  fi
  printf 'Config validation passed: %d file(s).\n' "$FILES"
}

main "$@"
