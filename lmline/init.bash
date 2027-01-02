#!/usr/bin/env bash

if [[ -z "${BASH_VERSION-}" ]]; then
  printf 'lmline: init.bash requires interactive bash/readline; start bash before sourcing it.\n' >&2
  # SC2317: return ends a sourced file; exit is the executed-script path.
  # shellcheck disable=SC2317
  return 0 2>/dev/null || exit 0
fi
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 2) )); then
  printf 'lmline: init.bash requires bash 4.2 or newer; current version is %s.\n' "$BASH_VERSION" >&2
  # SC2317: return ends a sourced file; exit is the executed-script path.
  # shellcheck disable=SC2317
  return 0 2>/dev/null || exit 0
fi

[[ $- == *i* ]] || return 0

# Alias/function bootstrap guard (scoped; not arbitrary-shadow protection).
# Bash expands aliases while parsing, including inside function definitions.
# Backslashes suppress aliases, but not functions. Detect caller function
# shadows for builtin/command/shopt in isolated POSIX subshells: special
# `unset` takes precedence there, and `command builtin` bypasses builtin/shopt
# functions while enumerating. Any shadow that would affect loaded widget code
# fails closed without changing caller functions, aliases, or options. Other
# arbitrary function shadows and keyword aliases are not claimed here.
__lmline_guard_module_load() (
  [[ -o posix ]] || POSIXLY_CORRECT=1 || \exit 1
  # Probe command before removing it, with builtin unshadowed in a child.
  __LMLINE_INIT_SHADOWS=$(
    \unset -f builtin || \exit 1
    if \builtin declare -F command >/dev/null 2>&1; then
      \builtin printf command
    fi
  ) || \exit 1
  \unset -f command || \exit 1
  for __lmline_probe_name in builtin shopt; do
    if \command builtin declare -F "$__lmline_probe_name" >/dev/null 2>&1; then
      __LMLINE_INIT_SHADOWS+="${__LMLINE_INIT_SHADOWS:+ }$__lmline_probe_name"
    fi
  done
  if [[ -n $__LMLINE_INIT_SHADOWS ]]; then
    \command builtin printf 'lmline: refusing to load with caller function shadow(s): %s; remove the function or start a clean shell before sourcing init.bash.\n' "$__LMLINE_INIT_SHADOWS" >&2
    \exit 1
  fi
)
\__lmline_guard_module_load || \return 0

if ! \command -v bind >/dev/null 2>&1; then
  \command printf 'lmline: bash readline builtin "bind" is unavailable in this shell.\n' >&2
  \command return 0
fi

# Bash expands aliases while parsing, including inside function definitions.
# Disable expansion before Bash reads the widgets and their sourced modules.
# Caller aliases are preserved (not deleted) and restored below. `\command
# builtin` bypasses function shadows for both builtin and shopt.
__LMLINE_INIT_RESTORE_ALIASES=0
if \command builtin shopt -q expand_aliases; then
  \command builtin shopt -u expand_aliases || \command return 1
  __LMLINE_INIT_RESTORE_ALIASES=1
fi

__LMLINE_DIR=${BASH_SOURCE[0]%/*}
if [[ $__LMLINE_DIR == "${BASH_SOURCE[0]}" ]]; then
  __LMLINE_DIR=.
fi
__LMLINE_DIR=$(cd -- "$__LMLINE_DIR" && pwd -P)

__LMLINE_CONFIG_DIR=${LMLINE_CONFIG_DIR:-$HOME/.config/lmline}
# shellcheck source=lmline/config.bash
source "$__LMLINE_DIR/config.bash"
# Prime settings before reading them. The loader records project identity
# after checking consent; the post-load check catches startup edits.
if [[ -f "$__LMLINE_CONFIG_DIR/settings.bash" ]]; then
  __LMLINE_SETTINGS_CKSUM=$(__lmline_settings_cksum 2>/dev/null <"$__LMLINE_CONFIG_DIR/settings.bash") || __LMLINE_SETTINGS_CKSUM=
else
  __LMLINE_SETTINGS_CKSUM=no-settings-file
fi
# Reapply defaults after each full load, not just at shell startup. Removing
# a file-owned value otherwise leaves no executable or candidate count.
__lmline_widget_defaults() {
  : "${LMLINE_ENGINE:=$__LMLINE_DIR/engine}"
  : "${LMLINE_HISTORY_DIR:=$__LMLINE_CONFIG_DIR/history}"
  : "${LMLINE_BIND_KEYS:=1}"
  : "${LMLINE_ASYNC:=0}"
  : "${LMLINE_STATUS_MODE:=inline}"
  : "${LMLINE_SPINNER:=1}"
  : "${LMLINE_SPINNER_INTERVAL:=0.2}"
  : "${LMLINE_DEBUG:=0}"
  : "${LMLINE_CANDIDATE_COUNT:=3}"
  : "${LMLINE_REWRITE_BACKEND:=engine}"
  : "${LMLINE_GENERATE_BACKEND:=engine}"
  : "${LMLINE_FIX_BACKEND:=engine}"
  : "${LMLINE_FIX_CONTEXT_SOURCE:=rerun}"
  : "${LMLINE_KEY_GENERATE:=\C-x\C-g}"
  : "${LMLINE_KEY_REWRITE:=\C-x\C-r}"
  : "${LMLINE_KEY_NEXT:=\C-x\C-n}"
  : "${LMLINE_KEY_PREV:=\C-x\C-p}"
  : "${LMLINE_KEY_EXPLAIN:=\C-x\C-e}"
  : "${LMLINE_KEY_FIX:=\C-x\C-f}"
  : "${LMLINE_KEY_CLIP:=\C-x\C-v}"
  : "${LMLINE_HISTORY_SEARCH:=0}"
  : "${LMLINE_KEY_HISTORY_SEARCH:=\C-x\C-h}"
  : "${LMLINE_HISTORY_SEARCH_ENTRIES:=50}"
  : "${LMLINE_HISTORY_SEARCH_BYTES:=12000}"
  : "${LMLINE_FIX_TIMEOUT:=12}"
  : "${LMLINE_FIX_MAX_OUTPUT:=12000}"
  : "${LMLINE_FIX_ALLOW_MEDIUM:=0}"
  : "${LMLINE_PS0:=🍋‍🟩 }"
}
declare -g +x __LMLINE_WIDGET_SHELL=1
__lmline_load_all_config
__lmline_reload_settings_if_changed "$__LMLINE_CONFIG_DIR"

__lmline_source_runtime() {
  # shellcheck source=lmline/context.bash
  source "$__LMLINE_DIR/context.bash" || return 1
  # shellcheck source=lmline/policy.bash
  source "$__LMLINE_DIR/policy.bash" || return 1
  # shellcheck source=lmline/async.bash
  source "$__LMLINE_DIR/async.bash" || return 1
  # shellcheck source=lmline/actions.bash
  source "$__LMLINE_DIR/actions.bash"
}

# Parse once in the interactive shell, not in a widget's subshell or job.
# Re-sourcing init invalidates the runtime, including after an install change.
__LMLINE_RUNTIME_READY=0
__lmline_load_runtime() {
  [[ $__LMLINE_RUNTIME_READY == 1 ]] && return 0
  __lmline_guard_module_load || return 1
  local __lmline_restore_aliases=0 loaded=0
  if command builtin shopt -q expand_aliases; then
    command builtin shopt -u expand_aliases || return 1
    __lmline_restore_aliases=1
  fi
  if __lmline_source_runtime; then
    loaded=1
  fi
  if (( __lmline_restore_aliases )); then
    command builtin shopt -s expand_aliases || return 1
  fi
  __LMLINE_RUNTIME_READY=$loaded
  (( loaded ))
}

# shellcheck source=lmline/history-search.bash
source "$__LMLINE_DIR/history-search.bash"

declare -ga __LMLINE_CANDIDATES=()
declare -ga __LMLINE_CANDIDATE_RISKS=()
declare -ga __LMLINE_CANDIDATE_REASONS=()
declare -ga __LMLINE_CANDIDATE_FLAGS=()
declare -gi __LMLINE_INDEX=0
declare -g __LMLINE_CANDIDATE_PWD="$PWD"
declare -g __LMLINE_LAST_MODE=""
declare -g __LMLINE_LAST_ORIGINAL=""
declare -g __LMLINE_LAST_APPLIED_LINE=""
declare -gi __LMLINE_ENGINE_STATUS=0
declare -g __LMLINE_ENGINE_ERROR=""
declare -g __LMLINE_ENGINE_OUTPUT=""
declare -g __LMLINE_ENGINE_STATUS_LINE=""
# Re-sourcing must not forget a spool that this shell still owns.
if [[ ! -v __LMLINE_ASYNC_OWNER ]]; then
  declare -gi __LMLINE_ASYNC_OWNER=0
  declare -g __LMLINE_ASYNC_KEY=""
  declare -g __LMLINE_ASYNC_FILE=""
  declare -g __LMLINE_ASYNC_DIR=""
  declare -g __LMLINE_ASYNC_MODE=""
  declare -gi __LMLINE_ASYNC_PID=0
  declare -gi __LMLINE_ASYNC_STARTED=0
  declare -gi __LMLINE_ASYNC_NOTIFIED=0
fi
if [[ ! -v __LMLINE_ASYNC_PROMPT_HOOK_ARRAY ]]; then
  declare -gi __LMLINE_ASYNC_PROMPT_HOOK_ARRAY=0
  declare -gi __LMLINE_ASYNC_PROMPT_HOOK_INDEX=-1
fi
declare -gi __LMLINE_SHOW_CANDIDATE_COUNT=0


__lmline_hint() {
  local action=$1 msg=${2-}
  case "${LMLINE_STATUS_MODE:-inline}" in
    log|debug) [[ -n "$msg" ]] && printf '%s\n' "$msg" >&2 ;;
    silent|none) ;;
    transient) [[ "$action" == clear || "$action" == final ]] && printf '\r\033[K' >&2 || printf '\r\033[K%s' "$msg" >&2 ;;
    *) case "$action" in
        show) printf '\r\033[K%s' "$msg" >&2 ;;
        final) printf '\r\033[K%s\n' "$msg" >&2 ;;
        clear) printf '\r\033[K' >&2 ;;
      esac ;;
  esac
}

__lmline_candidate_position_hint() {
  local count=$1 detail=""
  (( count > 1 )) || return 0
  detail=$__LMLINE_ENGINE_STATUS_LINE
  case "${LMLINE_STATUS_MODE:-inline}" in
    log|debug) printf '%s%s candidates%s\n' "$LMLINE_PS0" "$count" "${detail:+; $detail}" >&2 ;;
    silent|none) ;;
    *) printf '\n%s%s candidates%s\n' "$LMLINE_PS0" "$count" "${detail:+; $detail}" >&2 ;;
  esac
}

__lmline_candidate_notice() {
  local msg=$1
  case "${LMLINE_STATUS_MODE:-inline}" in
    silent|none) ;;
    log|debug) [[ -n "$msg" ]] && printf '%s\n' "$msg" >&2 ;;
    *) [[ -n "$msg" ]] && printf '\n%s\n' "$msg" >&2 ;;
  esac
}

__lmline_history_notice() {
  local notice_status=${1:-1}
  if (( notice_status == 1 )); then
    __lmline_candidate_notice "${LMLINE_PS0}suggestion not saved: history lock timed out"
  elif (( notice_status == 3 )); then
    __lmline_candidate_notice "${LMLINE_PS0}suggestion not saved: history log has an unterminated final record"
  else
    __lmline_candidate_notice "${LMLINE_PS0}suggestion not saved: history recording failed"
  fi
}

__lmline_spinner_enabled() {
  [[ "${LMLINE_SPINNER:-1}" == 1 && -t 2 ]] || return 1
  case "${LMLINE_STATUS_MODE:-inline}" in
    inline|transient) return 0 ;;
    *) return 1 ;;
  esac
}

__lmline_progress_label() {
  local file=$1 fallback=$2 label
  if [[ -f "$file" ]]; then
    label=$(awk '/^lmline-progress: / { sub(/^lmline-progress: /, ""); last=$0 } END { print last }' "$file" 2>/dev/null)
  fi
  printf '%s' "${label:-$fallback}"
}

__lmline_strip_progress_lines() {
  sed '/^lmline-progress: /d; /^lmline-meta: /d; /^lmline-status: /d; /^lmline-search: /d; /^lmline-citation: /d'
}

__lmline_read_engine_meta() {
  local file=$1
  __LMLINE_ENGINE_STATUS_LINE=""
  [[ -f "$file" ]] || return 0
  __LMLINE_ENGINE_STATUS_LINE=$(__lmline_action_meta_status <"$file" 2>/dev/null) || __LMLINE_ENGINE_STATUS_LINE=""
}

__lmline_clear_candidates() {
  __LMLINE_CANDIDATES=()
  __LMLINE_CANDIDATE_RISKS=()
  __LMLINE_CANDIDATE_REASONS=()
  __LMLINE_CANDIDATE_FLAGS=()
  __LMLINE_LAST_APPLIED_LINE=
  __LMLINE_INDEX=0
  __LMLINE_SHOW_CANDIDATE_COUNT=0
}

# Bash 5.0 changed bind -x READLINE_POINT from byte offsets to character
# offsets. Keep the engine and saved request state character-based.
__lmline_readline_point_is_char_version() {
  (( $1 >= 5 ))
}
if __lmline_readline_point_is_char_version "${BASH_VERSINFO[0]}"; then
  __LMLINE_READLINE_POINT_IS_CHAR=1
else
  __LMLINE_READLINE_POINT_IS_CHAR=0
fi

__lmline_current_point_chars() {
  local line=$1 point=${READLINE_POINT-} prefix
  if [[ -z $point ]]; then
    __LMLINE_POINT_CHARS=${#line}
  elif (( __LMLINE_READLINE_POINT_IS_CHAR )); then
    __LMLINE_POINT_CHARS=$point
  else
    # Slice the Readline byte offset under C, then count it in the caller locale.
    # LC_ALL is deliberately saved and restored around the byte-only operation.
    # shellcheck disable=SC2031
    local lc_all_set=${LC_ALL+x} lc_all=${LC_ALL-} LC_ALL
    LC_ALL=C
    prefix=${line:0:point}
    if [[ $lc_all_set ]]; then LC_ALL=$lc_all; else unset LC_ALL; fi
    __LMLINE_POINT_CHARS=${#prefix}
  fi
}

__lmline_set_readline_point() {
  local line=$1 point=${2:-0} prefix
  if (( __LMLINE_READLINE_POINT_IS_CHAR )); then
    READLINE_POINT=$point
    return 0
  fi
  prefix=${line:0:point}
  local LC_ALL
  LC_ALL=C
  READLINE_POINT=${#prefix}
}

# Never cycle a previous result under a new recording mode, even while pending.
__lmline_begin_request() {
  __lmline_clear_candidates
  __LMLINE_CANDIDATE_PWD=$PWD
  __LMLINE_LAST_MODE=$1
  __LMLINE_LAST_ORIGINAL=$2
  __lmline_current_point_chars "$2"
  __LMLINE_ORIGINAL_POINT=$__LMLINE_POINT_CHARS
}

# Parses "lmline-candidate:" protocol lines from stdin into the candidate
# arrays. The engine owns validation and risk classification; this keeps only
# a control-character defense and dedupe. Multi-line candidates arrive as one
# physical line with backslash-escaped newlines and a `multiline` flag; they
# are decoded here to their inert multi-line form (inserted, never executed).
__lmline_parse_candidates() {
  local payload risk reason flags candidate existing seen decoded markers
  local LC_ALL=C
  __lmline_clear_candidates
  while IFS= read -r payload; do
    # Prefix removal and test stay case-sensitive even under nocasematch.
    [ "${payload#lmline-candidate: }" != "$payload" ] || continue
    payload=${payload#lmline-candidate: }
    # Bash treats tab as IFS whitespace and strips it from the last field;
    # split the protocol separators explicitly to preserve candidate bytes.
    [[ "$payload" == *$'\t'*$'\t'*$'\t'* ]] || continue
    risk=${payload%%$'\t'*}; payload=${payload#*$'\t'}
    reason=${payload%%$'\t'*}; payload=${payload#*$'\t'}
    flags=${payload%%$'\t'*}; candidate=${payload#*$'\t'}
    [[ -n "$candidate" ]] || continue
    [[ -n "$flags" ]] || flags='-'
    markers=,$flags,
    if [ "${markers#*,multiline,}" != "$markers" ]; then
      __lmline_decode_candidate_from_protocol "$candidate" decoded || continue
      [[ -n "$decoded" ]] || continue
      candidate=$decoded
    fi
    [[ "$candidate" != *$'\r'* ]] || continue
    __lmline_has_unsafe_unicode_control "$candidate" && continue
    [[ "$candidate" != *[$'\001'-$'\010'$'\013'$'\014'$'\016'-$'\037'$'\177']* ]] || continue
    if [ "$risk" != high ] && [ "$risk" != medium ] && [ "$risk" != low ]; then
      risk=high
      reason='unknown risk annotation'
    fi
    [ "$__LMLINE_LAST_MODE" = rewrite ] && [ "$candidate" = "$__LMLINE_LAST_ORIGINAL" ] && continue
    seen=0
    for existing in ${__LMLINE_CANDIDATES[@]+"${__LMLINE_CANDIDATES[@]}"}; do
      # Command identity must not follow the caller's nocasematch setting.
      [ "$existing" = "$candidate" ] && { seen=1; break; }
    done
    (( seen == 1 )) && continue
    __LMLINE_CANDIDATES+=("$candidate")
    __LMLINE_CANDIDATE_RISKS+=("$risk")
    __LMLINE_CANDIDATE_REASONS+=("$reason")
    __LMLINE_CANDIDATE_FLAGS+=("${flags:--}")
  done
  # Only a changed rewrite gets a cycling target, always in the last slot.
  if [[ $__LMLINE_LAST_MODE == rewrite ]] && ((${#__LMLINE_CANDIDATES[@]})); then
    __LMLINE_CANDIDATES+=("$__LMLINE_LAST_ORIGINAL")
    __LMLINE_CANDIDATE_RISKS+=(low)
    __LMLINE_CANDIDATE_REASONS+=('-')
    __LMLINE_CANDIDATE_FLAGS+=(original)
  fi
}

__lmline_wait_with_spinner() {
  local pid=$1 label=$2 progress_file=${3:-} frame_index=0 tick=0 elapsed=0 interval=${LMLINE_SPINNER_INTERVAL:-0.2} current_label status=0
  local progress_fd='' guard_fd='' line partial='' last_label='' progress_prefix='lmline-progress: '
  local -a frames=('.  ' '.. ' '...')
  if ! __lmline_spinner_enabled; then
    wait "$pid" || status=$?
    return "$status"
  fi
  # Only regular engine logs can be drained without blocking. Keep independent
  # offsets because line reads may discard NULs and change prefix matching.
  if [[ -f "$progress_file" ]]; then
    { exec {progress_fd}<"$progress_file"; } 2>/dev/null || progress_fd=
    if [[ -n "$progress_fd" ]]; then
      { exec {guard_fd}<"$progress_file"; } 2>/dev/null || {
        exec {progress_fd}<&-
        progress_fd=
      }
    fi
  fi
  while kill -0 "$pid" 2>/dev/null; do
    if [[ -n "$progress_fd" ]]; then
      while IFS= read -r -u "$progress_fd" line; do
        line=$partial$line
        partial=
        builtin test "${line:0:${#progress_prefix}}" = "$progress_prefix" && last_label=${line#"$progress_prefix"}
      done
      partial=$partial$line
      # Check after draining so a concurrent append cannot hide a NUL in the
      # bytes just read. Once found, retain awk's exact binary-file semantics.
      if IFS= read -r -d '' -u "$guard_fd" line; then
        line=
        exec {progress_fd}<&- {guard_fd}<&-
        progress_fd=
      else
        line=
        current_label=$last_label
        builtin test "${partial:0:${#progress_prefix}}" = "$progress_prefix" && current_label=${partial#"$progress_prefix"}
        current_label=${current_label:-$label}
      fi
    fi
    if [[ -z "$progress_fd" ]]; then
      current_label=$(__lmline_progress_label "$progress_file" "$label")
    fi
    __lmline_hint show "${LMLINE_PS0}${current_label}${frames[$frame_index]} ${elapsed}s"
    sleep "$interval"
    frame_index=$(( (frame_index + 1) % ${#frames[@]} ))
    tick=$((tick + 1))
    (( tick % 5 == 0 )) && elapsed=$((elapsed + 1))
  done
  [[ -n "$progress_fd" ]] && exec {progress_fd}<&- {guard_fd}<&-
  wait "$pid" || status=$?
  return "$status"
}

__lmline_run_internal_job() {
  local label=$1 output_file=$2 had_monitor=0 pid status
  shift 2
  case $- in
    *m*) had_monitor=1; set +m ;;
  esac
  # The job and everything it creates stay private; the caller keeps its umask.
  { ( umask 077; "$@" >"$output_file" 2>&1 ) & pid=$!; } 2>/dev/null
  status=0
  __lmline_wait_with_spinner "$pid" "$label" "$output_file" || status=$?
  __lmline_hint clear
  (( had_monitor == 1 )) && set -m
  return "$status"
}

__lmline_debug_log() {
  [[ "${LMLINE_DEBUG:-0}" == 1 ]] || return 0
  printf 'lmline debug: %s\n' "$*" >&2
}

__lmline_ignore_space() {
  [[ $1 != history-search && $2 == ' '* ]] || return 1
  case :${HISTCONTROL-}: in
    *:ignorespace:*|*:ignoreboth:*) return 0 ;;
    *) return 1 ;;
  esac
}

__lmline_set_line() {
  local line=$1
  if [[ $line != ' '* ]] && __lmline_ignore_space "$__LMLINE_LAST_MODE" "$__LMLINE_LAST_ORIGINAL"; then
    line=" $line"
  fi
  READLINE_LINE=$line
  __lmline_set_readline_point "$READLINE_LINE" "${#READLINE_LINE}"
}

# Active scalar/integer settings may be shell locals as well as exported
# values. Keep one filtered name list for engine forwarding and async identity.
__lmline_widget_setting_names() {
  local names indexed assoc namerefs declaration flags name excluded=" "
  names=$(set -o pipefail; command builtin compgen -v LMLINE_ | LC_ALL=C sort) || return 1
  indexed=$(command builtin compgen -A arrayvar LMLINE_) || indexed=
  # Scalar declare -p output can contain literal newlines on Bash 4.2; inspect
  # only array and nameref declarations, whose values are not needed here.
  assoc=$(command builtin declare -p -A) || return 1
  while IFS= read -r declaration; do
    declaration=${declaration#declare }
    flags=${declaration%% *}
    name=${declaration#* }
    name=${name%%=*}
    [[ $flags == *A* && $name =~ ^LMLINE_[A-Z0-9_]+$ ]] && excluded+="$name "
  done <<< "$assoc"
  if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) )); then
    namerefs=$(command builtin declare -p -n) || return 1
    while IFS= read -r declaration; do
      declaration=${declaration#declare }
      flags=${declaration%% *}
      name=${declaration#* }
      name=${name%%=*}
      [[ $flags == *n* && $name =~ ^LMLINE_[A-Z0-9_]+$ ]] && excluded+="$name "
    done <<< "$namerefs"
  fi
  while IFS= read -r name; do
    [[ $name =~ ^LMLINE_[A-Z0-9_]+$ ]] || continue
    case $name in LMLINE_SHELL_FUNCTIONS|LMLINE_SHELL_ALIASES|LMLINE_EXPORTED_FUNCTIONS) continue;; esac
    case $'\n'$indexed$'\n' in *$'\n'"$name"$'\n'*) continue;; esac
    case $excluded in *" $name "*) continue;; esac
    printf '%s\n' "$name" || return 1
  done <<< "$names"
}

__lmline_export_widget_settings() {
  local names name
  names=$(__lmline_widget_setting_names) || return 1
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    command builtin export "$name" || return 1
  done <<< "$names"
}

__lmline_widget_settings_frame() {
  local names name
  names=$(__lmline_widget_setting_names) || return 1
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    printf '%s\0%s\0' "$name" "${!name}" || return 1
  done <<< "$names"
}

__lmline_call_engine_raw() (
  local mode=$1
  local line=$2
  local point=$3
  local tmp line_file context_file status
  status=0
  __lmline_export_widget_settings || return 1
  if { [[ "$mode" == rewrite && "${LMLINE_REWRITE_BACKEND:-engine}" == copilot ]] ||
       [[ "$mode" == generate && "${LMLINE_GENERATE_BACKEND:-engine}" == copilot ]]; }; then
    __lmline_copilot_candidates "$line" "$point" bash "$mode" || status=$?
    return "$status"
  fi
  tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-gen.XXXXXX") || return 1
  if [[ "${4-}" == async ]]; then
    # This invocation runs in the private async worker, never the caller shell.
    trap 'rm -rf -- "${tmp:-}"; exit 143' TERM
  fi
  line_file=$tmp/line
  context_file=$tmp/context
  printf '%s' "$line" >"$line_file"
  local __LMLINE_CALLER_ALIASES
  if ! __LMLINE_CALLER_ALIASES=$(__lmline_collect_shell_aliases); then
    rm -rf "$tmp"
    return 1
  fi
  if ! export -n __LMLINE_CALLER_ALIASES; then
    rm -rf "$tmp"
    return 1
  fi
  __lmline_context_file "$context_file" "$line" "$mode"

  LMLINE_SHELL_ALIASES="$__LMLINE_CALLER_ALIASES" \
  LMLINE_SHELL_FUNCTIONS=$(__lmline_collect_shell_functions) \
  LMLINE_EXPORTED_FUNCTIONS=$(__lmline_collect_exported_functions) "$LMLINE_ENGINE" \
    --mode "$mode" \
    --shell bash \
    --cwd "$PWD" \
    --point "$point" \
    --line-file "$line_file" \
    --context-file "$context_file" \
    --n "$LMLINE_CANDIDATE_COUNT" || status=$?
  rm -rf "$tmp"
  return "$status"
)

__lmline_call_engine() {
  local mode=$1
  local line=$2
  local point=$3
  local label=${4:-generating}
  local output status tmp output_file pid
  __LMLINE_ENGINE_STATUS=0
  __LMLINE_ENGINE_ERROR=""
  __LMLINE_ENGINE_OUTPUT=""
  __LMLINE_ENGINE_STATUS_LINE=""
  tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-call.XXXXXX") || return 1
  # The caller's umask may deny writes in a fresh directory; the internal job
  # needs that directory for its private output file.
  chmod 700 "$tmp" 2>/dev/null || { rm -rf "$tmp"; return 1; }
  output_file=$tmp/output
  status=0
  __lmline_run_internal_job "$label" "$output_file" __lmline_call_engine_raw "$mode" "$line" "$point" || status=$?
  __lmline_read_engine_meta "$output_file"
  output=$(__lmline_strip_progress_lines <"$output_file" 2>/dev/null || true)
  rm -rf "$tmp"
  if (( status == 0 )); then
    __LMLINE_ENGINE_OUTPUT=$output
    printf '%s\n' "$output"
    return 0
  fi
  __LMLINE_ENGINE_STATUS=$status
  if [[ -n "$output" ]]; then
    __LMLINE_ENGINE_ERROR=$(printf '%s' "$output" | __lmline_display_error_line 300)
    __lmline_debug_log "$__LMLINE_ENGINE_ERROR"
  else
    __LMLINE_ENGINE_ERROR="engine exited with status $status"
  fi
  return "$status"
}

__lmline_run_explain_engine() {
  local engine=$1 shell_name=$2 point=$3 line_file=$4 context_file=$5
  local tmp output_file status
  tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-expl.XXXXXX") || return 1
  output_file=$tmp/output
  status=0
  __lmline_run_internal_job "explaining" "$output_file" "$engine" --mode explain --shell "$shell_name" --cwd "$PWD" --point "$point" --line-file "$line_file" --context-file "$context_file" --n 1 || status=$?
  cat "$output_file" 2>/dev/null || true
  rm -rf "$tmp"
  return "$status"
}

__lmline_engine_error_hint() {
  __lmline_engine_error_message "$LMLINE_PS0" "${__LMLINE_ENGINE_ERROR:-engine failed}"
}

# Names-only caller namespace for async request keys. Hash the shell
# functions, exported functions and aliases supplied to validation.
__lmline_async_caller_names_key() (
  local shell_functions exported_functions aliases names_hash name functions_remaining needle
  shell_functions=$(__lmline_collect_shell_functions 2>/dev/null) || return 1
  exported_functions=$(__lmline_collect_exported_functions 2>/dev/null) || return 1
  aliases=$(__lmline_collect_shell_aliases 2>/dev/null) || return 1
  # Keep exported bodies out of the external hash process environment. The
  # exact name lists are already captured, and this private subshell leaves the
  # caller's exported functions untouched. Define the helper after capture
  # to preserve the exact name inputs; POSIX mode selects the special builtin.
  # Avoid assigning POSIXLY_CORRECT when POSIX mode is already enabled: the
  # caller may have made it readonly.
  __lmline_unexport_function() { __lmline_unexport_function_impl "$@"; }
  # In protected shells the exported-name collector reports inherited
  # records that were never imported as functions; only live shell functions
  # can be safely unexported there.
  if [[ -o privileged ]]; then
    # Protected Bash can report inherited names whose bodies were never
    # imported. If any are not live shell functions, export -nf cannot remove
    # their environment records, so fail before starting the hash child.
    while IFS= read -r name; do
      [[ -n $name ]] || continue
      needle=$'\n'"$name"$'\n'
      [[ $'\n'$shell_functions$'\n' == *"$needle"* ]] || return 1
    done <<< "$exported_functions"
    functions_remaining=$shell_functions
  else
    functions_remaining=$exported_functions
  fi
  __lmline_unexport_functions() { __lmline_unexport_functions_list "$functions_remaining"; }
  if [[ -o posix ]]; then
    __lmline_unexport_functions || return 1
  else
    __lmline_in_posix_mode __lmline_unexport_functions || return 1
  fi
  names_hash=$(printf 'shell-functions\n%s\nexported-functions\n%s\nshell-aliases\n%s\n' \
    "$shell_functions" "$exported_functions" "$aliases" | __lmline_hash_stdin 2>/dev/null) || return 1
  [[ -n "$names_hash" ]] || return 1
  printf '%s' "$names_hash"
)

# Hash the exact scalar/integer settings that widgets forward to each engine.
# NUL framing distinguishes empty values and preserves embedded newlines.
__lmline_async_settings_key() (
  __lmline_prepare_hash_environment || return 1
  set -o pipefail
  __lmline_widget_settings_frame | bash -p -c '
    set -o pipefail
    if command -v sha256sum >/dev/null 2>&1; then hash=sha256sum
    elif command -v shasum >/dev/null 2>&1; then hash=shasum
    elif command -v cksum >/dev/null 2>&1; then hash=cksum
    else exit 1; fi
    case $hash in
      sha256sum) sha256sum | cut -d " " -f 1;;
      shasum) shasum -a 256 | cut -d " " -f 1;;
      cksum) cksum;;
    esac
  '
)

# Hash shell-local context settings, PATH and the effective front end in one
# private pass. The child environment is covered by __lmline_async_settings_key.
__lmline_async_frontend_key() (
  set -o pipefail
  local backend digest name
  # Only exported functions can reach hashing subprocesses.
  __lmline_unexport_all_exported || return 1
  case $1 in
    generate) backend=${LMLINE_GENERATE_BACKEND:-engine} ;;
    rewrite) backend=${LMLINE_REWRITE_BACKEND:-engine} ;;
    *) return 1 ;;
  esac
  digest=$({
    printf '%s\0%s\0' "${LMLINE_ENGINE-}" "$backend"
    for name in PATH \
      LMLINE_INCLUDE_SHELL_CONTEXT \
      LMLINE_INCLUDE_PROJECT_CONTEXT \
      LMLINE_INCLUDE_CWD_CONTEXT \
      LMLINE_INCLUDE_GIT_CONTEXT \
      LMLINE_INCLUDE_SUGGESTED_COMMANDS \
      LMLINE_TOOL_MODE \
      LMLINE_TOOL_COMMAND_EXISTS \
      LMLINE_TOOL_COMMANDS \
      LMLINE_TOOL_COMMAND_INFO \
      LMLINE_TOOL_FILES \
      LMLINE_TOOL_GIT_STATUS \
      LMLINE_TOOL_FILE_EXCERPT \
      LMLINE_TOOL_GIT_STATUS_LINES \
      LMLINE_TOOL_INFO_LINE_BYTES \
      LMLINE_SUGGESTED_COMMANDS_FILE \
      LMLINE_SUGGESTED_COMMANDS_LIMIT \
      LMLINE_PROJECT_MARKERS_FILE \
      LMLINE_USER_RULES_DIR \
      LMLINE_DEFAULTS_DIR; do
      printf '%s\0' "$name"
      if [[ -v $name ]]; then
        printf 'set\0%s\0' "${!name}"
      else
        printf 'unset\0'
      fi
    done
  } | __lmline_hash_stdin 2>/dev/null) || return 1
  [[ -n "$digest" ]] || return 1
  printf '%s' "$digest"
)

# A completed spool can outlive the supervisor and its PID allocation.
__lmline_async_running() {
  (( __LMLINE_ASYNC_PID > 0 )) &&
    [[ ! -f "$__LMLINE_ASYNC_FILE" && ! -f "$__LMLINE_ASYNC_FILE.failed" ]] &&
    kill -0 "$__LMLINE_ASYNC_PID" 2>/dev/null
}

__lmline_async_cleanup() {
  [[ $__LMLINE_ASYNC_OWNER == "$BASHPID" && -n "$__LMLINE_ASYNC_FILE" ]] || return 0
  if __lmline_async_running; then
    kill -TERM "$__LMLINE_ASYNC_PID" 2>/dev/null || true
    wait "$__LMLINE_ASYNC_PID" 2>/dev/null || true
  fi
  if [[ -n "${__LMLINE_ASYNC_DIR:-}" ]]; then
    command rm -rf -- "$__LMLINE_ASYNC_DIR"
    __LMLINE_ASYNC_DIR=""
  fi
  __LMLINE_ASYNC_FILE=""
  __LMLINE_ASYNC_MODE=""
  __LMLINE_ASYNC_PID=0
  __LMLINE_ASYNC_KEY=""
  __lmline_sync_prompt_hook
}

__lmline_async_exit_cleanup() {
  __lmline_async_cleanup || :
  return "$1"
}

__lmline_async_install_exit_trap() {
  [[ $BASHPID == "$$" ]] || return 0
  local saved prefix='__lmline_async_exit_cleanup "$?" && :'
  saved=$(trap -p EXIT)
  # Decode Bash's quoted action, without running it. Chain in the trap's own
  # scope and keep its original $? without triggering errexit on nonzero exit.
  set -- ''
  if [[ -n $saved ]]; then
    eval "set -- ${saved#trap -- }"
  fi
  [[ $1 == "$prefix" || $1 == "$prefix"$'\n'* ]] && return 0
  builtin trap -- "$prefix${1:+$'\n'$1}" EXIT
}

__lmline_async_start() {
  local mode=$1 line=$2 point=$3 async_file=$4 request_key=${5-}
  __lmline_async_install_exit_trap
  __LMLINE_ASYNC_OWNER=$BASHPID
  __lmline_supervise "$async_file" __lmline_call_engine_raw "$mode" "$line" "$point" async &
  __LMLINE_ASYNC_PID=$!
  __LMLINE_ASYNC_KEY=$request_key
  __LMLINE_ASYNC_FILE=$async_file
  __LMLINE_ASYNC_MODE=$mode
  __LMLINE_ASYNC_STARTED=$(date +%s)
  __LMLINE_ASYNC_NOTIFIED=0
  __lmline_sync_prompt_hook
}

# Run after the user's prompt code so it still sees $? and PIPESTATUS.
# Keep Bash 5's prompt-command array intact and remove only our own element.
__lmline_sync_prompt_hook() {
  local hook=$'\n__lmline_async_prompt_check' current=${PROMPT_COMMAND-} updated index=0 declaration
  declaration=$(declare -p PROMPT_COMMAND 2>/dev/null || :)
  if [[ $declaration == 'declare -a '* || $declaration == 'declare -ax '* ]]; then
    if [[ ${LMLINE_ASYNC_NOTIFY:-0} == 1 && $__LMLINE_ASYNC_NOTIFIED == 0 && -n $__LMLINE_ASYNC_FILE ]]; then
      if (( __LMLINE_ASYNC_PROMPT_HOOK_ARRAY )) &&
        [[ ${PROMPT_COMMAND[$__LMLINE_ASYNC_PROMPT_HOOK_INDEX]-} == __lmline_async_prompt_check ]]; then
        return 0
      fi
      PROMPT_COMMAND+=(__lmline_async_prompt_check)
      for index in "${!PROMPT_COMMAND[@]}"; do :; done
      __LMLINE_ASYNC_PROMPT_HOOK_ARRAY=1
      __LMLINE_ASYNC_PROMPT_HOOK_INDEX=$index
    elif (( __LMLINE_ASYNC_PROMPT_HOOK_ARRAY )); then
      index=$__LMLINE_ASYNC_PROMPT_HOOK_INDEX
      [[ ${PROMPT_COMMAND[$index]-} != __lmline_async_prompt_check ]] || unset "PROMPT_COMMAND[$index]"
      __LMLINE_ASYNC_PROMPT_HOOK_ARRAY=0
      __LMLINE_ASYNC_PROMPT_HOOK_INDEX=-1
    fi
    return 0
  fi
  __LMLINE_ASYNC_PROMPT_HOOK_ARRAY=0
  __LMLINE_ASYNC_PROMPT_HOOK_INDEX=-1
  updated=${current%"$hook"}
  if [[ ${LMLINE_ASYNC_NOTIFY:-0} == 1 && $__LMLINE_ASYNC_NOTIFIED == 0 && -n $__LMLINE_ASYNC_FILE ]]; then
    updated+=$hook
  fi
  # Scalar form: this path runs only when PROMPT_COMMAND is not an array.
  # shellcheck disable=SC2178
  [ "$current" = "$updated" ] || PROMPT_COMMAND=$updated
}

# Opt-in prompt hook (LMLINE_ASYNC_NOTIFY=1): announces once, at the next
# prompt, that a background generation finished and which key inserts it.
__lmline_async_prompt_check() {
  [[ -n "${__LMLINE_ASYNC_FILE:-}" && ${__LMLINE_ASYNC_PID:-0} -gt 0 ]] || return 0
  (( __LMLINE_ASYNC_NOTIFIED == 0 )) || return 0
  __lmline_async_running && return 0
  __LMLINE_ASYNC_NOTIFIED=1
  __lmline_sync_prompt_hook
  if [[ -s "$__LMLINE_ASYNC_FILE" ]]; then
    __lmline_reload_settings_if_changed "$__LMLINE_CONFIG_DIR" || return 0
    [[ ${LMLINE_ASYNC_NOTIFY:-0} == 1 ]] || return 0
    local shortcut=$LMLINE_KEY_GENERATE
    [[ $__LMLINE_ASYNC_MODE == rewrite ]] && shortcut=$LMLINE_KEY_REWRITE
    printf '%ssuggestion ready; press %s to insert only if the original request still matches\n' "$LMLINE_PS0" "$shortcut" >&2
  fi
  return 0
}

# The log holds the user's own command lines, so establish the directory's
# privacy before opening the log. Ownership and mode are re-checked on every
# record: a loosened directory must not leak the next one.
__lmline_history_dir_ready() {
  local dir=${LMLINE_HISTORY_DIR:-}
  [[ -n "$dir" ]] || return 1
  # Directory utilities parse a leading dash as an option; use an equivalent
  # relative spelling, as the trace directory guard does.
  [[ "$dir" != -* ]] || dir=./$dir
  # A trailing slash resolves a symlink before [[ -L ]] can see it. Use the
  # normalized path for every check and for the append after this returns.
  while [[ $dir == */ && $dir != / ]]; do
    dir=${dir%/}
  done
  LMLINE_HISTORY_DIR=$dir
  __lmline_path_has_traversal_after_component "$dir" && return 1
  # Recheck after creation: a symlink swapped in during mkdir must not pass.
  [[ ! -L "$dir" ]] || return 1
  __lmline_private_dir_ready "$dir" || return 1
  [[ ! -L "$dir" ]] || return 1
}

__lmline_history_log_ready() {
  local dir=${LMLINE_HISTORY_DIR:-} history_log permissions previous_umask create_status=0
  [[ -n "$dir" ]] || return 1
  history_log=$dir/suggestions.log
  if [[ -e "$history_log" || -L "$history_log" ]]; then
    [[ -f "$history_log" && ! -L "$history_log" && -O "$history_log" ]] || return 1
    chmod 600 "$history_log" 2>/dev/null || return 1
  else
    previous_umask=$(umask) || return 1
    umask 077
    : >>"$history_log" 2>/dev/null || create_status=1
    umask "$previous_umask"
    (( create_status == 0 )) || return 1
  fi
  permissions=$(stat -c %a "$history_log" 2>/dev/null || stat -f %Lp "$history_log" 2>/dev/null) || return 1
  [[ $permissions =~ ^0?600$ ]]
}

__lmline_record_suggestion() {
  [[ $1 == history-search ]] && return 0
  # Only an exact 1 enables recording; unset, empty and other values skip it.
  [[ ${LMLINE_RECORD_SUGGESTIONS-} == 1 ]] || return 0
  __lmline_ignore_space "$1" "$2" && return 0
  # BASHPID tracks the actual process; $$ stays the parent shell PID in subshells.
  local mode=$1 original=$2 candidate=$3 date_id timestamp tz_declaration tz_attributes record bytes=0 append_status=0 writer_pid=${BASHPID:-$$}
  # Bash 4.2+ printf %T avoids an external date process. Keep the normal
  # command path when either utility is overridden by a shell function.
  if builtin declare -F date >/dev/null 2>&1 || builtin declare -F printf >/dev/null 2>&1; then
    timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
  else
    # A readonly TZ cannot be temporarily overridden for UTC formatting.
    tz_declaration=$(builtin declare -p TZ 2>/dev/null) || tz_declaration=
    tz_attributes=${tz_declaration#declare }
    tz_attributes=${tz_attributes%% *}
    case $tz_attributes in
      -*r*) timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) ;;
      *) TZ=UTC0 printf -v timestamp '%(%Y-%m-%dT%H:%M:%SZ)T' -1 ;;
    esac
  fi
  case $timestamp in
    ????-??-??T??:??:??Z) date_id=${timestamp//[-:TZ]/} ;;
    *) date_id=$timestamp ;;
  esac
  # Two accepts in one second from the same shell still need distinct IDs.
  case ${__LMLINE_HISTORY_ID_SEQUENCE-} in
    ''|*[!0-9]*) __LMLINE_HISTORY_ID_SEQUENCE=0 ;;
  esac
  __LMLINE_HISTORY_ID_SEQUENCE=$((10#$__LMLINE_HISTORY_ID_SEQUENCE + 1))
  # %n counts the quoted bytes; the here-string adds one newline.
  builtin printf -v record 'id=%q\ntimestamp=%q\ncwd=%q\nmode=%q\noriginal=%q\ncandidate=%q%n' \
    "$date_id-$writer_pid-$__LMLINE_HISTORY_ID_SEQUENCE" "$timestamp" "$PWD" "$mode" "$original" "$candidate" bytes || return 2
  __lmline_history_dir_ready || return 2
  __lmline_history_log_ready || return 2
  command perl -- "$__LMLINE_DIR/history.pl" write "$LMLINE_HISTORY_DIR" "$((bytes + 1))" \
    "${LMLINE_HISTORY_MAX_BYTES-}" "${LMLINE_HISTORY_SAVE_WAIT_MS-}" 2>/dev/null <<<"$record" || append_status=$?
  # Exit 75 means contention and 76 an unterminated tail; other errors are not timeouts.
  case $append_status in
    0) return 0 ;;
    75) return 1 ;;
    76) return 3 ;;
    *) return 2 ;;
  esac
}

# Applies the candidate at the given index using the engine's risk/flag
# annotations; no local risk re-evaluation.
__lmline_apply_candidate() {
  local idx=$1
  local cmd=${__LMLINE_CANDIDATES[$idx]}
  local risk=${__LMLINE_CANDIDATE_RISKS[$idx]:-high}
  local reason=${__LMLINE_CANDIDATE_REASONS[$idx]:--}
  local flags=${__LMLINE_CANDIDATE_FLAGS[$idx]:--} display_reason
  local n=${#__LMLINE_CANDIDATES[@]} pos=$((idx + 1)) truncated=0
  # The flags field holds comma-separated markers, so a marker is present
  # only as a whole one: a token that merely carries the word does not
  # mark the candidate.
  [[ ",$flags," == *,truncated,* || "$cmd" == "# TRUNCATED: "* ]] && truncated=1
  if [ "${__LMLINE_LAST_MODE:-}" = rewrite ] && [ "$cmd" = "${__LMLINE_LAST_ORIGINAL:-}" ]; then
    READLINE_LINE=$cmd
    __lmline_set_readline_point "$READLINE_LINE" "${__LMLINE_ORIGINAL_POINT:-${#cmd}}"
    __LMLINE_LAST_APPLIED_LINE=$READLINE_LINE
    if (( __LMLINE_SHOW_CANDIDATE_COUNT == 1 )); then
      __lmline_candidate_position_hint "$n"
    elif (( n > 1 )); then
      __lmline_hint show "${LMLINE_PS0}${pos}/${n} (original)"
    else
      __lmline_hint clear
    fi
    __LMLINE_SHOW_CANDIDATE_COUNT=0
    local record_status=0
    __lmline_record_suggestion "${__LMLINE_LAST_MODE:-unknown}" "${__LMLINE_LAST_ORIGINAL:-}" "$cmd" || record_status=$?
    if (( record_status != 0 )); then
      __lmline_history_notice "$record_status"
    fi
    return 0
  fi
  # The user can change comment parsing between generation and cycling.
  # Check possible word starts without trying to parse shell quoting.
  if ! builtin shopt -q interactive_comments &&
     [[ $risk == high || " $cmd" =~ [[:space:]\;\&\|\(\)\<\>]# ]]; then
    __LMLINE_SHOW_CANDIDATE_COUNT=0
    __lmline_candidate_notice "${LMLINE_PS0}${pos}/${n} not inserted; requires shopt -s interactive_comments"
    return 0
  fi
  if [[ "$risk" == high || "$risk" == medium ]]; then
    display_reason=$(__lmline_display_field "$reason") || display_reason='[unavailable]'
  fi
  case "$risk" in
    high)
      if [[ "$cmd" == *$'\n'* ]]; then
        __lmline_set_line "# REVIEW REQUIRED: ${cmd//$'\n'/$'\n# '}"
      else
        __lmline_set_line "# REVIEW REQUIRED: $cmd"
      fi
      __lmline_candidate_notice "${LMLINE_PS0}${pos}/${n} high-risk; inserted as comment ($display_reason)"
      ;;
    medium)
      __lmline_set_line "$cmd"
      __lmline_candidate_notice "${LMLINE_PS0}${pos}/${n} medium-risk; review before Enter ($display_reason)"
      ;;
    low)
      __lmline_set_line "$cmd"
      if (( truncated == 1 )); then
        __lmline_candidate_notice "${LMLINE_PS0}${pos}/${n} candidate-truncated to ${LMLINE_MAX_CANDIDATE_BYTES:-4096} bytes"
      elif (( __LMLINE_SHOW_CANDIDATE_COUNT == 1 )); then
        __lmline_candidate_position_hint "$n"
      elif (( n > 1 )); then
        # Cycling: show the position so next/prev never feel like a no-op.
        __lmline_hint show "${LMLINE_PS0}${pos}/${n}"
      else
        __lmline_hint clear
      fi
      ;;
  esac
  __LMLINE_LAST_APPLIED_LINE=$READLINE_LINE
  __LMLINE_SHOW_CANDIDATE_COUNT=0
  __lmline_copilot_accept "$flags"
  local record_status=0
  __lmline_record_suggestion "${__LMLINE_LAST_MODE:-unknown}" "${__LMLINE_LAST_ORIGINAL:-}" "$cmd" || record_status=$?
  if (( record_status != 0 )); then
    __lmline_history_notice "$record_status"
  fi
  return 0
}

__lmline_select_candidate() {
  local selected candidate_display i
  local -a selector_words selector_records
  if [[ -n "${LMLINE_SELECTOR:-}" && ${#__LMLINE_CANDIDATES[@]} -gt 1 ]]; then
    read -r -a selector_words <<<"$LMLINE_SELECTOR"
    if ((${#selector_words[@]})); then
      if ! command -v "${selector_words[0]}" >/dev/null 2>&1; then
        __lmline_hint show "${LMLINE_PS0}selector unavailable: ${selector_words[0]}; line unchanged"
        return 1
      fi
      for ((i = 0; i < ${#__LMLINE_CANDIDATES[@]}; i++)); do
        candidate_display=${__LMLINE_CANDIDATES[$i]}
        candidate_display=${candidate_display//\\/\\\\}
        candidate_display=${candidate_display//$'\t'/\\t}
        candidate_display=${candidate_display//$'\n'/\\n}
        if [[ ${__LMLINE_CANDIDATE_FLAGS[$i]:-} == original ]]; then
          candidate_display=$(__lmline_display_field "$candidate_display") || return 1
        fi
        selector_records+=("lmline-candidate:$((i + 1))"$'\t'"$candidate_display")
      done
      # Reject NUL before command substitution can drop it. Preserve every
      # trailing newline until we remove the one optional record terminator.
      if ! selected=$(
        printf '%s\n' "${selector_records[@]}" | "${selector_words[@]}" | {
          local row read_status=0
          IFS= LC_ALL=C TMOUT=0 read -r -d '' row || read_status=$?
          (( read_status == 1 )) && printf '%s.' "$row"
        }
        (( PIPESTATUS[1] == 0 && PIPESTATUS[2] == 0 ))
      ); then
        __lmline_hint show "${LMLINE_PS0}selector cancelled or failed; line unchanged"
        return 1
      fi
      selected=${selected%.}
      selected=${selected%$'\n'}
      if [[ -z "$selected" ]]; then
        __lmline_hint show "${LMLINE_PS0}selector returned no candidate; line unchanged"
        return 1
      fi
      if [[ "$selected" != *$'\n'* ]]; then
        for ((i = 0; i < ${#selector_records[@]}; i++)); do
          if [ "${selector_records[$i]}" = "$selected" ]; then
            __LMLINE_INDEX=$i
            return 0
          fi
        done
      fi
      __lmline_hint show "${LMLINE_PS0}selector returned an unknown candidate; line unchanged"
      return 1
    fi
    __lmline_hint show "${LMLINE_PS0}selector configuration is invalid; line unchanged"
    return 1
  fi
  __LMLINE_INDEX=0
}

__lmline_load_candidates() {
  local mode=$1 original=$2 point=$3 label=${4:-generating} engine_status
  engine_status=0
  __lmline_call_engine "$mode" "$original" "$point" "$label" >/dev/null || engine_status=$?
  if (( engine_status != 0 )); then
    return "$engine_status"
  fi
  __lmline_parse_candidates <<<"$__LMLINE_ENGINE_OUTPUT"
}

__lmline_complete_generation() {
  local count=${#__LMLINE_CANDIDATES[@]}
  if (( count == 0 )); then
    __lmline_hint final "${LMLINE_PS0}no candidate"
    return 0
  fi
  if ! __lmline_select_candidate; then
    # Anchor rewrites on the original, other modes just outside the list.
    __LMLINE_INDEX=$count
    if [[ $__LMLINE_LAST_MODE == rewrite ]]; then
      __LMLINE_INDEX=$((count - 1))
    fi
    return 0
  fi
  if [[ $__LMLINE_LAST_MODE == rewrite ]] && (( __LMLINE_INDEX == count - 1 )); then
    __lmline_hint final "${LMLINE_PS0}original line retained"
    return 0
  fi
  __LMLINE_SHOW_CANDIDATE_COUNT=1
  __lmline_apply_candidate "$__LMLINE_INDEX"
}

__lmline_generate_async_widget() {
  local original=$1 mode=$2 point=$3 async_file current_key spool_base
  local request_key caller_names_key settings_key frontend_key suggested_key project_key git_key
  if caller_names_key=$(__lmline_async_caller_names_key) &&
    settings_key=$(__lmline_async_settings_key) && [[ -n $settings_key ]] &&
    frontend_key=$(__lmline_async_frontend_key "$mode") && [[ -n $frontend_key ]] &&
    suggested_key=$(__lmline_suggested_commands_key) && [[ -n $suggested_key ]] &&
    project_key=$(__lmline_project_markers_key) && [[ -n $project_key ]] &&
    git_key=$(__lmline_git_context_key) && [[ -n $git_key ]] &&
    request_key=$(__lmline_request_key "$mode" "$original") && [[ -n $request_key ]]; then
    current_key="$request_key:$caller_names_key:$point:${__LMLINE_SETTINGS_CKSUM:-}:${LMLINE_CANDIDATE_COUNT-}:$settings_key:$frontend_key:$suggested_key:$project_key:$git_key"
  else
    current_key=
  fi

  if [[ -n "$current_key" && "$__LMLINE_ASYNC_KEY" == "$current_key" && $__LMLINE_ASYNC_PID -gt 0 ]]; then
    async_file=$__LMLINE_ASYNC_FILE
    if __lmline_async_running; then
      local async_elapsed=$(( $(date +%s) - __LMLINE_ASYNC_STARTED ))
      if __lmline_async_request_timed_out "$__LMLINE_ASYNC_STARTED" "$async_elapsed"; then
        __lmline_hint show "${LMLINE_PS0}[$mode] async generation timed out (${async_elapsed}s)"
        __lmline_async_cleanup
        return 0
      fi
      __lmline_hint show "${LMLINE_PS0}[$mode] still generating (${async_elapsed}s)..."
      return 0
    fi
    if [[ -s "$async_file" ]]; then
      __lmline_hint clear
      __lmline_read_engine_meta "$async_file.status.err"
      __lmline_parse_candidates <"$async_file"
      __lmline_complete_generation
      __lmline_async_cleanup
      return 0
    fi
    if [[ -f "$async_file.status.err" ]]; then
      __LMLINE_ENGINE_ERROR=$(__lmline_strip_progress_lines <"$async_file.status.err" | __lmline_display_error_line 200)
      __lmline_hint show "$(__lmline_engine_error_hint)"
    else
      __lmline_hint show "${LMLINE_PS0}async generation failed"
    fi
    __lmline_async_cleanup
    return 0
  fi

  __lmline_async_cleanup
  local dir
  spool_base=$(__lmline_tmp_root)
  [[ $spool_base == /* ]] || spool_base=$PWD/$spool_base
  dir=$(mktemp -d "$spool_base/lmline-async.XXXXXX") || dir=
  if [[ -n "$dir" ]] && ! command chmod 0700 "$dir"; then
    command rmdir -- "$dir" 2>/dev/null || true
    dir=
  fi
  if [[ -z "$dir" ]]; then
    __lmline_hint final "${LMLINE_PS0}async temp file failed"
    return 0
  fi
  async_file=$dir/result
  __LMLINE_ASYNC_DIR=$dir
  __lmline_async_start "$mode" "$original" "$point" "$async_file" "$current_key"
  __lmline_hint show "${LMLINE_PS0}[$mode] generating in background; press the same key to insert when ready"
}

# Scope file exports to the request, including its helpers and custom engine.
__lmline_widget_request() {
  __lmline_reload_settings_if_changed "$__LMLINE_CONFIG_DIR"
  local __lmline_setting
  while IFS= read -r __lmline_setting; do
    [[ $__lmline_setting =~ ^LMLINE_[A-Z0-9_]+$ && ${!__lmline_setting+x} ]] || continue
    local -x "$__lmline_setting=${!__lmline_setting}" || return 1
  done <<<"$__LMLINE_FILE_KEYS"
  "$@"
}

__lmline_generate_or_rewrite() {
  local mode=$1 original
  original=$READLINE_LINE
  if [[ "$mode" == rewrite && -z "${original//[[:space:]]/}" ]]; then
    __lmline_hint final "${LMLINE_PS0}no command to rewrite"
    return 0
  fi
  __lmline_load_runtime || return 0
  __lmline_begin_request "$mode" "$original"
  if [[ "${LMLINE_ASYNC:-0}" == 1 ]]; then
    __lmline_generate_async_widget "$original" "$mode" "$__LMLINE_ORIGINAL_POINT"
    return 0
  fi
  if ! __lmline_load_candidates "$mode" "$original" "$__LMLINE_ORIGINAL_POINT" "[$mode]"; then
    __lmline_hint final "$(__lmline_engine_error_hint)"
    return 0
  fi
  __lmline_complete_generation
}

__lmline_generate_widget() {
  __lmline_widget_request __lmline_generate_or_rewrite generate
}

__lmline_rewrite_widget() {
  __lmline_widget_request __lmline_generate_or_rewrite rewrite
}

__lmline_fix_widget() { __lmline_widget_request __lmline_fix_request; }

__lmline_fix_request() {
  local original=$READLINE_LINE tmp engine_output engine_status
  [[ -n "$original" ]] || {
    __lmline_hint final "${LMLINE_PS0}no command to fix"
    return 0
  }
  __lmline_load_runtime || return 0
  tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-fix.XXXXXX") || return 1
  __lmline_begin_request "fix" "$original"
  __LMLINE_ENGINE_OUTPUT=""
  engine_status=0
  __lmline_run_internal_job "fixing command" "$tmp/engine" __lmline_fix_run "$original" bash "$__LMLINE_ORIGINAL_POINT" "$LMLINE_ENGINE" "$LMLINE_CANDIDATE_COUNT" "$LMLINE_PS0" || engine_status=$?
  __lmline_read_engine_meta "$tmp/engine"
  engine_output=$(__lmline_strip_progress_lines <"$tmp/engine" 2>/dev/null || true)
  if (( engine_status == 3 )); then
    rm -rf "$tmp"
    __lmline_hint final "$(printf '%s' "$engine_output" | sed -n '1p')"
    return 0
  fi
  if (( engine_status != 0 )); then
    __LMLINE_ENGINE_STATUS=$engine_status
    __LMLINE_ENGINE_ERROR=$(printf '%s' "$engine_output" | __lmline_display_error_line 300)
    rm -rf "$tmp"
    __lmline_hint final "$(__lmline_engine_error_hint)"
    return 0
  fi
  __lmline_parse_candidates <<<"$engine_output"
  rm -rf "$tmp"
  __lmline_complete_generation
}

__lmline_cycle() {
  local n=${#__LMLINE_CANDIDATES[@]}
  (( n > 0 )) || return 0
  if [ "$PWD" != "$__LMLINE_CANDIDATE_PWD" ]; then
    __lmline_clear_candidates
    return 0
  fi
  if ! builtin test "$READLINE_LINE" = "$__LMLINE_LAST_ORIGINAL" &&
      ! builtin test "$READLINE_LINE" = "$__LMLINE_LAST_APPLIED_LINE"; then
    return 0
  fi
  __lmline_reload_settings_if_changed "$__LMLINE_CONFIG_DIR"
  __LMLINE_SHOW_CANDIDATE_COUNT=0
  # A dismissed selector can leave the index one past the last candidate.
  __LMLINE_INDEX=$(( __LMLINE_INDEX + $1 ))
  if (( __LMLINE_INDEX >= n )); then __LMLINE_INDEX=0
  elif (( __LMLINE_INDEX < 0 )); then __LMLINE_INDEX=$((n - 1))
  fi
  __lmline_apply_candidate "$__LMLINE_INDEX"
}

__lmline_next_widget() { __lmline_cycle 1; }
__lmline_prev_widget() { __lmline_cycle -1; }

__lmline_explain_widget() { __lmline_widget_request __lmline_explain_request; }

__lmline_explain_request() {
  local point
  __lmline_load_runtime || return 0
  __lmline_current_point_chars "$READLINE_LINE"
  point=$__LMLINE_POINT_CHARS
  __lmline_print_explanation "$LMLINE_ENGINE" bash "$READLINE_LINE" "$point" "$LMLINE_PS0" >&2 || return 0
}

__lmline_clip_widget() { __lmline_widget_request __lmline_clip_request; }

__lmline_clip_request() {
  __lmline_load_runtime || return 0
  __lmline_print_clip "$LMLINE_ENGINE" bash "" "$LMLINE_PS0" >&2 || return 0
}

# shellcheck source=lmline/completions/lmline.bash
source "$__LMLINE_DIR/completions/lmline.bash"

declare -gA __LMLINE_HISTORY_BOUND_KEYS
__LMLINE_HISTORY_MAP=
if [[ $LMLINE_BIND_KEYS == 1 ]] && __lmline_history_search_enabled; then
  __LMLINE_HISTORY_MAP=$(__lmline_history_search_map) || __LMLINE_HISTORY_MAP=
fi
__lmline_history_search_cleanup "$__LMLINE_HISTORY_MAP"
if [[ "${LMLINE_BIND_KEYS:-1}" == 1 ]]; then
  builtin bind -x "\"$LMLINE_KEY_GENERATE\": __lmline_generate_widget"
  builtin bind -x "\"$LMLINE_KEY_REWRITE\": __lmline_rewrite_widget"
  builtin bind -x "\"$LMLINE_KEY_NEXT\": __lmline_next_widget"
  builtin bind -x "\"$LMLINE_KEY_PREV\": __lmline_prev_widget"
  builtin bind -x "\"$LMLINE_KEY_EXPLAIN\": __lmline_explain_widget"
  builtin bind -x "\"$LMLINE_KEY_FIX\": __lmline_fix_widget"
  builtin bind -x "\"$LMLINE_KEY_CLIP\": __lmline_clip_widget"
  # History search stays unbound unless explicitly enabled, and never
  # steals another lmline key: a collision keeps the existing binding.
  if [[ -n $__LMLINE_HISTORY_MAP ]] && __lmline_history_search_key_ok; then
    builtin bind -x "\"${LMLINE_KEY_HISTORY_SEARCH}\": __lmline_history_search_widget" &&
      __LMLINE_HISTORY_BOUND_KEYS[$__LMLINE_HISTORY_MAP]=$LMLINE_KEY_HISTORY_SEARCH
  fi
fi
unset __LMLINE_HISTORY_MAP

__lmline_sync_prompt_hook

# Alias expansion is off here, so type alone would miss aliases.
if ! builtin alias lmline-bindings &>/dev/null && ! builtin type -t lmline-bindings &>/dev/null; then
  lmline-bindings() (
    # Keep unrelated shell bindings out of traces and here-string files.
    set +ax
    builtin shopt -u localvar_inherit 2>/dev/null || :
    local LC_ALL=C map other line key found=0
    # Bash 5.3 dropped the colon from bind -X, not from -p or -s.
    local pattern='^("([^"\\]|\\.)+"):? "(__lmline_(generate|rewrite|next|prev|explain|fix|clip|history_search)_widget)"$'
    builtin shopt -u nocasematch
    for map in emacs-standard vi-insert vi-command; do
      if ! builtin bind -m "$map" -X &>/dev/null; then
        builtin printf '%s\n' 'lmline-bindings: need bind -X; use Bash 4.3+ with Readline. Run lmline keys for configured shortcuts.' >&2
        return 1
      fi
      # Some versions retain shell entries after a macro or function remap.
      other=$(builtin bind -m "$map" -p && builtin bind -m "$map" -s) || return 1
      while IFS= builtin read -r line; do
        [[ $line =~ $pattern ]] || continue
        key=${BASH_REMATCH[1]}
        [[ $key != *[![:print:]]* && $'\n'$other != *$'\n'"$key: "* ]] || continue
        builtin printf '%s %s %s\n' "$map" "$key" "${BASH_REMATCH[3]}"
        found=1
      done < <(builtin bind -m "$map" -X)
    done
    (( found )) || builtin printf '%s\n' 'No lmline widget bindings found.'
  )
fi

if (( __LMLINE_INIT_RESTORE_ALIASES )); then
  \command builtin shopt -s expand_aliases || \command return 1
fi
\command builtin unset -v __LMLINE_INIT_RESTORE_ALIASES
