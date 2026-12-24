#!/usr/bin/env zsh

[[ -n "${ZSH_VERSION-}" ]] || return 0
[[ -o interactive ]] || return 0
setopt interactivecomments

typeset -g LMLINE_DIR=${0:A:h}
typeset -g LMLINE_CONFIG_DIR=${LMLINE_CONFIG_DIR:-$HOME/.config/lmline}
# zsh keeps the caller's TMPDIR; build a safe mktemp operand root instead.
# Absolute values stay as they are; relative ones get an explicit "./" prefix.
__lmline_zsh_tmp_root() {
  local root=${TMPDIR:-/tmp}
  [[ $root == /* ]] || root=./$root
  print -r -- "$root"
}

if ! command -v bash >/dev/null 2>&1; then
  print -ru2 -- 'lmline: zsh integration requires bash 4.2 or newer for the bridge.'
  return 0
fi

# Reload bookkeeping shared with the bash loader: which settings the last
# bridge load provided, so a later load can drop values the files no longer
# contain instead of leaving them stale. Baselines are captured before the
# first bridge load; per-key values live in double-underscore variables that
# config files cannot define.
(( ${+__LMLINE_ZSH_BASELINE_SET} )) || typeset -g __LMLINE_ZSH_BASELINE_SET=0
(( ${+__LMLINE_ZSH_BASELINE_KEYS} )) || typeset -g __LMLINE_ZSH_BASELINE_KEYS=
(( ${+__LMLINE_ZSH_BRIDGE_KEYS} )) || typeset -g __LMLINE_ZSH_BRIDGE_KEYS=
(( ${+__LMLINE_ZSH_BASH_BRIDGE_CHECKED} )) || typeset -g __LMLINE_ZSH_BASH_BRIDGE_CHECKED=0

__lmline_zsh_key_in_list() {
  [[ $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]
}

__lmline_zsh_capture_env_baseline() {
  [[ "$__LMLINE_ZSH_BASELINE_SET" == 1 ]] && return 0
  __LMLINE_ZSH_BASELINE_SET=1
  local k
  local -a baseline_names
  # KSH_ARRAYS changes this special-parameter expansion; preserve its old path.
  if [[ -o KSH_ARRAYS ]]; then
    baseline_names=( "${(@k)parameters}" )
  else
    baseline_names=( "${(@k)parameters[(I)LMLINE_*]}" )
  fi
  for k in "${baseline_names[@]}"; do
    [[ "$k" =~ "^LMLINE_[A-Z0-9_]+$" ]] || continue
    __LMLINE_ZSH_BASELINE_KEYS+="$k"$'\n'
    typeset -g "__LMLINE_ZSHBASE_$k=${(P)k}"
  done
}

# Avoid a subprocess for private cleanup without changing `rm` lookup or any
# zsh/files features the user already loaded.
__lmline_zsh_remove_temp_file() {
  # zsh/files can be loaded with only a subset of its builtin features.
  local features module_was_loaded=0
  if features=$(builtin zmodload -L -F zsh/files 2>/dev/null); then
    module_was_loaded=1
  else
    features=
  fi
  if [[ " $features " == *" b:rm "* ]]; then
    builtin rm -f "$1" 2>/dev/null || command rm -f "$1"
  elif builtin zmodload -F zsh/files b:rm 2>/dev/null; then
    builtin rm -f "$1" 2>/dev/null || command rm -f "$1"
    if (( module_was_loaded )); then
      builtin zmodload -F zsh/files -b:rm 2>/dev/null || true
    else
      builtin zmodload -u zsh/files 2>/dev/null || true
    fi
  else
    command rm -f "$1"
  fi
}

__lmline_zsh_load_all_config() {
  local export_file key value new_keys old_keys cur stamp ref base uk
  local system_features feature export_fd export_path export_script export_status status_key
  local status_seen=0 invalid_export=0
  local -a system_restore export_pairs
  local system_was_loaded=0 sysopen_available=1 anonymous_export=0
  local project_config_baseline_set=0 project_config_baseline_value=
  __lmline_zsh_capture_env_baseline
  # Avoid starting Bash when no config can add or remove values. Keep the
  # caller's post-load check so a setting created during startup is reloaded.
  if [[ "${__LMLINE_ZSH_SETTINGS_CKSUM:-}" == no-settings-file &&
        "${LMLINE_PROJECT_CONFIG:-0}" != 1 &&
        -z "${__LMLINE_ZSH_BRIDGE_KEYS-}" ]]; then
    __LMLINE_ZSH_CONFIG_PWD=$PWD
    __LMLINE_PROJECT_FILES_APPLIED=0
    __LMLINE_ZSH_PROJECT_CKSUM=$(__lmline_zsh_project_cksum 2>/dev/null) || __LMLINE_ZSH_PROJECT_CKSUM=
    return 0
  fi
  # Validate the bridge runtime only when config actually needs the Bash bridge.
  if [[ "$__LMLINE_ZSH_BASH_BRIDGE_CHECKED" != 1 ]]; then
    if ! command -v bash >/dev/null 2>&1 ||
        ! bash -c '(( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2) ))' 2>/dev/null; then
      print -ru2 -- 'lmline: zsh integration requires bash 4.2 or newer for the bridge.'
      return 1
    fi
    __LMLINE_ZSH_BASH_BRIDGE_CHECKED=1
  fi
  old_keys=$__LMLINE_ZSH_BRIDGE_KEYS
  if __lmline_zsh_key_in_list "$__LMLINE_ZSH_BASELINE_KEYS" LMLINE_PROJECT_CONFIG; then
    base=__LMLINE_ZSHBASE_LMLINE_PROJECT_CONFIG
    project_config_baseline_set=1
    project_config_baseline_value=${(P)base}
  fi
  # Keep the exclusively created file open and unlink it before exporting any
  # values: a writable TMPDIR must not let pathname replacement redirect I/O.
  if system_features=$(builtin zmodload -L -F zsh/system 2>/dev/null); then
    system_was_loaded=1
  else
    system_features=
  fi
  {
    for feature in sysopen sysseek; do
      [[ " $system_features " == *" b:$feature "* ]] && continue
      if builtin zmodload -F zsh/system "b:$feature" 2>/dev/null; then
        system_restore+=("-b:$feature")
      else
        sysopen_available=0
        break
      fi
    done
    if (( sysopen_available )); then
      export_path="$(__lmline_zsh_tmp_root)/lmline-zsh-config.$$"
      if builtin sysopen -r -w -o creat -o excl -m 600 -u export_fd "$export_path" 2>/dev/null; then
        export_file=$export_path
        anonymous_export=1
        __lmline_zsh_remove_temp_file "$export_file"
        [[ ! -e "$export_file" && ! -L "$export_file" ]] || return 1
      fi
    fi
    export_script='
      source "$1/config.bash"
      unset __LMLINE_PROJECT_FILES_APPLIED
      __lmline_forget_bridge_keys
      if [[ "${__LMLINE_ZSH_PROJECT_CONFIG_BASELINE_SET:-0}" == 1 ]]; then
        printf -v LMLINE_PROJECT_CONFIG "%s" "${__LMLINE_ZSH_PROJECT_CONFIG_BASELINE_VALUE-}"
        export LMLINE_PROJECT_CONFIG
      fi
      __lmline_load_all_config
      printf "%s\0%s\0" "__LMLINE_PROJECT_FILES_APPLIED" "${__LMLINE_PROJECT_FILES_APPLIED:-0}"
      printf "%s\0%s\0" "__LMLINE_ZSH_PROJECT_CKSUM" "${__LMLINE_PROJECT_CKSUM-}"
      while IFS= read -r key; do
        [[ "$key" =~ ^LMLINE_[A-Z0-9_]*$ ]] || continue
        printf "%s\0%s\0" "$key" "${!key}"
      done < <(compgen -e LMLINE_)
    '
    if (( anonymous_export )); then
      LMLINE_CONFIG_DIR="$LMLINE_CONFIG_DIR" \
        __LMLINE_ZSH_PREV_KEYS="$__LMLINE_ZSH_BRIDGE_KEYS" \
        __LMLINE_ZSH_PROJECT_CONFIG_BASELINE_SET="$project_config_baseline_set" \
        __LMLINE_ZSH_PROJECT_CONFIG_BASELINE_VALUE="$project_config_baseline_value" \
        bash -c "$export_script" _ "$LMLINE_DIR" >&$export_fd || return 1
      builtin sysseek -u $export_fd 0 || return 1
      export_status=0
    else
      # No pathname fallback: retain the caller's coprocess, and report Bash's
      # status separately from its output. This key cannot be an exported key.
      status_key="__lmline_zsh_export_status_$$"
      exec {export_fd}< <(
        local child_status=0
        LMLINE_CONFIG_DIR="$LMLINE_CONFIG_DIR" \
          __LMLINE_ZSH_PREV_KEYS="$__LMLINE_ZSH_BRIDGE_KEYS" \
          __LMLINE_ZSH_PROJECT_CONFIG_BASELINE_SET="$project_config_baseline_set" \
          __LMLINE_ZSH_PROJECT_CONFIG_BASELINE_VALUE="$project_config_baseline_value" \
          bash -c "$export_script" _ "$LMLINE_DIR" || child_status=$?
        printf '%s\0%s\0' "$status_key" "$child_status"
      ) || return 1
    fi
    # Drain the pipe before importing anything: even a child that emits valid
    # pairs and then fails (or exits without a status record) is failure-atomic.
    while IFS= read -r -d "" -u $export_fd key; do
      IFS= read -r -d "" -u $export_fd value || return 1
      if (( status_seen )); then
        invalid_export=1
      elif (( ! anonymous_export )) && [[ "$key" == "$status_key" ]]; then
        status_seen=1
        export_status=$value
      else
        export_pairs+=("$key" "$value")
      fi
    done
    (( anonymous_export || status_seen )) &&
      [[ -z "$key" && "$export_status" == 0 && "$invalid_export" == 0 ]] || return 1
    new_keys=
    for key value in "${export_pairs[@]}"; do
      typeset -gx "$key=$value"
      new_keys+="$key"$'\n'
      typeset -g "__LMLINE_ZSHSTAMP_$key=${(P)key}"
    done
  } always {
    [[ -z "$export_fd" ]] || exec {export_fd}>&-
    [[ -z "$export_file" ]] || __lmline_zsh_remove_temp_file "$export_file"
    if (( ${#system_restore} )); then
      if (( system_was_loaded )); then
        builtin zmodload -F zsh/system "${system_restore[@]}" 2>/dev/null || true
      else
        builtin zmodload -u zsh/system 2>/dev/null || true
      fi
    fi
  }
  # Drop values the files no longer define: restore the pre-bridge
  # environment value (or unset), but only while the shell still holds the
  # value the bridge provided, so intentional user changes are never cleared.
  for uk in ${(f)old_keys}; do
    [[ -n "$uk" ]] || continue
    __lmline_zsh_key_in_list "$new_keys" "$uk" && continue
    ref=__LMLINE_ZSHSTAMP_$uk
    if (( ${+parameters[$uk]} )); then cur=${(P)uk}; else cur=$'\001UNSET\001'; fi
    stamp=${(P)ref}
    if [[ "$cur" == "$stamp" ]]; then
      if __lmline_zsh_key_in_list "$__LMLINE_ZSH_BASELINE_KEYS" "$uk"; then
        base=__LMLINE_ZSHBASE_$uk
        typeset -gx "$uk=${(P)base}"
      else
        unset "$uk"
      fi
    fi
    unset "__LMLINE_ZSHSTAMP_$uk"
  done
  __LMLINE_ZSH_BRIDGE_KEYS=$new_keys
  __LMLINE_ZSH_CONFIG_PWD=$PWD
}

typeset -g __LMLINE_ZSH_SETTINGS_CKSUM=
typeset -g __LMLINE_ZSH_PROJECT_CKSUM=
typeset -g __LMLINE_PROJECT_FILES_APPLIED=0

# Hash the project files the last bridge load actually applied. The recorded
# gate comes first so project files are never discovered when they were not
# applied, including when a project file turned consent off after loading.
__lmline_zsh_project_cksum() {
  if [[ "${__LMLINE_PROJECT_FILES_APPLIED:-0}" != 1 ]]; then
    print -r -- no-project-config
    return 0
  fi
  local root= file
  local -a files
  files=()
  if (( $+commands[git] )); then
    root=$(command git rev-parse --show-toplevel 2>/dev/null) || root=
  fi
  [[ -n "$root" && -f "$root/.lmline.bash" ]] && files+=("$root/.lmline.bash")
  [[ -f "$PWD/.lmline.bash" ]] && files+=("$PWD/.lmline.bash")
  if (( ${#files} == 0 )); then
    print -r -- no-project-file
    return 0
  fi
  {
    for file in "${files[@]}"; do
      printf '%s\n' "$file"
      command cat -- "$file"
    done
  } | cksum
}

# Keep the opt-in prompt hook synchronized with reloaded interactive settings.
__lmline_zsh_sync_async_notify_hook() {
  typeset -ga precmd_functions
  if [[ "${LMLINE_ASYNC_NOTIFY:-0}" == 1 ]]; then
    if (( ${precmd_functions[(Ie)__lmline_zsh_async_prompt_check]} == 0 )); then
      precmd_functions+=(__lmline_zsh_async_prompt_check)
    fi
  else
    precmd_functions=(${precmd_functions:#__lmline_zsh_async_prompt_check})
  fi
  return 0
}

# Mirrors __lmline_reload_settings_if_changed for the zsh environment: re-exports
# settings.bash and applicable project file values when their content changed,
# so edits apply to the next widget invocation without restarting the shell.
# Content identity (not second-precision mtimes) catches same-second replacements.
__lmline_zsh_reload_settings_if_changed() {
  local file=$LMLINE_CONFIG_DIR/settings.bash sum project_sum
  if [[ -f "$file" ]]; then
    sum=$(cksum <"$file" 2>/dev/null) || sum=
    if [[ -z "$sum" ]]; then
      # Without a content identity, reload safely and invalidate the old sum
      # so checksum recovery cannot trust it for the content loaded meanwhile.
      __lmline_zsh_load_all_config
      __LMLINE_ZSH_SETTINGS_CKSUM=
      __lmline_zsh_sync_async_notify_hook
      return 0
    fi
  else
    # A deleted file is also a change: reload so file-owned values are dropped.
    sum="no-settings-file"
  fi
  project_sum=$(__lmline_zsh_project_cksum 2>/dev/null) || project_sum=
  if [[ "$sum" == "$__LMLINE_ZSH_SETTINGS_CKSUM" &&
        ( -z "$project_sum" || "$project_sum" == "${__LMLINE_ZSH_PROJECT_CKSUM-}" ) &&
        "$PWD" == "${__LMLINE_ZSH_CONFIG_PWD-}" ]]; then
    __lmline_zsh_sync_async_notify_hook
    return 0
  fi
  __LMLINE_ZSH_SETTINGS_CKSUM=$sum
  __LMLINE_ZSH_PROJECT_CKSUM=$project_sum
  __lmline_zsh_load_all_config
  __lmline_zsh_sync_async_notify_hook
  return 0
}

# Prime before loading; the post-load check still catches startup changes.
if [[ -f "$LMLINE_CONFIG_DIR/settings.bash" ]]; then
  __LMLINE_ZSH_SETTINGS_CKSUM=$(cksum <"$LMLINE_CONFIG_DIR/settings.bash" 2>/dev/null) || __LMLINE_ZSH_SETTINGS_CKSUM=
else
  __LMLINE_ZSH_SETTINGS_CKSUM=no-settings-file
fi
__LMLINE_ZSH_PROJECT_CKSUM=$(__lmline_zsh_project_cksum 2>/dev/null) || __LMLINE_ZSH_PROJECT_CKSUM=
__lmline_zsh_load_all_config
__lmline_zsh_reload_settings_if_changed

typeset -g LMLINE_ENGINE=${LMLINE_ENGINE:-$LMLINE_DIR/engine}
typeset -g LMLINE_HISTORY_DIR=${LMLINE_HISTORY_DIR:-$LMLINE_CONFIG_DIR/history}
typeset -g LMLINE_STATUS_MODE=${LMLINE_STATUS_MODE:-inline}
typeset -g LMLINE_SPINNER=${LMLINE_SPINNER:-1}
typeset -g LMLINE_SPINNER_INTERVAL=${LMLINE_SPINNER_INTERVAL:-0.2}
typeset -g LMLINE_KEY_GENERATE=${LMLINE_KEY_GENERATE:-'^X^G'}
typeset -g LMLINE_KEY_REWRITE=${LMLINE_KEY_REWRITE:-'^X^R'}
typeset -g LMLINE_KEY_NEXT=${LMLINE_KEY_NEXT:-'^X^N'}
typeset -g LMLINE_KEY_PREV=${LMLINE_KEY_PREV:-'^X^P'}
typeset -g LMLINE_KEY_EXPLAIN=${LMLINE_KEY_EXPLAIN:-'^X^E'}
typeset -g LMLINE_KEY_FIX=${LMLINE_KEY_FIX:-'^X^F'}
typeset -g LMLINE_KEY_CLIP=${LMLINE_KEY_CLIP:-'^X^V'}
typeset -g LMLINE_HISTORY_SEARCH=${LMLINE_HISTORY_SEARCH:-0}
typeset -g LMLINE_KEY_HISTORY_SEARCH=${LMLINE_KEY_HISTORY_SEARCH:-'^X^H'}
typeset -g LMLINE_HISTORY_SEARCH_ENTRIES=${LMLINE_HISTORY_SEARCH_ENTRIES:-50}
typeset -g LMLINE_HISTORY_SEARCH_BYTES=${LMLINE_HISTORY_SEARCH_BYTES:-12000}
typeset -g LMLINE_KEY_PREVIEW_WORD=${LMLINE_KEY_PREVIEW_WORD:-'^X^W'}
typeset -g LMLINE_FIX_TIMEOUT=${LMLINE_FIX_TIMEOUT:-12}
typeset -g LMLINE_FIX_MAX_OUTPUT=${LMLINE_FIX_MAX_OUTPUT:-12000}
typeset -g LMLINE_FIX_ALLOW_MEDIUM=${LMLINE_FIX_ALLOW_MEDIUM:-0}
typeset -g LMLINE_ASYNC=${LMLINE_ASYNC:-0}
typeset -g LMLINE_ZSH_PREVIEW=${LMLINE_ZSH_PREVIEW:-0}
typeset -g LMLINE_CANDIDATE_COUNT=${LMLINE_CANDIDATE_COUNT:-3}
typeset -g LMLINE_REWRITE_BACKEND=${LMLINE_REWRITE_BACKEND:-engine}
typeset -g LMLINE_GENERATE_BACKEND=${LMLINE_GENERATE_BACKEND:-engine}
typeset -g LMLINE_FIX_BACKEND=${LMLINE_FIX_BACKEND:-engine}
typeset -g LMLINE_FIX_CONTEXT_SOURCE=${LMLINE_FIX_CONTEXT_SOURCE:-rerun}
typeset -g LMLINE_PS0=${LMLINE_PS0:-'🍋‍🟩 '}

typeset -ga __LMLINE_ZSH_CANDIDATES
typeset -ga __LMLINE_ZSH_RISKS
typeset -ga __LMLINE_ZSH_REASONS
typeset -ga __LMLINE_ZSH_FLAGS
typeset -gi __LMLINE_ZSH_INDEX=1
typeset -g __LMLINE_ZSH_LAST_ORIGINAL=
typeset -g __LMLINE_ZSH_LAST_MODE=
typeset -g __LMLINE_ZSH_LAST_SUGGESTION_ID=
(( ${+__LMLINE_ZSH_ASYNC_KEY} )) || typeset -g __LMLINE_ZSH_ASYNC_KEY=
(( ${+__LMLINE_ZSH_ASYNC_FILE} )) || typeset -g __LMLINE_ZSH_ASYNC_FILE=
(( ${+__LMLINE_ZSH_ASYNC_DIR} )) || typeset -g __LMLINE_ZSH_ASYNC_DIR=
(( ${+__LMLINE_ZSH_ASYNC_PID} )) || typeset -gi __LMLINE_ZSH_ASYNC_PID=0
(( ${+__LMLINE_ZSH_ASYNC_STARTED} )) || typeset -gi __LMLINE_ZSH_ASYNC_STARTED=0
(( ${+__LMLINE_ZSH_ASYNC_NOTIFIED} )) || typeset -gi __LMLINE_ZSH_ASYNC_NOTIFIED=0
typeset -gi __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
typeset -g __LMLINE_ZSH_STATUS_LINE=

__lmline_zsh_async_cleanup() {
  [[ -n "${__LMLINE_ZSH_ASYNC_FILE:-}" ]] || return 0
  if (( __LMLINE_ZSH_ASYNC_PID > 0 )); then
    if kill -0 "$__LMLINE_ZSH_ASYNC_PID" 2>/dev/null; then
      kill -TERM "$__LMLINE_ZSH_ASYNC_PID" 2>/dev/null || true
    fi
    wait "$__LMLINE_ZSH_ASYNC_PID" 2>/dev/null || true
  fi
  rm -f "$__LMLINE_ZSH_ASYNC_FILE" "$__LMLINE_ZSH_ASYNC_FILE.status" "$__LMLINE_ZSH_ASYNC_FILE.status.err" "$__LMLINE_ZSH_ASYNC_FILE.tmp."*(N) "$__LMLINE_ZSH_ASYNC_FILE.frame."*(N) "$__LMLINE_ZSH_ASYNC_FILE.key"*(N)
  if [[ -n "${__LMLINE_ZSH_ASYNC_DIR:-}" ]]; then
    command rm -rf -- "$__LMLINE_ZSH_ASYNC_DIR"
    __LMLINE_ZSH_ASYNC_DIR=
  fi
  __LMLINE_ZSH_ASYNC_FILE=
  __LMLINE_ZSH_ASYNC_PID=0
  __LMLINE_ZSH_ASYNC_KEY=
}

# A completed request may still own its spool when the shell exits.
typeset -ga zshexit_functions
if [[ -z ${zshexit_functions[(re)__lmline_zsh_async_cleanup]} ]]; then
  zshexit_functions+=(__lmline_zsh_async_cleanup)
fi

__lmline_zsh_hint() {
  case "$LMLINE_STATUS_MODE" in
    log|debug) print -ru2 -- "$1" ;;
    silent|none) ;;
    *)
      if zle -M -- "$1" 2>/dev/null; then
        return 0
      fi
      print -nru2 -- $'\r\e[K'"$1"
      ;;
  esac
}

__lmline_zsh_clear_hint() {
  case "$LMLINE_STATUS_MODE" in
    log|debug|silent|none) ;;
    *)
      if zle -M -- "" 2>/dev/null; then
        return 0
      fi
      print -nru2 -- $'\r\e[K'
      ;;
  esac
}

__lmline_zsh_history_notice() {
  local notice_status=${1:-1}
  if (( notice_status == 1 )); then
    __lmline_zsh_hint "${LMLINE_PS0}suggestion not saved: history lock timed out"
  elif (( notice_status == 3 )); then
    __lmline_zsh_hint "${LMLINE_PS0}suggestion not saved: history log has an unterminated final record"
  else
    __lmline_zsh_hint "${LMLINE_PS0}suggestion not saved: history recording failed"
  fi
}

__lmline_zsh_spinner_enabled() {
  [[ "$LMLINE_SPINNER" == 1 && -t 2 ]] || return 1
  case "$LMLINE_STATUS_MODE" in
    inline|transient) return 0 ;;
    *) return 1 ;;
  esac
}

__lmline_zsh_progress_label() {
  local file=$1 fallback=$2 label
  if [[ -f "$file" ]]; then
    label=$(awk '/^lmline-progress: / { sub(/^lmline-progress: /, ""); last=$0 } END { print last }' "$file" 2>/dev/null)
  fi
  print -nr -- "${label:-$fallback}"
}

# The engine emits one preformatted "lmline-status:" line; display it verbatim.
__lmline_zsh_read_meta() {
  local file=$1
  __LMLINE_ZSH_STATUS_LINE=
  [[ -f "$file" ]] || return 0
  __LMLINE_ZSH_STATUS_LINE=$(awk '/^lmline-status: / { sub(/^lmline-status: /, ""); last=$0 } END { print last }' "$file" 2>/dev/null)
}

__lmline_zsh_strip_progress_lines() {
  sed '/^lmline-progress: /d; /^lmline-meta: /d; /^lmline-status: /d; /^lmline-search: /d; /^lmline-citation: /d'
}

# The Darwin combined AWK path fails the bridge byte-parity test, so retain the
# original status-extraction and sed-filtering path there.
__lmline_zsh_process_bridge_output() {
  local file=$1 status_file=$2
  __LMLINE_ZSH_STATUS_LINE=
  __LMLINE_ZSH_BRIDGE_OUTPUT=
  [[ -f "$file" ]] || return 0
  if [[ "$OSTYPE" == darwin* ]]; then
    __lmline_zsh_read_meta "$file"
    __LMLINE_ZSH_BRIDGE_OUTPUT=$(__lmline_zsh_strip_progress_lines <"$file" 2>/dev/null)
    return 0
  fi
  __LMLINE_ZSH_BRIDGE_OUTPUT=$(LMLINE_ZSH_STATUS_FILE="$status_file" awk '
    /^lmline-status: / { sub(/^lmline-status: /, ""); last=$0; next }
    /^lmline-progress: / || /^lmline-meta: / || /^lmline-search: / || /^lmline-citation: / { next }
    { print }
    END { printf "%s", last > ENVIRON["LMLINE_ZSH_STATUS_FILE"] }
  ' "$file" 2>/dev/null)
  IFS= read -r __LMLINE_ZSH_STATUS_LINE <"$status_file" || :
}

__lmline_zsh_meta_status() {
  print -nr -- "$__LMLINE_ZSH_STATUS_LINE"
}

# Decodes single-physical-line multi-line framing (see policy.bash): `\\`
# becomes `\`, `\n` becomes a real newline. Fails closed on malformed framing
# or a literal newline/carriage return. No eval, no execution.
__lmline_zsh_decode_candidate() {
  emulate -L zsh
  setopt localoptions nomultibyte
  local LC_ALL=C
  # Validate the full field before printf %b; only `\\` and `\n` escapes
  # are part of this protocol.
  local enc=$1 escape_pattern='^([^\\]|\\\\|\\n)*$'
  # `[[ =~ ]]` sets these special values; keep a decode from changing its caller.
  local MATCH MBEGIN MEND
  local -a match mbegin mend
  [[ $enc != *$'\n'* && $enc != *$'\r'* ]] || return 1
  [[ $enc =~ $escape_pattern ]] || return 1
  builtin printf -v REPLY '%b' "$enc"
}

__lmline_zsh_clear_candidates() {
  unset __LMLINE_ZSH_PREVIEW_OWNS_CANDIDATES
  __LMLINE_ZSH_CANDIDATES=()
  __LMLINE_ZSH_RISKS=()
  __LMLINE_ZSH_REASONS=()
  __LMLINE_ZSH_FLAGS=()
  __LMLINE_ZSH_INDEX=1
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
  unset __LMLINE_ZSH_PREVIEW_OFFSET
}

# Never cycle a previous result under a new recording mode, even while pending.
__lmline_zsh_begin_request() {
  __lmline_zsh_clear_candidates
  __LMLINE_ZSH_LAST_MODE=$1
  __LMLINE_ZSH_LAST_ORIGINAL=$2
}

# Parses "lmline-candidate:" protocol lines into the candidate arrays. The
# engine owns validation and risk classification. Multi-line candidates arrive
# as one physical line with backslash-escaped newlines and a `multiline` flag;
# they are decoded here to their inert multi-line form (inserted, never executed).
__lmline_zsh_set_candidates() {
  local output=$1 payload risk reason flags candidate rest decoded
  # Zsh needs byte matching as well as the C locale; restore options on return.
  setopt localoptions nomultibyte
  local LC_ALL=C
  __lmline_zsh_clear_candidates
  for payload in "${(@f)output}"; do
    [[ "$payload" == 'lmline-candidate: '* ]] || continue
    payload=${payload#lmline-candidate: }
    # The protocol requires risk, reason, flags, and candidate fields. Without
    # this guard a short line would be parsed with the reason as its candidate.
    [[ "$payload" == *$'\t'*$'\t'*$'\t'* ]] || continue
    risk=${payload%%$'\t'*}; rest=${payload#*$'\t'}
    reason=${rest%%$'\t'*}; rest=${rest#*$'\t'}
    flags=${rest%%$'\t'*}; candidate=${rest#*$'\t'}
    [[ -n "$candidate" ]] || continue
    [[ -n "$flags" ]] || flags='-'
    if [[ ",$flags," == *,multiline,* ]]; then
      __lmline_zsh_decode_candidate "$candidate" || continue
      candidate=$REPLY
      [[ -n "$candidate" ]] || continue
    fi
    [[ "$candidate" != *$'\r'* ]] || continue
    # C1 is C2 80..9F in UTF-8; bare continuation bytes are not controls.
    [[ "$candidate" != *$'\302'[$'\200'-$'\237']* ]] || continue
    # Unicode Bidi_Control: U+061C, U+200E/U+200F, U+202A-U+202E, U+2066-U+2069.
    [[ "$candidate" != *$'\330\234'* ]] || continue
    [[ "$candidate" != *$'\342\200'[$'\216'-$'\217'$'\252'-$'\256']* ]] || continue
    [[ "$candidate" != *$'\342\201'[$'\246'-$'\251']* ]] || continue
    [[ "$candidate" != *[$'\001'-$'\010'$'\013'$'\014'$'\016'-$'\037'$'\177']* ]] || continue
    case "$risk" in
      high|medium|low) ;;
      *) risk=high; reason='unknown risk annotation' ;;
    esac
    (( ${__LMLINE_ZSH_CANDIDATES[(Ie)$candidate]} )) && continue
    __LMLINE_ZSH_CANDIDATES+=("$candidate")
    __LMLINE_ZSH_RISKS+=("$risk")
    __LMLINE_ZSH_REASONS+=("$reason")
    __LMLINE_ZSH_FLAGS+=("${flags:--}")
  done
}

__lmline_zsh_wait_with_spinner() {
  local pid=$1 label=$2 progress_file=${3:-} frame_index=1 tick=0 elapsed=0 interval=${LMLINE_SPINNER_INTERVAL:-0.2} current_label wait_status=0
  local progress_fd= guard_fd= line partial= last_label=
  local -a frames=('.  ' '.. ' '...')
  if ! __lmline_zsh_spinner_enabled; then
    wait "$pid" || wait_status=$?
    return "$wait_status"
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
        [[ "$line" == 'lmline-progress: '* ]] && last_label=${line#lmline-progress: }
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
        [[ "$partial" == 'lmline-progress: '* ]] && current_label=${partial#lmline-progress: }
        current_label=${current_label:-$label}
      fi
    fi
    if [[ -z "$progress_fd" ]]; then
      current_label=$(__lmline_zsh_progress_label "$progress_file" "$label")
    fi
    __lmline_zsh_hint "${LMLINE_PS0}${current_label}${frames[$frame_index]} ${elapsed}s"
    sleep "$interval"
    frame_index=$(( (frame_index % ${#frames[@]}) + 1 ))
    tick=$((tick + 1))
    (( tick % 5 == 0 )) && elapsed=$((elapsed + 1))
  done
  [[ -n "$progress_fd" ]] && exec {progress_fd}<&- {guard_fd}<&-
  wait "$pid" || wait_status=$?
  return "$wait_status"
}

__lmline_zsh_engine_hint() {
  local output=$1
  output=$(LMLINE_CONFIG_DIR=$LMLINE_CONFIG_DIR bash -c '
    source "$1/context.bash"
    source "$1/actions.bash"
    __lmline_engine_error_message "$2" "$3"
  ' _ "$LMLINE_DIR" "$LMLINE_PS0" "${output[1,200]}")
  print -nr -- "${output%$'\n'}"
}

__lmline_zsh_mode() {
  print -r -- generate
}

__lmline_zsh_run_bridge() {
  local label=$1 action=$2 mode=$3 line=$4 point=$5 tmp output_file pid had_monitor=0
  tmp=$(mktemp -d "$(__lmline_zsh_tmp_root)/lmline-zsh.XXXXXX") || return 1
  command chmod 0700 "$tmp" || { command rmdir -- "$tmp"; return 1; }
  output_file=$tmp/output
  if [[ -o monitor ]]; then
    had_monitor=1
    unsetopt monitor
  fi
  # Precompute the supervisor scrub list here: NUL-delimited reads suspend a
  # background job when MONITOR is enabled, so the background subshell only
  # splits the precomputed names.
  __lmline_zsh_precompute_bridge_scrub || { (( had_monitor == 1 )) && setopt monitor; rm -rf "$tmp"; return 1; }
  { __lmline_zsh_bridge "$action" "$mode" "$line" "$point" >"$output_file" 2>&1 & pid=$!; } 2>/dev/null
  unset __LMLINE_ZSH_BRIDGE_SCRUB_NAMES 2>/dev/null || true
  __LMLINE_ZSH_BRIDGE_STATUS=0
  __lmline_zsh_wait_with_spinner "$pid" "$label" "$output_file" || __LMLINE_ZSH_BRIDGE_STATUS=$?
  __lmline_zsh_clear_hint
  __lmline_zsh_process_bridge_output "$output_file" "$tmp/status"
  (( had_monitor == 1 )) && setopt monitor
  rm -rf "$tmp"
  return "$__LMLINE_ZSH_BRIDGE_STATUS"
}

unset __LMLINE_ZSH_BRIDGE_SCRUB_NAMES 2>/dev/null || true
__lmline_zsh_precompute_bridge_scrub() {
  setopt localoptions pipefail noxtrace noallexport
  local +x __lmline_pre_record __lmline_pre_name __lmline_pre_status
  local -a __lmline_pre_names=()
  while builtin true; do
    IFS= builtin read -r -d '' __lmline_pre_record || return 1
    if [[ -z "$__lmline_pre_record" ]]; then
      IFS= builtin read -r -d '' __lmline_pre_status && [[ "$__lmline_pre_status" == 0 ]] || return 1
      break
    fi
    [[ "$__lmline_pre_record" == *=* ]] || return 1
    __lmline_pre_name=${__lmline_pre_record%%=*}
    [[ -n "$__lmline_pre_name" ]] || return 1
    if [[ "$__lmline_pre_name" == BASH_FUNC_*%% || "${__lmline_pre_record#*=}" == '() {'* ]]; then
      __lmline_pre_names+=("$__lmline_pre_name")
    fi
  done < <(/usr/bin/env -0; builtin printf '\0%s\0' "$?")
  typeset -ga __LMLINE_ZSH_BRIDGE_SCRUB_NAMES
  __LMLINE_ZSH_BRIDGE_SCRUB_NAMES=("${__lmline_pre_names[@]}")
}
# Ordinary aliases can name commands. Global/suffix aliases use separate
# tables; never read values from any of them. Filter before line framing.
# Ordinary aliases expand only when the editing shell enables them, so gate
# the names-only transport on the aliases option; the validator trusts it.
__lmline_zsh_alias_names() {
  [[ -o aliases ]] || return 0
  local name
  for name in ${(ok)aliases}; do
    [[ "$name" =~ '^[A-Za-z0-9_.:+@-]+$' ]] || continue
    builtin print -r -- "$name"
  done
  return 0
}

__lmline_zsh_bridge() {
  setopt localoptions noxtrace noallexport
  local action=$1 mode=${2-} line=${3-} point=${4-0} async_file=${5-} key declaration caller_functions caller_aliases
  local identity_frame=${6-}
  local -a bridge_command identity_command
  identity_command=("${@:7}")
  # Only the background async invocation may replace its Zsh subshell.
  bridge_command=(command)
  [[ -z "$async_file" ]] || bridge_command=(exec)
  local -a bridge_env bridge_env_unset bridge_env_set
  local +x __lmline_bridge_record __lmline_bridge_name __lmline_bridge_status
  local -a __lmline_bridge_scrub=()
  local __lmline_bridge_pre
  # The bridge runs in Bash, but zsh session settings are often globals that
  # were never exported. Pass those values for this invocation without
  # exporting them permanently or carrying function-local bookkeeping into
  # the child.
  for key in ${(k)parameters}; do
    [[ "$key" =~ "^LMLINE_[A-Z0-9_]+$" ]] || continue
    bridge_env_unset+=(-u "$key")
    case "$key" in LMLINE_SHELL_FUNCTIONS|LMLINE_EXPORTED_FUNCTIONS|LMLINE_SHELL_ALIASES) continue;; esac
    [[ "${parameters[$key]}" == scalar || "${parameters[$key]}" == scalar-export ]] || continue
    declaration=$(typeset -p "$key" 2>/dev/null) || continue
    [[ "$declaration" == "typeset -g "* || "$declaration" == "export "* ]] || continue
    bridge_env_set+=("$key=${(P)key}")
  done
  # Bash function transport survives `bash -p` as plain BASH_FUNC_* records
  # for later children (mktemp, engine). Strip those names here so the
  # supervisor and its descendants never see a body. Only names enter env's
  # argv; raw records stay in unexported locals with tracing disabled. The
  # empty record and status trailer distinguish success from a partial read.
  # Background launches precompute this list in the parent (see async_start
  # and run_bridge): NUL-delimited reads suspend a background job when parent
  # MONITOR is enabled, so the background subshell only iterates the
  # precomputed array without touching NULs or the terminal.
  if (( ${+__LMLINE_ZSH_BRIDGE_SCRUB_NAMES} )); then
    for __lmline_bridge_pre in "${__LMLINE_ZSH_BRIDGE_SCRUB_NAMES[@]}"; do
      [[ -n "$__lmline_bridge_pre" ]] || continue
      __lmline_bridge_scrub+=(-u "$__lmline_bridge_pre")
    done
  else
    while builtin true; do
      IFS= builtin read -r -d '' __lmline_bridge_record || return 1
      if [[ -z "$__lmline_bridge_record" ]]; then
        IFS= builtin read -r -d '' __lmline_bridge_status && [[ "$__lmline_bridge_status" == 0 ]] || return 1
        break
      fi
      [[ "$__lmline_bridge_record" == *=* ]] || return 1
      __lmline_bridge_name=${__lmline_bridge_record%%=*}
      [[ -n "$__lmline_bridge_name" ]] || return 1
      if [[ "$__lmline_bridge_name" == BASH_FUNC_*%% || "${__lmline_bridge_record#*=}" == '() {'* ]]; then
        __lmline_bridge_scrub+=(-u "$__lmline_bridge_name")
      fi
    done < <(/usr/bin/env -0; builtin printf '\0%s\0' "$?")
  fi
  # The parent zsh has already loaded the current config hierarchy. Seed the
  # child's reload identity so it does not re-apply settings files over a
  # session value that the user changed after that load.
  bridge_env=("${bridge_env_unset[@]}" "${bridge_env_set[@]}" "__LMLINE_SETTINGS_CKSUM=$__LMLINE_ZSH_SETTINGS_CKSUM" "__LMLINE_PROJECT_CKSUM=${__LMLINE_ZSH_PROJECT_CKSUM-}" "__LMLINE_PROJECT_FILES_APPLIED=${__LMLINE_PROJECT_FILES_APPLIED-0}" "__LMLINE_CONFIG_PWD=${__LMLINE_ZSH_CONFIG_PWD-}")
  # Carry keys only. Snapshot and unset the transports before any Bash child
  # of the bridge (including the async identity worker or the Copilot client).
  caller_functions=$(print -l -- ${(ok)functions} 2>/dev/null) || caller_functions=
  caller_aliases=$(__lmline_zsh_alias_names) || return 1
  bridge_env+=("LMLINE_SHELL_FUNCTIONS=${caller_functions}" "LMLINE_SHELL_ALIASES=${caller_aliases}" "__LMLINE_ZSH_VERSION=${ZSH_VERSION}")
  "${bridge_command[@]}" env "${__lmline_bridge_scrub[@]}" "${bridge_env[@]}" bash -p -c '
    source "$LMLINE_DIR/validation-boundary.bash" || exit 1
    LMLINE_EXPORTED_FUNCTIONS=
    __lmline_snapshot_entry_namespace || exit 1
    __lmline_bridge_main() {
      set -u
      set -o pipefail
      source "$LMLINE_DIR/context.bash"
      source "$LMLINE_DIR/policy.bash"
      source "$LMLINE_DIR/actions.bash"
      case "$1" in
        generate)
          mode=$2
          line=$3
          point=$4
          tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-zsh.XXXXXX") || exit 1
          command chmod 0700 "$tmp" || { command rmdir -- "$tmp"; exit 1; }
          trap "rm -rf \"$tmp\"" EXIT
          engine_file="$tmp/engine"
          status=0
          if { [[ "$mode" == rewrite && "${LMLINE_REWRITE_BACKEND:-engine}" == copilot ]] ||
               [[ "$mode" == generate && "${LMLINE_GENERATE_BACKEND:-engine}" == copilot ]]; }; then
            __lmline_copilot_candidates "$line" "$point" zsh "$mode" >"$engine_file" || status=$?
          else
            printf "%s" "$line" >"$tmp/line"
            __lmline_context_file "$tmp/context" "$line" "$mode"
            LMLINE_SHELL_ALIASES="$__LMLINE_CALLER_ALIASES" LMLINE_SHELL_FUNCTIONS="$__LMLINE_CALLER_FUNCTIONS" LMLINE_EXPORTED_FUNCTIONS="$__LMLINE_EXPORTED_FUNCTIONS" "$LMLINE_ENGINE" --mode "$mode" --shell zsh --cwd "$PWD" --point "$point" --line-file "$tmp/line" --context-file "$tmp/context" --n "$LMLINE_CANDIDATE_COUNT" >"$engine_file" || status=$?
          fi
          grep "^lmline-candidate: " "$engine_file" || true
          if [[ "$status" == 0 && "$mode" == rewrite ]]; then
            printf "lmline-candidate: low\t-\toriginal\t%s\n" "$line"
          fi
          exit "$status"
          ;;
        risk)
          local risk_match risk reason risk_status=0 risk_tab
          risk_match=$(__lmline_risk_match "$3") || risk_status=$?
          if (( risk_status == 0 )); then
            if [[ -n $risk_match ]]; then
              risk_tab=$(printf "\t")
              risk=${risk_match%%"$risk_tab"*}
              reason=${risk_match#*"$risk_tab"}
            else
              risk=low
              reason="no matching risk rule"
            fi
          else
            risk=""
            reason=""
          fi
          printf "%s\t%s\n" "$risk" "$reason"
          ;;
        explain)
          line=$3
          point=$4
          __lmline_print_explanation "$LMLINE_ENGINE" zsh "$line" "$point" "$LMLINE_PS0"
          ;;
        clip)
          __lmline_print_clip "$LMLINE_ENGINE" zsh "" "$LMLINE_PS0"
          ;;
        fix)
          line=$3
          point=$4
          __lmline_fix_run "$line" zsh "$point" "$LMLINE_ENGINE" "$LMLINE_CANDIDATE_COUNT" "$LMLINE_PS0"
          ;;
        history-search)
          source "$LMLINE_DIR/history-search.bash" || exit 1
          local history_text
          history_text=$(<"$2") || exit 1
          [[ -n "$history_text" ]] || exit 1
          __lmline_history_search_call_engine "$3" "$4" "$history_text" zsh | grep "^lmline-candidate: "
          exit "${PIPESTATUS[0]}"
          ;;
      esac
    }
    # Zsh cannot enable job control without a terminal. This Bash supervisor
    # owns a worker group even there; exec preserves the tracked request PID.
    if [[ -n "$5" ]]; then
      async_file=$5
      tmp_out=$async_file.tmp.$$
      frame=$6
      __lmline_async_key_cleanup() { rm -f "$frame" "$async_file.key.tmp."*; }
      trap __lmline_async_key_cleanup EXIT
      umask 077
      set -m 2>/dev/null || { printf "failed\n" >"$async_file.status"; exit 1; }
      worker=0 cancelled=0
      __lmline_cancel_worker() {
        cancelled=1
        if (( worker > 0 )); then
          kill -TERM -- "-$worker" 2>/dev/null || true
          wait "$worker" 2>/dev/null || true
          exit 143
        fi
      }
      trap __lmline_cancel_worker TERM
      (
        set +m
        tmp_key=$(mktemp "$async_file.key.tmp.XXXXXX") || exit 1
        # The captured frame contains values, the command contains only the
        # shared identity implementation and request arguments. No eval.
        # A failed key never publishes: mark unavailable explicitly, then
        # still run the provider so engine behavior is preserved.
        if key=$("${@:7}" <"$6") && [[ -n "$key" ]]; then
          printf "%s\0" "$key" >"$tmp_key" && mv "$tmp_key" "$async_file.key" || exit 1
        else
          rm -f "$tmp_key"
          printf "failed\n" >"$async_file.key.failed" || exit 1
        fi
        __lmline_bridge_main "$@"
      ) >"$tmp_out" 2>"$async_file.status.err" &
      worker=$!
      (( cancelled == 0 )) || __lmline_cancel_worker
      if wait "$worker" && [[ -s "$tmp_out" ]]; then
        if mv "$tmp_out" "$async_file" 2>/dev/null; then
          printf "ok\n" >"$async_file.status"
        else
          rm -f "$tmp_out" "$async_file"
          printf "lmline-engine: async result publication failed\n" >"$async_file.status.err"
          printf "failed\n" >"$async_file.status"
        fi
      else
        rm -f "$tmp_out" "$async_file"
        printf "failed\n" >"$async_file.status"
      fi
      exit
    fi
    __lmline_bridge_main "$@"
  ' _ "$action" "$mode" "$line" "$point" "$async_file" "$identity_frame" "${identity_command[@]}"
}

# One hardened Bash pass for the request identity. Private values and caller
# function names (never bodies) travel only on stdin, with explicit framing.
# Component entry points below share this path for focused identity checks.
__lmline_zsh_identity_key() {
  setopt localoptions pipefail noxtrace noallexport
  local action=$1 mode=${2-} line=${3-} point=${4-} async_file=${5-} frame= caller_functions caller_aliases
  local -a key_command
  local +x __lmline_env_record __lmline_env_name __lmline_env_status
  local -a __lmline_env_unset=()
  # Zsh retains Bash function transport even though bash -p ignores it. Strip
  # it before Bash can launch any children. Only names enter env's argv; raw
  # records stay in unexported locals with tracing disabled. The empty record
  # and status trailer distinguish successful enumeration from a partial read.
  while builtin true; do
    IFS= builtin read -r -d '' __lmline_env_record || return 1
    if [[ -z "$__lmline_env_record" ]]; then
      IFS= builtin read -r -d '' __lmline_env_status && [[ "$__lmline_env_status" == 0 ]] || return 1
      break
    fi
    [[ "$__lmline_env_record" == *=* ]] || return 1
    __lmline_env_name=${__lmline_env_record%%=*}
    [[ -n "$__lmline_env_name" ]] || return 1
    # The exact legacy serialization header is reserved Bash 4.2 transport;
    # unrelated values beginning with (), such as ()example, are ordinary data.
    if [[ "$__lmline_env_name" == BASH_FUNC_*%% || "${__lmline_env_record#*=}" == '() {'* ]]; then
      __lmline_env_unset+=(-u "$__lmline_env_name")
      # Hide legacy scalar parameters locally too: explicit framing fields
      # (for example the prompt version) must not serialize their bodies.
      if [[ "$__lmline_env_name" =~ '^[A-Za-z_][A-Za-z0-9_]*$' ]]; then
        local +x -- "$__lmline_env_name" || return 1
        unset -- "$__lmline_env_name" || return 1
      fi
    fi
  done < <(/usr/bin/env -0; builtin printf '\0%s\0' "$?")
  # Avoid changing shell command resolution when there is nothing to remove.
  (( ${#__lmline_env_unset} == 0 )) || __lmline_env_unset=(/usr/bin/env "${__lmline_env_unset[@]}")
  caller_functions=$(print -l -- ${(ok)functions} 2>/dev/null) || caller_functions=
  caller_aliases=$(__lmline_zsh_alias_names) || return 1
  if [[ -n "$async_file" ]]; then
    frame=$("${__lmline_env_unset[@]}" mktemp "$async_file.frame.XXXXXX") || return 1
    if ! "${__lmline_env_unset[@]}" chmod 0600 "$frame" || ! __lmline_zsh_identity_frame >"$frame"; then
      command rm -f -- "$frame"
      return 1
    fi
  fi
  key_command=("${__lmline_env_unset[@]}" bash -p -c '
    set -o pipefail
    IFS= read -r -d "" logical_pwd &&
      IFS= read -r -d "" path_set && IFS= read -r -d "" caller_path &&
      IFS= read -r -d "" caller_functions &&
      IFS= read -r -d "" __LMLINE_CALLER_ALIASES && IFS= read -r -d "" prompt_version &&
      IFS= read -r -d "" zsh_version || exit 1
    export -n __LMLINE_CALLER_ALIASES || exit 1
    unset LMLINE_SHELL_ALIASES || exit 1
    settings=()
    while :; do
      IFS= read -r -d "" key || exit 1
      [[ -n "$key" ]] || break
      [[ "$key" =~ ^LMLINE_[A-Z0-9_]+$ ]] || exit 1
      IFS= read -r -d "" value || exit 1
      settings+=("$key" "$value")
    done
    unset LMLINE_CONFIG_DIR LMLINE_USER_RULES_DIR LMLINE_DEFAULTS_DIR \
      LMLINE_SUGGESTED_COMMANDS_FILE LMLINE_INCLUDE_SUGGESTED_COMMANDS \
      LMLINE_PROJECT_MARKERS_FILE LMLINE_INCLUDE_PROJECT_CONTEXT \
      LMLINE_INCLUDE_GIT_CONTEXT LMLINE_INCLUDE_CWD_CONTEXT LMLINE_INCLUDE_SHELL_CONTEXT
    # Retain the settings digest format, including both cksum fields on
    # systems without SHA tools. Hash before context supplies any defaults.
    if [[ "$2" == settings || "$2" == request ]]; then
      settings_key=$(
        { if (( ${#settings[@]} )); then printf "%s\0" "${settings[@]}"; fi; } |
          { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d " " -f 1
            elif command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d " " -f 1
            elif command -v cksum >/dev/null 2>&1; then cksum
            else exit 1; fi; }
      ) || exit 1
      [[ -n "$settings_key" ]] || exit 1
      [[ "$2" != settings ]] || { printf "%s" "$settings_key"; exit; }
    fi
    # Only these inputs were passed to the component helpers. Leave other
    # inherited settings alone; never export the streamed private snapshot.
    for ((i=0; i<${#settings[@]}; i+=2)); do
      key=${settings[i]}
      case "$key" in
        LMLINE_CONFIG_DIR|LMLINE_USER_RULES_DIR|LMLINE_DEFAULTS_DIR|\
        LMLINE_SUGGESTED_COMMANDS_FILE|LMLINE_INCLUDE_SUGGESTED_COMMANDS|\
        LMLINE_PROJECT_MARKERS_FILE|LMLINE_INCLUDE_PROJECT_CONTEXT|\
        LMLINE_INCLUDE_GIT_CONTEXT|LMLINE_INCLUDE_CWD_CONTEXT|LMLINE_INCLUDE_SHELL_CONTEXT)
          printf -v "$key" "%s" "${settings[i+1]}" ;;
      esac
    done
    PWD=$logical_pwd
    LMLINE_PROMPT_VERSION=$prompt_version
    __LMLINE_ZSH_VERSION=$zsh_version
    source "$1/context.bash" || exit 1
    case "$2" in
      suggested) __lmline_suggested_commands_key; exit $? ;;
      project) __lmline_project_markers_key; exit $? ;;
      git) __lmline_git_context_key; exit $? ;;
    esac
    path_key=$(
      { if [[ "$path_set" == 1 ]]; then printf "set\0%s\0" "$caller_path"; else printf "unset\0"; fi; } |
        __lmline_hash_stdin
    ) || exit 1
    [[ -n "$path_key" ]] || exit 1
    [[ "$2" != path ]] || { printf "%s" "$path_key"; exit; }
    suggested_key=$(__lmline_suggested_commands_key) && [[ -n "$suggested_key" ]] || exit 1
    project_key=$(__lmline_project_markers_key) && [[ -n "$project_key" ]] || exit 1
    git_key=$(__lmline_git_context_key) && [[ -n "$git_key" ]] || exit 1
    names_key=$(printf "%s\0%s\0" "$caller_functions" "$__LMLINE_CALLER_ALIASES" | __lmline_hash_stdin) || exit 1
    request_key=$(__lmline_request_key "$3" "$4") || exit 1
    [[ -n "$request_key" && -n "$names_key" ]] || exit 1
    printf "%s:%s:%s:%s:%s:%s:%s:%s:%s:%s\n" "$request_key" "$names_key" "$5" "$6" "$7" \
      "$settings_key" "$suggested_key" "$project_key" "$git_key" "$path_key"
  ' _ "$LMLINE_DIR" "$action" "$mode" "$line" "$point" "$__LMLINE_ZSH_SETTINGS_CKSUM" "${LMLINE_CANDIDATE_COUNT-}")
  if [[ -n "$async_file" ]]; then
    # Prepared in the caller, consumed by the existing isolated bridge worker.
    __lmline_zsh_identity_command=("${key_command[@]}")
    __lmline_zsh_identity_frame_file=$frame
  else
    __lmline_zsh_identity_frame | "${key_command[@]}"
  fi
}

# Dynamically scoped snapshot inputs belong to identity_key above. Keeping
# capture in the caller preserves Zsh global-scalar parameter-type semantics.
__lmline_zsh_identity_frame() {
  local key
  # Preserve logical PWD even if Bash resets it after a directory rename.
  printf '%s\0' "$PWD" "${+PATH}" "${PATH-}" "$caller_functions" "$caller_aliases" "${LMLINE_PROMPT_VERSION:-3}" "$ZSH_VERSION"
  # The parameter type includes "local" for dynamically scoped locals, so
  # these exact types select global scalars without a child per declaration.
  for key in ${(ok)parameters}; do
    [[ "$key" =~ "^LMLINE_[A-Z0-9_]+$" ]] || continue
    case "$key" in LMLINE_SHELL_FUNCTIONS|LMLINE_EXPORTED_FUNCTIONS|LMLINE_SHELL_ALIASES) continue;; esac
    [[ "${parameters[$key]}" == scalar || "${parameters[$key]}" == scalar-export ]] || continue
    printf '%s\0%s\0' "$key" "${(P)key}"
  done
  printf '\0'
}

__lmline_zsh_settings_key() { __lmline_zsh_identity_key settings; }
__lmline_zsh_suggested_commands_key() { __lmline_zsh_identity_key suggested; }
__lmline_zsh_project_markers_key() { __lmline_zsh_identity_key project; }
__lmline_zsh_git_context_key() { __lmline_zsh_identity_key git; }
__lmline_zsh_path_key() { __lmline_zsh_identity_key path; }
__lmline_zsh_request_key() { __lmline_zsh_identity_key request "$@"; }

__lmline_zsh_load_candidates_from_file() {
  local file=$1 output
  output=$(cat "$file" 2>/dev/null)
  __lmline_zsh_set_candidates "$output"
}

__lmline_zsh_async_start() {
  local mode=$1 line=$2 point=$3 async_file=$4 __lmline_zsh_identity_frame_file
  local -a __lmline_zsh_identity_command
  __lmline_zsh_async_cleanup
  rm -f "$async_file.status" "$async_file.status.err" "$async_file"
  __LMLINE_ZSH_ASYNC_FILE=$async_file
  __lmline_zsh_identity_key request "$mode" "$line" "$point" "$async_file" || {
    __lmline_zsh_async_cleanup
    return 1
  }
  # Precompute here in the foreground for the same MONITOR reason as run_bridge.
  __lmline_zsh_precompute_bridge_scrub || {
    __lmline_zsh_async_cleanup
    return 1
  }
  __lmline_zsh_bridge generate "$mode" "$line" "$point" "$async_file" "$__lmline_zsh_identity_frame_file" "${__lmline_zsh_identity_command[@]}" &
  __LMLINE_ZSH_ASYNC_PID=$!
  unset __LMLINE_ZSH_BRIDGE_SCRUB_NAMES 2>/dev/null || true
  # Keep the supervisor waitable: cleanup reaps it before removing files.
  __LMLINE_ZSH_ASYNC_STARTED=$(date +%s)
  __LMLINE_ZSH_ASYNC_NOTIFIED=0
}

# A missing, truncated or trailing-data result is not an identity. Only a
# complete frame can be compared with the independently recomputed live key.
__lmline_zsh_async_read_key() {
  local key extra
  __LMLINE_ZSH_ASYNC_KEY=
  [[ -n "$__LMLINE_ZSH_ASYNC_FILE" ]] || return 1
  [[ -f "$__LMLINE_ZSH_ASYNC_FILE.key" ]] || return 1
  {
    IFS= read -r -d "" key && [[ -n "$key" ]] || return 1
    IFS= read -r -d "" extra && return 1
    [[ -z "$extra" ]] || return 1
  } 2>/dev/null <"$__LMLINE_ZSH_ASYNC_FILE.key" || return 1
  __LMLINE_ZSH_ASYNC_KEY=$key
}

# Opt-in precmd hook (LMLINE_ASYNC_NOTIFY=1): announces once, at the next
# prompt, that a background generation finished and which key inserts it.
__lmline_zsh_async_prompt_check() {
  __lmline_zsh_reload_settings_if_changed
  [[ "${LMLINE_ASYNC_NOTIFY:-0}" == 1 ]] || return 0
  [[ -n "${__LMLINE_ZSH_ASYNC_FILE:-}" && ${__LMLINE_ZSH_ASYNC_PID:-0} -gt 0 ]] || return 0
  (( __LMLINE_ZSH_ASYNC_NOTIFIED == 0 )) || return 0
  kill -0 "$__LMLINE_ZSH_ASYNC_PID" 2>/dev/null && return 0
  if [[ -s "$__LMLINE_ZSH_ASYNC_FILE" ]]; then
    __LMLINE_ZSH_ASYNC_NOTIFIED=1
    print -u2 -r -- "${LMLINE_PS0}suggestion ready; press ${LMLINE_KEY_GENERATE:-^X^G} to insert"
  fi
  return 0
}

# Match the Bash engine's positive-decimal timeout clamp without evaluating
# the raw setting as a Zsh arithmetic expression. The +5 grace must fit the
# portable signed 32-bit range used by async elapsed-time arithmetic.
__lmline_zsh_async_request_timed_out() {
  local started=$1 elapsed=$2 timeout=${LMLINE_ENGINE_TIMEOUT:-60} LC_ALL=C
  if [[ ! "$timeout" =~ '^[1-9][0-9]*$' ]]; then
    timeout=60
  elif (( ${#timeout} > 10 )) ||
      { (( ${#timeout} == 10 )) && [[ "$timeout" > 2147483642 ]]; }; then
    timeout=2147483642
  fi
  (( started > 0 && elapsed > timeout + 5 ))
}

__lmline_zsh_generate_async() {
  local original=$1 mode=$2 point=$3 async_file current_key async_status_file err_msg async_elapsed spool_base
  local -i async_key_ready=0
  if (( __LMLINE_ZSH_ASYNC_PID > 0 )); then
    # Check publication before any live-key work: a live supervisor without
    # a published key is still preparing. Never restart or reuse yet, and
    # avoid extra identity work while the first hash is still blocked.
    if __lmline_zsh_async_read_key; then
      async_key_ready=1
      current_key=$(__lmline_zsh_request_key "$mode" "$original" "$point") || current_key=
    elif [[ -n "${__LMLINE_ZSH_ASYNC_FILE:-}" && -e "$__LMLINE_ZSH_ASYNC_FILE.key.failed" ]]; then
      # Explicit unavailable state: the worker could not compute a key but
      # still runs the provider. Fall through to restart without reuse; the
      # failed marker prevents mistaking this for a pending key.
      current_key=
    elif [[ -n "${__LMLINE_ZSH_ASYNC_FILE:-}" ]] && kill -0 "$__LMLINE_ZSH_ASYNC_PID" 2>/dev/null; then
      # Key not yet published and no failure: retain the live supervisor.
      # The key is published before provider invocation and live-key equality
      # is still required before reuse/insertion, so waiting is safe even if
      # inputs changed; exact revalidation after publication will reject.
      async_elapsed=$(( $(date +%s) - __LMLINE_ZSH_ASYNC_STARTED ))
      if __lmline_zsh_async_request_timed_out "$__LMLINE_ZSH_ASYNC_STARTED" "$async_elapsed"; then
        __lmline_zsh_hint "${LMLINE_PS0}[$mode] async generation timed out (${async_elapsed}s)"
        __lmline_zsh_async_cleanup
        zle redisplay 2>/dev/null || true
        return 0
      fi
      __lmline_zsh_hint "${LMLINE_PS0}[$mode] still preparing (${async_elapsed}s)..."
      zle redisplay 2>/dev/null || true
      return 0
    else
      current_key=
    fi
  fi

  if (( async_key_ready )) && [[ -n "$current_key" && "$__LMLINE_ZSH_ASYNC_KEY" == "$current_key" && $__LMLINE_ZSH_ASYNC_PID -gt 0 ]]; then
    async_file=$__LMLINE_ZSH_ASYNC_FILE
    if kill -0 "$__LMLINE_ZSH_ASYNC_PID" 2>/dev/null; then
      async_elapsed=$(( $(date +%s) - __LMLINE_ZSH_ASYNC_STARTED ))
      if __lmline_zsh_async_request_timed_out "$__LMLINE_ZSH_ASYNC_STARTED" "$async_elapsed"; then
        __lmline_zsh_hint "${LMLINE_PS0}[$mode] async generation timed out (${async_elapsed}s)"
        __lmline_zsh_async_cleanup
        zle redisplay 2>/dev/null || true
        return 0
      fi
      __lmline_zsh_hint "${LMLINE_PS0}[$mode] still generating (${async_elapsed}s)..."
      zle redisplay 2>/dev/null || true
      return 0
    fi
    if [[ -s "$async_file" ]]; then
      __lmline_zsh_clear_hint
      __lmline_zsh_read_meta "$async_file.status.err"
      __lmline_zsh_load_candidates_from_file "$async_file"
      __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=1
      __lmline_zsh_offer_index 1
      __lmline_zsh_async_cleanup
      return 0
    fi
    if [[ -f "$async_file.status.err" ]]; then
      err_msg=$(LC_ALL=C cut -c 1-300 "$async_file.status.err")
      __lmline_zsh_hint "$(__lmline_zsh_engine_hint "$err_msg")"
    else
      __lmline_zsh_hint "${LMLINE_PS0}generation failed"
    fi
    __lmline_zsh_async_cleanup
    zle redisplay 2>/dev/null || true
    return 0
  fi

  # Drop the previous spool before creating the next private directory: the
  # async starter calls cleanup again before it takes ownership.
  __lmline_zsh_async_cleanup
  local async_dir
  spool_base=$(__lmline_zsh_tmp_root)
  [[ $spool_base == /* ]] || spool_base=$PWD/$spool_base
  async_dir=$(mktemp -d "$spool_base/lmline-zsh-async.XXXXXX") || async_dir=
  if [[ -n "$async_dir" ]] && ! command chmod 0700 "$async_dir"; then
    command rmdir -- "$async_dir" 2>/dev/null || true
    async_dir=
  fi
  if [[ -n "$async_dir" ]]; then
    async_file=$async_dir/result
    __LMLINE_ZSH_ASYNC_DIR=$async_dir
  else
    async_file=
  fi
  if [[ -z "$async_file" ]]; then
    __lmline_zsh_hint "${LMLINE_PS0}async temp file failed"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  __lmline_zsh_async_start "$mode" "$original" "$point" "$async_file" "$current_key" || {
    __lmline_zsh_hint "${LMLINE_PS0}async identity capture failed"
    return 0
  }
  __lmline_zsh_hint "${LMLINE_PS0}[$mode] generating in background; press the same key to insert when ready"
  zle redisplay 2>/dev/null || true
}

# Refuse "." or ".." after a named component: those spellings resolve a
# symlink before [[ -L ]] can see it. Leading "./" and "../" prefixes stay
# usable; on macOS /tmp itself is a symlink, so every component cannot be
# rejected. Split without globbing; empty components are harmless.
__lmline_zsh_path_has_traversal_after_component() {
  local component named=0
  for component in ${(@s:/:)1}; do
    [[ -n $component ]] || continue
    if [[ $component == . || $component == .. ]]; then
      (( named )) && return 0
    else
      named=1
    fi
  done
  return 1
}

# The log holds the user's own command lines, so establish the directory's
# privacy before opening the log. Ownership and mode are re-checked on every
# record: a loosened directory must not leak the next one.
__lmline_zsh_history_dir_ready() {
  local dir=${LMLINE_HISTORY_DIR:-} permissions previous_umask mkdir_status=0
  [[ -n "$dir" ]] || return 1
  # Directory utilities parse a leading dash as an option; use an equivalent
  # relative spelling, as the trace directory guard does.
  [[ "$dir" != -* ]] || dir=./$dir
  # A trailing slash resolves a symlink before [[ -L ]] can see it. Use the
  # normalized path for every check and for the append after this returns.
  while [[ $dir == */ && $dir != / ]]; do
    dir=${dir%/}
  done
  typeset -g LMLINE_HISTORY_DIR=$dir
  __lmline_zsh_path_has_traversal_after_component "$dir" && return 1
  # Recheck after creation: a symlink swapped in during mkdir must not pass.
  [[ ! -L "$dir" ]] || return 1
  if [[ ! -d "$dir" ]]; then
    previous_umask=$(umask) || return 1
    umask 077
    command mkdir -p "$dir" 2>/dev/null || mkdir_status=1
    umask "$previous_umask"
    (( mkdir_status == 0 )) || return 1
  fi
  # Do not chmod through a symlink swapped in during creation.
  [[ ! -L "$dir" ]] || return 1
  [[ -O "$dir" ]] || return 1
  command chmod 700 "$dir" 2>/dev/null || return 1
  # Check the destination itself, including when the path ends in a symlink.
  permissions=$(stat -c %a "$dir/." 2>/dev/null || stat -f %Lp "$dir/." 2>/dev/null) || return 1
  [[ ! -L "$dir" ]] || return 1
  [[ $permissions =~ ^0?700$ ]]
}

__lmline_zsh_history_log_ready() {
  local dir=${LMLINE_HISTORY_DIR:-} history_log permissions previous_umask create_status=0
  [[ -n "$dir" ]] || return 1
  history_log=$dir/suggestions.log
  if [[ -e "$history_log" || -L "$history_log" ]]; then
    [[ -f "$history_log" && ! -L "$history_log" && -O "$history_log" ]] || return 1
    command chmod 600 "$history_log" 2>/dev/null || return 1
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

__lmline_zsh_record_suggestion() {
  [[ $1 == history-search ]] && return 0
  # Only an exact 1 enables recording; unset, empty and other values skip it.
  [[ ${LMLINE_RECORD_SUGGESTIONS-} == 1 ]] || return 0
  # zsh's $$ stays the main shell PID in a subshell; load sysparams only there.
  local mode=$1 original=$2 candidate=$3 id timestamp record bytes append_status=0 writer_pid=$$
  if (( ${ZSH_SUBSHELL:-0} > 0 )); then
    zmodload zsh/system 2>/dev/null || return 2
    writer_pid=${sysparams[pid]:-}
    case $writer_pid in ''|*[!0-9]*|0*) return 2 ;;
    esac
  fi
  id=$(date -u +%Y%m%d%H%M%S 2>/dev/null || print '0')-$writer_pid
  timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || print 'unknown')
  # Two accepts in one second from the same shell still need distinct IDs.
  case ${__LMLINE_ZSH_HISTORY_ID_SEQUENCE-} in
    ''|*[!0-9]*) __LMLINE_ZSH_HISTORY_ID_SEQUENCE=0 ;;
  esac
  __LMLINE_ZSH_HISTORY_ID_SEQUENCE=$((10#$__LMLINE_ZSH_HISTORY_ID_SEQUENCE + 1))
  id=$id-$__LMLINE_ZSH_HISTORY_ID_SEQUENCE
  __LMLINE_ZSH_LAST_SUGGESTION_ID=$id
  print -r -v record "id=${(q)id}
timestamp=${(q)timestamp}
cwd=${(q)PWD}
mode=${(q)mode}
original=${(q)original}
candidate=${(q)candidate}"
  __lmline_zsh_history_dir_ready || return 2
  __lmline_zsh_history_log_ready || return 2
  bytes=$(command wc -c 2>/dev/null <<<"$record") || return 2
  command perl -- "$LMLINE_DIR/history.pl" write "$LMLINE_HISTORY_DIR" "$((bytes))" \
    "${LMLINE_HISTORY_MAX_BYTES-}" 2>/dev/null <<<"$record" || append_status=$?
  # Exit 75 means contention and 76 an unterminated tail; other errors are not timeouts.
  case $append_status in
    0) return 0 ;;
    75) return 1 ;;
    76) return 3 ;;
    *) return 2 ;;
  esac
}

# Applies the candidate at the given index using the engine's risk/flag
# annotations; no per-apply risk bridge call.
__lmline_zsh_apply_index() {
  local index=$1
  __LMLINE_ZSH_INDEX=$index
  local candidate=${__LMLINE_ZSH_CANDIDATES[$index]}
  local risk=${__LMLINE_ZSH_RISKS[$index]:-high}
  local reason=${__LMLINE_ZSH_REASONS[$index]:--} display_reason
  local flags=${__LMLINE_ZSH_FLAGS[$index]:--}
  local REPLY
  local n=${#__LMLINE_ZSH_CANDIDATES[@]} pos=$index truncated=0
  (( n > 0 )) || { n=1; pos=1; }
  [[ -n "$candidate" ]] || return 1
  # The flags field holds comma-separated markers, so a marker is present
  # only as a whole one: a token that merely carries the word does not
  # mark the candidate.
  [[ ",$flags," == *,truncated,* || "$candidate" == "# TRUNCATED: "* ]] && truncated=1
  if [[ "${__LMLINE_ZSH_LAST_MODE:-}" == rewrite && "$candidate" == "${__LMLINE_ZSH_LAST_ORIGINAL:-}" ]]; then
    BUFFER=$candidate
    CURSOR=${#BUFFER}
    if (( __LMLINE_ZSH_SHOW_CANDIDATE_COUNT == 1 && n > 1 )); then
      __lmline_zsh_hint "${LMLINE_PS0}${n} candidates$(__lmline_zsh_meta_status | sed 's/^/; /')"
    elif (( n > 1 )); then
      __lmline_zsh_hint "${LMLINE_PS0}${pos}/${n} (original)"
    else
      __lmline_zsh_clear_hint
    fi
    __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
    local record_status=0
    __lmline_zsh_record_suggestion "${__LMLINE_ZSH_LAST_MODE:-unknown}" "${__LMLINE_ZSH_LAST_ORIGINAL:-}" "$candidate" || record_status=$?
    zle redisplay 2>/dev/null || true
    if (( record_status != 0 )); then
      __lmline_zsh_history_notice "$record_status"
    fi
    return 0
  fi
  if [[ "$risk" == high || "$risk" == medium ]]; then
    # Zsh's V expansion renders nonprinting characters visibly for zle hints.
    display_reason=${(V)reason}
  fi
  case "$risk" in
    high)
      __lmline_zsh_render_candidate "$candidate" high
      BUFFER=$REPLY
      __lmline_zsh_hint "${LMLINE_PS0}${pos}/${n} high-risk; inserted as comment ($display_reason)"
      ;;
    medium)
      BUFFER=$candidate
      __lmline_zsh_hint "${LMLINE_PS0}${pos}/${n} medium-risk; review before Enter ($display_reason)"
      ;;
    *)
      BUFFER=$candidate
      if (( truncated == 1 )); then
        __lmline_zsh_hint "${LMLINE_PS0}${pos}/${n} candidate-truncated to ${LMLINE_MAX_CANDIDATE_BYTES:-4096} bytes"
      elif (( __LMLINE_ZSH_SHOW_CANDIDATE_COUNT == 1 && n > 1 )); then
        __lmline_zsh_hint "${LMLINE_PS0}${n} candidates$(__lmline_zsh_meta_status | sed 's/^/; /')"
      elif (( n > 1 )); then
        # Cycling: show the position so next/prev never feel like a no-op.
        __lmline_zsh_hint "${LMLINE_PS0}${pos}/${n}"
      else
        __lmline_zsh_clear_hint
      fi
      ;;
  esac
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
  # The flags field holds comma-separated markers, so the copilot marker is
  # present only as a whole one.
  if [[ ",$flags," == *,copilot:* ]]; then
    local token=",$flags"
    token=${token#*,copilot:}
    token=${token%%,*}
    [[ -n "$token" && "$token" != - ]] && { node "$LMLINE_DIR/copilot-client.js" accept "$token" >/dev/null 2>&1 &! }
  fi
  CURSOR=${#BUFFER}
  local record_status=0
  __lmline_zsh_record_suggestion "${__LMLINE_ZSH_LAST_MODE:-unknown}" "${__LMLINE_ZSH_LAST_ORIGINAL:-}" "$candidate" || record_status=$?
  zle redisplay 2>/dev/null || true
  if (( record_status != 0 )); then
    __lmline_zsh_history_notice "$record_status"
  fi
  return 0
}

# Pin the actual keymap with an alias: the user can relink `main` while the
# preview is open. Only restore keys that still belong to this preview.
__lmline_zsh_preview_restore_key() {
  emulate -L zsh
  local key=$1 widget=$2 saved=$3 map=__lmline_zsh_preview_map
  local -a words
  [[ -n "$saved" && $(builtin bindkey -M "$map" "$key" 2>/dev/null) == "\"$key\" $widget" ]] || return 0
  # Replay bindkey's shell-quoted words without eval, including string macros.
  words=(${(z)saved})
  builtin bindkey "${(@Q)words[2,-1]}" 2>/dev/null || true
}

# Restore the UI only. Tab acceptance leaves the candidates preview-owned
# until line cleanup.
__lmline_zsh_preview_clear() {
  [[ -n ${__LMLINE_ZSH_PREVIEW_KEYMAP-} ]] || return 0
  __lmline_zsh_preview_restore_key '^I' __lmline_zsh_preview_accept "$__LMLINE_ZSH_PREVIEW_TAB"
  __lmline_zsh_preview_restore_key '^G' __lmline_zsh_preview_cancel "$__LMLINE_ZSH_PREVIEW_CTRL_G"
  if [[ -n ${__LMLINE_ZSH_PREVIEW_WORD_KEY-} ]]; then
    __lmline_zsh_preview_restore_key "$__LMLINE_ZSH_PREVIEW_WORD_KEY" \
      __lmline_zsh_preview_accept_word "$__LMLINE_ZSH_PREVIEW_WORD_SAVED"
  fi
  builtin bindkey -D __lmline_zsh_preview_map 2>/dev/null || true
  unset __LMLINE_ZSH_PREVIEW_KEYMAP __LMLINE_ZSH_PREVIEW_BUFFER __LMLINE_ZSH_PREVIEW_CURSOR \
    __LMLINE_ZSH_PREVIEW_TAB __LMLINE_ZSH_PREVIEW_CTRL_G __LMLINE_ZSH_PREVIEW_WORD_KEY \
    __LMLINE_ZSH_PREVIEW_WORD_SAVED __LMLINE_ZSH_PREVIEW_OFFSET __LMLINE_ZSH_PREVIEW_SOURCE
  builtin zle -M -- '' 2>/dev/null || true
}

__lmline_zsh_preview_matches() {
  emulate -L zsh
  [[ -n ${__LMLINE_ZSH_PREVIEW_KEYMAP-} && $KEYMAP == "$__LMLINE_ZSH_PREVIEW_KEYMAP" ]] || return 1
  local old=$__LMLINE_ZSH_PREVIEW_BUFFER offset=${__LMLINE_ZSH_PREVIEW_OFFSET:-0}
  local candidate=${__LMLINE_ZSH_CANDIDATES[$__LMLINE_ZSH_INDEX]-}
  [[ $offset == 0 || $__LMLINE_ZSH_PREVIEW_SOURCE == "${__LMLINE_ZSH_INDEX}:$candidate" ]] || return 1
  [[ $BUFFER == "$old" && $CURSOR == "$__LMLINE_ZSH_PREVIEW_CURSOR" ]] && return 0

  # Only redraw can advance an explicitly accepted prefix by matching typing.
  [[ $1 == redraw && $offset != 0 && $offset == ${#old} &&
     $__LMLINE_ZSH_PREVIEW_CURSOR == "$offset" &&
     $CURSOR == ${#BUFFER} && $BUFFER == "$old"?* && $candidate == "$BUFFER"?* ]] || return 1
  typeset -g __LMLINE_ZSH_PREVIEW_BUFFER=$BUFFER __LMLINE_ZSH_PREVIEW_CURSOR=$CURSOR \
    __LMLINE_ZSH_PREVIEW_OFFSET=$CURSOR
}

# Incremental word acceptance is deliberately conservative: only plain ASCII
# single-line low-risk words separated by spaces/tabs are accepted. Anything
# quoted, escaped, substituted, operated, commented, heredoc, truncated or
# otherwise ambiguous falls back to full Tab acceptance.
__lmline_zsh_preview_word_supported() {
  emulate -L zsh
  setopt localoptions nomultibyte extendedglob
  local LC_ALL=C
  local candidate=$1 risk=$2 flags=$3
  local MATCH MBEGIN MEND
  local -a match mbegin mend
  [[ $risk == low ]] || return 1
  [[ ,$flags, != *,truncated,* ]] || return 1
  [[ ,$flags, != *,multiline,* ]] || return 1
  [[ $candidate != *$'\n'* && $candidate != *$'\r'* ]] || return 1
  [[ $candidate != '# TRUNCATED: '* && $candidate != '# REVIEW REQUIRED: '* ]] || return 1
  [[ -n $candidate ]] || return 1
  local word='[A-Za-z0-9_./:+,=@-]+'
  local sep='[[:blank:]]+'
  [[ $candidate =~ "^${word}(${sep}${word})*[[:blank:]]*$" ]] || return 1
  local first=${candidate%%[[:blank:]]*}
  [[ $first != *=* ]] || return 1
  return 0
}

# Computes the source offset after the next complete word (word plus its
# trailing spaces/tabs) from $2 in $1. Sets REPLY; returns 1 when exhausted.
__lmline_zsh_preview_word_next_offset() {
  emulate -L zsh
  setopt localoptions nomultibyte
  local LC_ALL=C
  local cand=$1 off=$2 n=${#1} i ch
  (( off < n )) || return 1
  i=$off
  while (( i < n )); do
    ch=${cand:$i:1}
    [[ $ch == ' ' || $ch == $'\t' ]] && break
    (( i++ ))
  done
  # Typing may already have finished the word but not its separators.
  while (( i < n )); do
    ch=${cand:$i:1}
    [[ $ch == ' ' || $ch == $'\t' ]] || break
    (( i++ ))
  done
  REPLY=$i
  return 0
}

__lmline_zsh_preview_word_hint() {
  local index=$__LMLINE_ZSH_INDEX
  local candidate=${__LMLINE_ZSH_CANDIDATES[$index]:-}
  local risk=${__LMLINE_ZSH_RISKS[$index]:-high} flags=${__LMLINE_ZSH_FLAGS[$index]:--}
  local annotation=
  case "$risk" in
    high) annotation='; high risk, accepted as a comment' ;;
    medium) annotation='; medium risk, review before Enter' ;;
  esac
  if [[ ",$flags," == *,truncated,* || "$candidate" == '# TRUNCATED: '* ]]; then
    annotation+='; candidate truncated'
  fi
  candidate=${candidate//$'\r'/^M}
  candidate=${candidate//$'\t'/^I}
  builtin zle -M -- "[lmline preview $index/${#__LMLINE_ZSH_CANDIDATES[@]}$annotation] word-accept unavailable for this candidate; Tab accepts full candidate / Ctrl-G cancels"$'\n'"$candidate"
}

__lmline_zsh_preview_accept_word() {
  local index=$__LMLINE_ZSH_INDEX
  if ! __lmline_zsh_preview_matches; then
    __lmline_zsh_preview_clear
    return 0
  fi
  local candidate=${__LMLINE_ZSH_CANDIDATES[$index]:-}
  local risk=${__LMLINE_ZSH_RISKS[$index]:-high}
  local flags=${__LMLINE_ZSH_FLAGS[$index]:--}
  [[ -n "$candidate" ]] || return 0
  if ! __lmline_zsh_preview_word_supported "$candidate" "$risk" "$flags"; then
    __lmline_zsh_preview_word_hint 2>/dev/null || true
    return 0
  fi
  local offset=${__LMLINE_ZSH_PREVIEW_OFFSET:-0}
  local n=${#candidate} next=0
  [[ "$offset" =~ '^[0-9]+$' ]] || offset=0
  (( offset < n )) || return 0
  __lmline_zsh_preview_word_next_offset "$candidate" "$offset" || return 0
  next=$REPLY
  if (( next >= n )); then
    __lmline_zsh_preview_clear
    __lmline_zsh_apply_index "$index"
    return 0
  fi
  BUFFER=${candidate:0:$next}
  CURSOR=${#BUFFER}
  typeset -g __LMLINE_ZSH_PREVIEW_BUFFER=$BUFFER __LMLINE_ZSH_PREVIEW_CURSOR=$CURSOR
  typeset -g __LMLINE_ZSH_PREVIEW_OFFSET=$next __LMLINE_ZSH_PREVIEW_SOURCE="${index}:$candidate"
  __lmline_zsh_preview_message 2>/dev/null || true
  return 0
}

__lmline_zsh_preview_accept() {
  local index=$__LMLINE_ZSH_INDEX
  if ! __lmline_zsh_preview_matches; then
    __lmline_zsh_preview_clear
    return 0
  fi
  __lmline_zsh_preview_clear
  __lmline_zsh_apply_index "$index"
}

__lmline_zsh_render_candidate() {
  local candidate=$1 risk=$2
  if [[ "$risk" == high ]]; then
    local comment_break=$'\n# '
    candidate=${candidate//$'\r'/^M}
    candidate="# REVIEW REQUIRED: ${candidate//$'\n'/$comment_break}"
  fi
  REPLY=$candidate
}

__lmline_zsh_preview_message() {
  local REPLY
  local index=$__LMLINE_ZSH_INDEX
  local candidate=${__LMLINE_ZSH_CANDIDATES[$index]}
  local risk=${__LMLINE_ZSH_RISKS[$index]:-high} flags=${__LMLINE_ZSH_FLAGS[$index]:--}
  local annotation= word_action='word accept unavailable'
  [[ -n "$candidate" ]] || return 1
  if [[ -n ${__LMLINE_ZSH_PREVIEW_WORD_KEY-} ]] && \
      __lmline_zsh_preview_word_supported "$candidate" "$risk" "$flags"; then
    word_action='word key accepts next word'
  fi
  case "$risk" in
    high) annotation='; high risk, accepted as a comment' ;;
    medium) annotation='; medium risk, review before Enter' ;;
  esac
  __lmline_zsh_render_candidate "$candidate" "$risk"
  candidate=$REPLY
  if [[ ",$flags," == *,truncated,* || "$candidate" == '# TRUNCATED: '* ]]; then
    annotation+='; candidate truncated'
  fi
  # Keep control characters visible rather than letting them rewrite the
  # terminal message. The accepted command remains unchanged.
  candidate=${candidate//$'\r'/^M}
  candidate=${candidate//$'\t'/^I}
  builtin zle -M -- "[lmline preview $index/${#__LMLINE_ZSH_CANDIDATES[@]}$annotation] $word_action / Tab accepts / Ctrl-G cancels"$'\n'"$candidate"
}

__lmline_zsh_preview_drop_candidates() {
  [[ ${__LMLINE_ZSH_PREVIEW_OWNS_CANDIDATES-} == 1 ]] || return 0
  __lmline_zsh_clear_candidates
}

__lmline_zsh_preview_cancel() {
  __lmline_zsh_preview_clear
  __lmline_zsh_preview_drop_candidates
}

# Run the previous hook with its original WIDGET. Unlike the standard hook
# dispatcher, still perform our cleanup when the previous hook returns nonzero.
__lmline_zsh_preview_redraw() {
  local hook_status=0 buffer_changed=0 cursor_changed=0
  if (( ${+widgets[__lmline_zsh_before_preview_redraw]} )); then
    builtin zle __lmline_zsh_before_preview_redraw -f nolast -N -- "$@" || hook_status=$?
  fi
  if [[ -n ${__LMLINE_ZSH_PREVIEW_KEYMAP-} ]]; then
    [[ "$BUFFER" == "$__LMLINE_ZSH_PREVIEW_BUFFER" ]] || buffer_changed=1
    [[ "$CURSOR" == "$__LMLINE_ZSH_PREVIEW_CURSOR" ]] || cursor_changed=1
    if ! __lmline_zsh_preview_matches redraw || ! __lmline_zsh_preview_message 2>/dev/null; then
      __lmline_zsh_preview_clear
      if (( buffer_changed || cursor_changed )); then
        __lmline_zsh_preview_drop_candidates
      fi
    fi
  fi
  return $hook_status
}

__lmline_zsh_preview_finish() {
  __lmline_zsh_preview_cancel
  if (( ${+widgets[__lmline_zsh_before_preview_finish]} )); then
    builtin zle __lmline_zsh_before_preview_finish -f nolast -N -- "$@"
  fi
}

__lmline_zsh_preview_init() {
  __lmline_zsh_preview_cancel
  if (( ${+widgets[__lmline_zsh_before_preview_init]} )); then
    builtin zle __lmline_zsh_before_preview_init -f nolast -N -- "$@"
  fi
}

__lmline_zsh_preview_hooks() {
  builtin zmodload zsh/zleparameter || return 1
  if [[ ${__LMLINE_ZSH_PREVIEW_HOOKS-} != 1 ]]; then
    local hook part widget saved
    for hook part in zle-line-pre-redraw redraw zle-line-finish finish zle-line-init init; do
      widget=__lmline_zsh_preview_$part
      saved=__lmline_zsh_before_preview_$part
      [[ ${widgets[$hook]-} != "user:$widget" ]] || continue
      if (( ${+widgets[$hook]} )); then
        (( ! ${+widgets[$saved]} )) && builtin zle -A "$hook" "$saved" || return 1
      fi
      builtin zle -N "$hook" "$widget" || return 1
    done
    builtin zle -N __lmline_zsh_preview_accept && builtin zle -N __lmline_zsh_preview_cancel && builtin zle -N __lmline_zsh_preview_accept_word || return 1
    typeset -g __LMLINE_ZSH_PREVIEW_HOOKS=1
  fi
  # If another plugin replaced a hook, don't take it back or leave temporary
  # key bindings in place without a cleanup hook.
  [[ ${widgets[zle-line-pre-redraw]-} == user:__lmline_zsh_preview_redraw &&
     ${widgets[zle-line-finish]-} == user:__lmline_zsh_preview_finish &&
     ${widgets[zle-line-init]-} == user:__lmline_zsh_preview_init ]]
}

__lmline_zsh_preview_start() {
  local map=__lmline_zsh_preview_map tab ctrl_g tab_binding ctrl_g_binding \
    word_key word_saved word_binding reserved_key reserved_binding
  local -a reserved_keys
  __lmline_zsh_preview_hooks || return 1
  ! builtin bindkey -l "$map" 2>/dev/null && builtin bindkey -A "$KEYMAP" "$map" || return 1
  if ! tab=$(builtin bindkey -L -M "$map" '^I') || ! ctrl_g=$(builtin bindkey -L -M "$map" '^G'); then
    builtin bindkey -D "$map"
    return 1
  fi
  word_key=${LMLINE_KEY_PREVIEW_WORD:-'^X^W'}
  # Compare resolved bindings, not spellings: ^I and \C-i are the same key.
  if ! tab_binding=$(builtin bindkey -M "$map" '^I') || \
      ! ctrl_g_binding=$(builtin bindkey -M "$map" '^G'); then
    builtin bindkey -D "$map"
    return 1
  fi
  word_saved=
  word_binding=
  if [[ -n "$word_key" ]]; then
    word_saved=$(builtin bindkey -L -M "$map" "$word_key" 2>/dev/null) || word_key=
    if [[ -n "$word_key" ]]; then
      word_binding=$(builtin bindkey -M "$map" "$word_key" 2>/dev/null) || word_key=
      if [[ "$word_binding" == "$tab_binding" || "$word_binding" == "$ctrl_g_binding" ]]; then
        word_key=
      else
        reserved_keys=("$LMLINE_KEY_GENERATE" "$LMLINE_KEY_REWRITE" "$LMLINE_KEY_NEXT" \
          "$LMLINE_KEY_PREV" "$LMLINE_KEY_EXPLAIN" "$LMLINE_KEY_FIX" "$LMLINE_KEY_CLIP" \
          "$LMLINE_KEY_HISTORY_SEARCH")
        for reserved_key in "${reserved_keys[@]}"; do
          [[ -n "$reserved_key" ]] || continue
          reserved_binding=$(builtin bindkey -M "$map" "$reserved_key" 2>/dev/null) || continue
          if [[ "$word_binding" == "$reserved_binding" && "$reserved_binding" != *' undefined-key' ]]; then
            word_key=
            break
          fi
        done
      fi
    fi
  fi
  typeset -g __LMLINE_ZSH_PREVIEW_KEYMAP=$KEYMAP __LMLINE_ZSH_PREVIEW_BUFFER=$BUFFER \
    __LMLINE_ZSH_PREVIEW_CURSOR=$CURSOR __LMLINE_ZSH_PREVIEW_TAB=$tab __LMLINE_ZSH_PREVIEW_CTRL_G=$ctrl_g
  typeset -g __LMLINE_ZSH_PREVIEW_WORD_KEY=$word_key __LMLINE_ZSH_PREVIEW_WORD_SAVED=$word_saved \
    __LMLINE_ZSH_PREVIEW_OFFSET=0
  builtin bindkey -M "$map" '^I' __lmline_zsh_preview_accept &&
    builtin bindkey -M "$map" '^G' __lmline_zsh_preview_cancel || return 1
  [[ -z "$word_key" ]] || builtin bindkey -M "$map" "$word_key" __lmline_zsh_preview_accept_word
}

__lmline_zsh_offer_index() {
  __LMLINE_ZSH_INDEX=$1
  unset __LMLINE_ZSH_PREVIEW_SOURCE
  typeset -g __LMLINE_ZSH_PREVIEW_OFFSET=0
  if [[ ${LMLINE_ZSH_PREVIEW:-0} == 1 && -n ${KEYMAP-} ]] && builtin zle; then
    if __lmline_zsh_preview_matches || { __lmline_zsh_preview_clear; __lmline_zsh_preview_start 2>/dev/null; }; then
      if __lmline_zsh_preview_message 2>/dev/null; then
        typeset -g __LMLINE_ZSH_PREVIEW_OWNS_CANDIDATES=1
        return 0
      fi
    fi
  fi
  __lmline_zsh_preview_clear
  unset __LMLINE_ZSH_PREVIEW_OWNS_CANDIDATES
  __lmline_zsh_apply_index "$1"
}

__lmline_zsh_bridge_candidates() {
  local label=$1 action=$2 mode=$3 line=$4 point=$5 bridge_status output
  # Public widget entrypoints reload settings before routing; this inner helper
  # uses that snapshot instead of hashing the same file again.
  bridge_status=0
  __lmline_zsh_run_bridge "$label" "$action" "$mode" "$line" "$point" || bridge_status=$?
  output=$__LMLINE_ZSH_BRIDGE_OUTPUT
  if (( bridge_status != 0 )); then
    if (( bridge_status == 3 )); then
      __lmline_zsh_hint "${output%%$'\n'*}"
    else
      __lmline_zsh_hint "$(__lmline_zsh_engine_hint "$output")"
    fi
    zle redisplay 2>/dev/null || true
    return 1
  fi
  __lmline_zsh_set_candidates "$output"
  if (( ${#__LMLINE_ZSH_CANDIDATES[@]} == 0 )); then
    __lmline_zsh_hint "${LMLINE_PS0}no ${mode} candidate"
    zle redisplay 2>/dev/null || true
    return 1
  fi
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=1
  __lmline_zsh_offer_index 1
}

lmline-zsh-generate-widget() {
  __lmline_zsh_preview_clear
  __lmline_zsh_reload_settings_if_changed
  local mode line point
  line=$BUFFER
  point=$CURSOR
  mode=$(__lmline_zsh_mode "$line")
  __lmline_zsh_begin_request "$mode" "$line"
  if [[ "$LMLINE_ASYNC" == 1 ]]; then
    __lmline_zsh_generate_async "$line" "$mode" "$point"
    return 0
  fi
  __lmline_zsh_bridge_candidates "[$mode]" generate "$mode" "$line" "$point"
}

lmline-zsh-rewrite-widget() {
  __lmline_zsh_preview_clear
  local line=$BUFFER point=$CURSOR
  if [[ -z "${line//[[:space:]]/}" ]]; then
    __lmline_zsh_hint "${LMLINE_PS0}no command to rewrite"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  __lmline_zsh_reload_settings_if_changed
  __lmline_zsh_begin_request "rewrite" "$line"
  __lmline_zsh_bridge_candidates "[rewrite]" generate rewrite "$line" "$point"
}

lmline-zsh-next-widget() {
  (( ${#__LMLINE_ZSH_CANDIDATES[@]} )) || return 0
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
  __LMLINE_ZSH_INDEX=$(( (__LMLINE_ZSH_INDEX % ${#__LMLINE_ZSH_CANDIDATES[@]}) + 1 ))
  __lmline_zsh_offer_index "$__LMLINE_ZSH_INDEX"
}

lmline-zsh-prev-widget() {
  (( ${#__LMLINE_ZSH_CANDIDATES[@]} )) || return 0
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
  __LMLINE_ZSH_INDEX=$(( (__LMLINE_ZSH_INDEX + ${#__LMLINE_ZSH_CANDIDATES[@]} - 2) % ${#__LMLINE_ZSH_CANDIDATES[@]} + 1 ))
  __lmline_zsh_offer_index "$__LMLINE_ZSH_INDEX"
}

# Streaming display: run the bridge in the foreground so SSE chunks appear as
# they arrive instead of being buffered behind the spinner.
__lmline_zsh_stream_enabled() {
  case "${LMLINE_STREAM:-0}" in
    1|true|TRUE|on|ON|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

lmline-zsh-explain-widget() {
  __lmline_zsh_preview_clear
  __lmline_zsh_reload_settings_if_changed
  print -ru2 -- ""
  if __lmline_zsh_stream_enabled; then
    __lmline_zsh_bridge explain "" "$BUFFER" "$CURSOR" >&2
    zle redisplay 2>/dev/null || true
    return 0
  fi
  __lmline_zsh_run_bridge "explaining" explain "" "$BUFFER" "$CURSOR"
  __lmline_zsh_clear_hint
  print -ru2 -- "$__LMLINE_ZSH_BRIDGE_OUTPUT"
  zle redisplay 2>/dev/null || true
}

lmline-zsh-clip-widget() {
  __lmline_zsh_preview_clear
  __lmline_zsh_reload_settings_if_changed
  print -ru2 -- ""
  if __lmline_zsh_stream_enabled; then
    __lmline_zsh_bridge clip "" "" "$CURSOR" >&2
    zle redisplay 2>/dev/null || true
    return 0
  fi
  __lmline_zsh_run_bridge "reading clipboard" clip "" "" "$CURSOR"
  __lmline_zsh_clear_hint
  print -ru2 -- "$__LMLINE_ZSH_BRIDGE_OUTPUT"
  zle redisplay 2>/dev/null || true
}

lmline-zsh-fix-widget() {
  __lmline_zsh_preview_clear
  local line=$BUFFER point=$CURSOR
  if [[ -z "${line//[[:space:]]/}" ]]; then
    __lmline_zsh_hint "${LMLINE_PS0}no command to fix"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  __lmline_zsh_reload_settings_if_changed
  __lmline_zsh_begin_request "fix" "$line"
  __lmline_zsh_bridge_candidates "[fix]" fix fix "$line" "$point"
}

zle -N lmline-zsh-generate-widget
zle -N lmline-zsh-rewrite-widget
zle -N lmline-zsh-next-widget
zle -N lmline-zsh-prev-widget
zle -N lmline-zsh-explain-widget
zle -N lmline-zsh-clip-widget
zle -N lmline-zsh-fix-widget
__lmline_zsh_history_search_enabled() {
  [[ "${LMLINE_HISTORY_SEARCH:-0}" == 1 ]]
}

# bindkey -L quotes widget names and marks string macros with -s.
__lmline_zsh_history_binding_is() {
  local binding
  binding=$(builtin bindkey -L -M "$1" -- "$2" 2>/dev/null) || return 1
  [[ $binding == "bindkey -M $1 "*" $3" ]]
}

# True when a proper prefix of the candidate is directly bound in the map.
# Extending such a key would steal its first keystroke (e.g. ^Az over ^A),
# so the candidate is refused. A pure prefix key (undefined-key, e.g. ^X)
# stays usable. The candidate is canonicalized through bindkey itself and
# cut only at token boundaries (^X pairs, backslash escapes, meta), so
# spellings like \C-a match ^A.
__lmline_zsh_history_prefix_bound() {
  emulate -L zsh
  unsetopt xtrace allexport
  local map=$1 key=$2 line canon prefix
  local i=1 step
  line=$(builtin bindkey -M "$map" -- "$key" 2>/dev/null) || return 0
  [[ $line == *$'\n'* ]] && return 0
  [[ $line == '"'* ]] || return 0
  canon=${line#\"}
  canon=${canon%\" *}
  [[ -n $canon ]] || return 0
  while (( i <= ${#canon} )); do
    step=1
    if [[ ${canon[i]} == '^' ]]; then
      if [[ ${canon[i+1]} == '\' ]]; then
        step=3
      else
        step=2
      fi
    elif [[ ${canon[i]} == '\' ]]; then
      if [[ ${canon[i+1]} == 'M' && ${canon[i+2]} == '-' ]]; then
        if [[ ${canon[i+3]} == '^' ]]; then
          if [[ ${canon[i+4]} == '\' ]]; then
            step=6
          else
            step=5
          fi
        elif [[ ${canon[i+3]} == '\' ]]; then
          step=5
        else
          step=4
        fi
      else
        step=2
      fi
    fi
    (( i += step ))
    if (( i <= ${#canon} )); then
      prefix=${canon[1,i-1]}
      __lmline_zsh_history_binding_is "$map" "$prefix" undefined-key || return 0
    fi
  done
  return 1
}
# True when the candidate is a proper prefix of a live binding in the map.
# Typing the candidate past KEYTIMEOUT would fire the shorter binding
# instead of waiting for the longer user binding (e.g. ^Xz with ^Xzz
# bound), so the candidate is refused. Siblings (e.g. ^Xq with ^Xzz bound)
# stay usable. ZLE's own `bindkey -p` answers the prefix question (live
# proper extensions only; exact occupancy and extension-of-direct are
# handled by sibling checks), so lmline does not reimplement ZLE
# serialization.
__lmline_zsh_history_live_extends() {
  emulate -L zsh
  unsetopt xtrace allexport
  local map=$1 key=$2 output
  output=$(builtin bindkey -M "$map" -p -- "$key" 2>/dev/null) || return 0
  [[ -n $output ]] && return 0
  return 1
}

__lmline_zsh_history_search_key_ok() {
  emulate -L zsh
  unsetopt xtrace allexport
  local key=${LMLINE_KEY_HISTORY_SEARCH-} other binding
  [[ -n "$key" ]] || {
    print -ru2 -- 'lmline: LMLINE_KEY_HISTORY_SEARCH is empty; history search key not bound'
    return 1
  }
  # Let bindkey compare decoded sequences, not their quoted display text.
  # In a subshell-only map, -p lists strict extensions in either direction;
  # the final lookup checks equality (only a free key ends in undefined-key).
  local -a reserved=('^R' "$LMLINE_KEY_GENERATE" "$LMLINE_KEY_REWRITE" "$LMLINE_KEY_NEXT"
    "$LMLINE_KEY_PREV" "$LMLINE_KEY_EXPLAIN" "$LMLINE_KEY_FIX" "$LMLINE_KEY_CLIP"
    "$LMLINE_KEY_PREVIEW_WORD")
  binding=$(
    builtin bindkey -N lmline-probe || exit 1
    builtin bindkey -M lmline-probe -- "$key" probe || exit 1
    for other in "${reserved[@]}"; do
      [[ -n $other ]] || continue
      builtin bindkey -M lmline-probe -p -- "$other" || exit 1
    done
    builtin bindkey -N lmline-probe || exit 1
    for other in "${reserved[@]}"; do
      [[ -n $other ]] || continue
      builtin bindkey -M lmline-probe -- "$other" probe || exit 1
    done
    builtin bindkey -M lmline-probe -p -- "$key" || exit 1
    builtin bindkey -M lmline-probe -- "$key"
  ) || return 1
  if [[ $binding == *$'\n'* || $binding != *' undefined-key' ]]; then
    print -ru2 -- 'lmline: LMLINE_KEY_HISTORY_SEARCH collides with another lmline key or Ctrl-R; history search key not bound'
    return 1
  fi
  local map
  for map in emacs viins; do
    if ! __lmline_zsh_history_binding_is "$map" "$key" undefined-key; then
      print -ru2 -- "lmline: LMLINE_KEY_HISTORY_SEARCH must be free in $map; history search key not bound"
      return 1
    fi
    if __lmline_zsh_history_prefix_bound "$map" "$key"; then
      print -ru2 -- "lmline: LMLINE_KEY_HISTORY_SEARCH extends a binding in $map; history search key not bound"
      return 1
    fi
    if __lmline_zsh_history_live_extends "$map" "$key"; then
      print -ru2 -- "lmline: LMLINE_KEY_HISTORY_SEARCH is a prefix of a binding in $map; history search key not bound"
      return 1
    fi
  done
  return 0
}

# Compare two canonical decimal strings without shell arithmetic so hostile
# numeric settings with hundreds of digits cannot wrap.
__lmline_zsh_history_search_decimal_gt() {
  emulate -L zsh
  setopt localoptions nomultibyte
  local LC_ALL=C
  local left=$1 right=$2
  (( ${#left} > ${#right} )) && return 0
  (( ${#left} < ${#right} )) && return 1
  [[ "$left" > "$right" ]]
}

# Validate and clamp history-search bounds without arithmetic overflow.
# Sets __LMLINE_ZSH_HISTORY_N and __LMLINE_ZSH_HISTORY_MAXB on success.
__lmline_zsh_history_search_bounds() {
  emulate -L zsh
  setopt extendedglob nomultibyte
  local LC_ALL=C
  local entries=${LMLINE_HISTORY_SEARCH_ENTRIES:-50} max_bytes=${LMLINE_HISTORY_SEARCH_BYTES:-12000}
  entries=${entries##0#}
  max_bytes=${max_bytes##0#}
  [[ $entries == [0-9]## ]] || return 1
  [[ $max_bytes == [0-9]## ]] || return 2
  if __lmline_zsh_history_search_decimal_gt "$entries" "200"; then entries=200; fi
  if __lmline_zsh_history_search_decimal_gt "$max_bytes" "65536"; then max_bytes=65536; fi
  typeset -g __LMLINE_ZSH_HISTORY_N=$entries __LMLINE_ZSH_HISTORY_MAXB=$max_bytes
  return 0
}

# Collection and trimming reserve status 2 for the byte limit.
__lmline_zsh_history_search_error() {
  if (( $1 == 2 )); then
    __lmline_zsh_hint "${LMLINE_PS0}history search entries exceed LMLINE_HISTORY_SEARCH_BYTES; nothing sent"
  elif (( $1 == 5 )); then
    __lmline_zsh_hint "${LMLINE_PS0}history search redacted entries exceed LMLINE_MAX_CANDIDATE_BYTES; nothing sent"
  else
    __lmline_zsh_hint "${LMLINE_PS0}history search $2; nothing sent"
  fi
  zle redisplay 2>/dev/null || true
}

# Collect up to $1 recent entries through the in-memory history only with work
# bounded to the requested count. Each entry is read individually by number
# through the history parameter, so the whole history is never formatted or
# walked. Multiline entries (containing newline or carriage return) are
# excluded entirely so no partial command is ever sent. When HIST_IGNORE_SPACE
# is on, entries starting with a space are also skipped, mirroring zsh's
# discard rule (space only, not tab), and file-loaded leading-space entries
# are likewise skipped while the option is on, which errs toward privacy. In
# widget context the newest event is withheld entirely: zsh may still discard
# it when the next command is accepted (leading space including via alias
# expansion, no-store, no-functions, or a zshaddhistory hook rejection) and
# exposes no signal for which entries are affected, so the event becomes
# collectable only after another command is accepted (a one-command delay).
# Prints whole single-line entries, oldest first, dropping whole oldest
# entries until the byte budget ($2) fits. Fails closed when history is
# unavailable, has no usable entry, or when not even one entry fits.
__lmline_zsh_history_search_collect() {
  emulate -L zsh
  setopt localoptions nomultibyte
  local LC_ALL=C
  local entries=$1 max_bytes=$2 histcmd=${HISTCMD-}
  case $entries in ''|*[!0-9]*) return 1;; esac
  case $max_bytes in ''|*[!0-9]*) return 1;; esac
  case $histcmd in ''|*[!0-9]*) return 1;; esac
  (( ${#histcmd} <= 18 )) || return 1
  while [[ "$histcmd" == 0* && "$histcmd" != "0" ]]; do histcmd=${histcmd#0}; done
  (( 10#$histcmd >= 1 )) || return 1
  # In ZLE HISTCMD can name the pending line, whereas after print -s
  # outside the editor it can already name the latest stored entry.
  local current=$((10#$histcmd))
  if (( ${+WIDGET} )); then current=$((current - 1)); fi
  # A widget runs before the next acceptance, while zsh may still discard
  # the newest event; withhold it so transient entries are never sent.
  # Non-widget callers (direct calls, print -s-driven checks) are unchanged.
  local top=$current
  if (( ${+WIDGET} )); then top=$((current - 1)); fi
  # Window is relative to the eligible top so ENTRIES=1 still yields the most recent eligible entry in widget context.
  local first=$((top - 10#$entries + 1))
  (( first < 1 )) && first=1
  local maxb=$((10#$max_bytes)) remaining=$((10#$max_bytes)) i entry entry_bytes
  local empty_status=1
  local ignore_space=0
  [[ -o hist_ignore_space ]] && ignore_space=1
  local -a clean=()
  # Walk newest first, reserving a newline before each older entry.
  for ((i = top; i >= first; i--)); do
    if (( ignore_space )); then
      entry=${history[$i]-}
      [[ $entry == ' '* ]] && continue
    fi
    entry_bytes=${#history[$i]}
    if (( entry_bytes > maxb )); then
      empty_status=2
      continue
    fi
    (( entry_bytes > 0 )) || continue
    entry=${history[$i]-}
    [[ $entry == *[![:space:]]* && $entry != *$'\n'* && $entry != *$'\r'* ]] || continue
    (( entry_bytes <= remaining )) || break
    clean+=("$entry")
    remaining=$((remaining - entry_bytes - 1))
  done
  (( ${#clean[@]} > 0 )) || return "$empty_status"
  printf '%s\n' "${(@Oa)clean}"
}

# Build the explicit request line sent as the generate line. The plain query
# would be treated by generate.txt as a command prefix to preserve; prefixing
# with "# " marks it as a comment request for a new command. Newlines
# collapse to spaces so the line file stays one comment.
__lmline_zsh_history_search_request_line() {
  emulate -L zsh
  setopt localoptions nomultibyte
  local query=$1 single
  single=${query//$'\n'/ }
  single=${single//$'\r'/ }
  print -r -- "# history search request: $single"
}

# Consume the full confirmation line so Enter cannot accept the result.
__lmline_zsh_history_search_confirm() {
  emulate -L zsh
  local reply
  if (( ${+WIDGET} )); then zle -I 2>/dev/null || true; fi
  if (( $# )); then
    print -ru2 -- "$1 p/P + Enter previews history only, locally (may leave secrets in terminal scrollback)." || return 1
  else
    unsetopt multibyte
    # Keep the pipeline inside command substitution: a foreground job
    # changes ZLE tty mode and can leave Enter queued after the next read.
    local display
    display=$(builtin printf '%s\n' "$trimmed" | command bash -p -c '
      source "$1/history-search.bash" || exit 1
      __lmline_history_search_preview "$2"
    ' _ "$LMLINE_DIR" "${#trimmed}") || return 1
    print -ru2 -- "$display" || return 1
  fi
  print -rn -u2 -- 'Proceed? [y/N] ' || return 1
  if (( ${+WIDGET} )); then
    local extra paired=0
    unsetopt multibyte  # Never wait for a partial character during the probe.
    # CRLF can arrive as two newlines. Drain anything beyond the
    # paired LF rather than returning a possible submit key to ZLE.
    {
      IFS= read -r reply || reply=
      # Resume ZLE tty mode: canonical mode hides an unterminated tail from -t.
      zle -R || reply=
      while IFS= read -r -t -k 1 -u 0 extra; do
        if [[ $paired == 1 || $extra != $'\n' ]]; then reply=; fi
        paired=1
      done
    } </dev/tty || reply=
    zle redisplay 2>/dev/null || true
  else
    IFS= read -r reply || reply=
  fi
  if (( $# )) && [[ $reply == [pP] ]]; then
    preview=1
    return 0
  fi
  [[ "$reply" == [yY] ]]
}

# Keep only candidates that exactly match a redacted history entry. The model
# must retrieve, not invent: any invented or altered command is dropped
# locally. $1 is the redacted entries actually sent (newline-separated).
__lmline_zsh_history_search_filter_candidates() {
  emulate -L zsh
  setopt localoptions nomultibyte
  local LC_ALL=C
  local redacted=$1
  local -a redacted_entries
  redacted_entries=("${(@f)redacted}")
  local -a kept=() kept_risks=() kept_reasons=() kept_flags=()
  local i candidate entry found
  for ((i = 1; i <= ${#__LMLINE_ZSH_CANDIDATES[@]}; i++)); do
    candidate=${__LMLINE_ZSH_CANDIDATES[$i]}
    found=0
    for entry in "${redacted_entries[@]}"; do
      if [[ "$candidate" == "$entry" ]]; then
        found=1
        break
      fi
    done
    (( found == 1 )) || continue
    kept+=("$candidate")
    kept_risks+=("${__LMLINE_ZSH_RISKS[$i]}")
    kept_reasons+=("${__LMLINE_ZSH_REASONS[$i]}")
    kept_flags+=("${__LMLINE_ZSH_FLAGS[$i]}")
  done
  __LMLINE_ZSH_CANDIDATES=("${kept[@]}")
  __LMLINE_ZSH_RISKS=("${kept_risks[@]}")
  __LMLINE_ZSH_REASONS=("${kept_reasons[@]}")
  __LMLINE_ZSH_FLAGS=("${kept_flags[@]}")
}

# Opt-in natural-language shell-history search. The query is the current line;
# history is read entry-by-entry through the history parameter only, redacted
# with the shared clip redaction, and sent only for this explicit request with
# local tools disabled. The candidate is only inserted into the line buffer,
# never run.
lmline-zsh-history-search-widget() {
  setopt localoptions noxtrace noallexport
  __lmline_zsh_preview_clear
  __lmline_zsh_reload_settings_if_changed
  if ! __lmline_zsh_history_search_enabled; then
    __lmline_zsh_hint "${LMLINE_PS0}history search is off; set LMLINE_HISTORY_SEARCH=1 to enable it"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  local query=$BUFFER point=$CURSOR
  if [[ -z "${query//[[:space:]]/}" ]]; then
    __lmline_zsh_hint "${LMLINE_PS0}type a search query first"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  if [[ "${LMLINE_GENERATE_BACKEND:-engine}" != engine ]]; then
    __lmline_zsh_hint "${LMLINE_PS0}history search needs LMLINE_GENERATE_BACKEND=engine; not sending history without its context"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  __lmline_zsh_history_search_bounds || {
    local rc=$? setting=ENTRIES
    (( rc == 2 )) && setting=BYTES
    __lmline_zsh_hint "${LMLINE_PS0}invalid LMLINE_HISTORY_SEARCH_${setting}: expected a positive integer"
    zle redisplay 2>/dev/null || true
    return 0
  }
  local entries=$__LMLINE_ZSH_HISTORY_N max_bytes=$__LMLINE_ZSH_HISTORY_MAXB
  local preview=0 disclosure="lmline: history search sends up to ${entries} recent shell-history entries (max ${max_bytes} bytes after redaction; detection is imperfect) plus your query and enabled generation context to the configured provider for this request only. History is never executed."
  if ! __lmline_zsh_history_search_confirm "$disclosure"; then
    __lmline_zsh_hint "${LMLINE_PS0}history search cancelled; line unchanged"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  local raw
  raw=$(__lmline_zsh_history_search_collect "$entries" "$max_bytes") || {
    __lmline_zsh_history_search_error "$?" "found no usable single-line history"
    return 0
  }
  local -a redact_env=("LMLINE_DIR=$LMLINE_DIR")
  [[ -n "${LMLINE_DEFAULTS_DIR-}" ]] && redact_env+=("LMLINE_DEFAULTS_DIR=$LMLINE_DEFAULTS_DIR")
  [[ -n "${LMLINE_CREDENTIAL_ARGUMENTS_FILE-}" ]] && redact_env+=("LMLINE_CREDENTIAL_ARGUMENTS_FILE=$LMLINE_CREDENTIAL_ARGUMENTS_FILE")
  [[ -n "${LMLINE_CLIP_USERINFO_MIN-}" ]] && redact_env+=("LMLINE_CLIP_USERINFO_MIN=$LMLINE_CLIP_USERINFO_MIN")
  local trimmed
  trimmed=$(print -r -- "$raw" | command env "${redact_env[@]}" bash -p -c '
    source "${LMLINE_DIR:?}/config.bash" || exit 1
    source "$LMLINE_DIR/actions.bash" || exit 1
    source "$LMLINE_DIR/history-search.bash" || exit 1
    LMLINE_MAX_CANDIDATE_BYTES=$2
    __lmline_history_search_redact "$1"
  ' _ "$max_bytes" "${LMLINE_MAX_CANDIDATE_BYTES-}") || {
    __lmline_zsh_history_search_error "$?" "redaction failed"
    return 0
  }
  if (( preview )) && ! __lmline_zsh_history_search_confirm; then
    __lmline_zsh_hint "${LMLINE_PS0}history search cancelled; line unchanged"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  local request_line
  request_line=$(__lmline_zsh_history_search_request_line "$query") || {
    __lmline_zsh_hint "${LMLINE_PS0}history search could not build the request; nothing sent"
    zle redisplay 2>/dev/null || true
    return 0
  }
  local request_point=${#request_line}
  __lmline_zsh_begin_request "history-search" "$query"
  local history_file bridge_status=1
  {
    # The history action uses the otherwise unused mode slot for the path.
    if history_file=$(mktemp "$(__lmline_zsh_tmp_root)/lmline-history.XXXXXX") &&
       print -rn -- "$trimmed" >|"$history_file"; then
      bridge_status=0
      __lmline_zsh_run_bridge "[history-search]" history-search "$history_file" "$request_line" "$request_point" || bridge_status=$?
    fi
  } always {
    [[ -z "$history_file" ]] || command rm -f -- "$history_file"
  }
  if (( bridge_status != 0 )); then
    if (( bridge_status == 3 )); then
      __lmline_zsh_hint "${__LMLINE_ZSH_BRIDGE_OUTPUT%%$'\n'*}"
    else
      __lmline_zsh_hint "$(__lmline_zsh_engine_hint "$__LMLINE_ZSH_BRIDGE_OUTPUT")"
    fi
    zle redisplay 2>/dev/null || true
    return 0
  fi
  __lmline_zsh_set_candidates "$__LMLINE_ZSH_BRIDGE_OUTPUT"
  __lmline_zsh_history_search_filter_candidates "$trimmed"
  if (( ${#__LMLINE_ZSH_CANDIDATES[@]} == 0 )); then
    __lmline_zsh_hint "${LMLINE_PS0}history search found no matching entry; nothing inserted"
    zle redisplay 2>/dev/null || true
    return 0
  fi
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=1
  __lmline_zsh_offer_index 1
  zle redisplay 2>/dev/null || true
}

zle -N lmline-zsh-history-search-widget

# If the integration is sourced before compinit, let a later compinit discover
# the completion; otherwise register it directly without changing fpath.
__lmline_zsh_add_completion_path() {
  emulate -L zsh
  local completion_dir=$1
  (( ${fpath[(Ie)$completion_dir]} )) || fpath=("$completion_dir" "${(@)fpath}")
}
if (( ! ${+functions[compdef]} )); then
  __lmline_zsh_add_completion_path "$LMLINE_DIR/completions"
fi
# shellcheck disable=SC1091
source "$LMLINE_DIR/completions/_lmline"
compdef _lmline lmline 2>/dev/null || true

__lmline_zsh_unbind_history_search() {
  emulate -L zsh
  unsetopt xtrace allexport
  local map
  for map in emacs viins; do
    if __lmline_zsh_history_binding_is "$map" "$1" lmline-zsh-history-search-widget; then
      builtin bindkey -r -M "$map" -- "$1"
    fi
  done
}
if [[ -n ${__LMLINE_ZSH_HISTORY_BOUND_KEY-} ]]; then
  __lmline_zsh_unbind_history_search "$__LMLINE_ZSH_HISTORY_BOUND_KEY"
  unset __LMLINE_ZSH_HISTORY_BOUND_KEY
fi
if [[ "${LMLINE_BIND_KEYS:-1}" == 1 ]]; then
  for pair in \
    "${LMLINE_KEY_GENERATE}:lmline-zsh-generate-widget" "${LMLINE_KEY_REWRITE}:lmline-zsh-rewrite-widget" \
    "${LMLINE_KEY_NEXT}:lmline-zsh-next-widget" "${LMLINE_KEY_PREV}:lmline-zsh-prev-widget" \
    "${LMLINE_KEY_EXPLAIN}:lmline-zsh-explain-widget" "${LMLINE_KEY_FIX}:lmline-zsh-fix-widget" \
    "${LMLINE_KEY_CLIP}:lmline-zsh-clip-widget"; do
    bindkey -M emacs -- "${pair%:*}" "${pair##*:}"
    bindkey -M viins -- "${pair%:*}" "${pair##*:}"
  done
  # History search stays unbound unless explicitly enabled, and never steals
  # another lmline key: a collision keeps the existing binding.
  if __lmline_zsh_history_search_enabled && __lmline_zsh_history_search_key_ok; then
    builtin bindkey -M emacs -- "$LMLINE_KEY_HISTORY_SEARCH" lmline-zsh-history-search-widget &&
      builtin bindkey -M viins -- "$LMLINE_KEY_HISTORY_SEARCH" lmline-zsh-history-search-widget &&
      typeset -g __LMLINE_ZSH_HISTORY_BOUND_KEY=$LMLINE_KEY_HISTORY_SEARCH
  fi
fi

__lmline_zsh_sync_async_notify_hook

if ! builtin whence 'lmline-bindings' >/dev/null; then
  function 'lmline-bindings' {
    emulate -L zsh
    unsetopt xtrace
    local LC_ALL=C map line found=0
    local pattern='^("([^"\\]|\\.)+"(-"([^"\\]|\\.)+")?) (lmline-zsh-(generate|rewrite|next|prev|explain|fix|clip|history-search)-widget)$'
    for map in "${(@f)$(builtin bindkey -l)}"; do
      [[ $map != *[![:print:]]* ]] || continue
      for line in "${(@f)$(builtin bindkey -M "$map")}"; do
        [[ $line =~ $pattern && $line != *[![:print:]]* ]] || continue
        builtin print -r -- "$map $line"
        found=1
      done
    done
    (( found )) || builtin print -r -- 'No lmline widget bindings found.'
  }
fi
