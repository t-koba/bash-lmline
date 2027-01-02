#!/usr/bin/env bash

# Caller-provided globals are set at runtime before this module is sourced;
# ShellCheck cannot see those assignments. Suppress only in this module.
# shellcheck disable=SC2154


# Minimal config loading helpers for lmline. This file is meant to be sourced.

__lmline_validate_opencode_go() {
  case "$1" in 0|1) return 0 ;; esac
  printf '%s: invalid LMLINE_OPENCODE_GO (expected 0 or 1)\n' "${__lmline_program_name:-lmline}" >&2
  return 2
}

# mktemp reads a dash-leading template as options and a bare relative template
# as a path below the current directory. Return a safe operand root without
# changing the caller's TMPDIR: absolute values stay as they are, relative ones
# (including dash-leading names) get an explicit "./" prefix.
__lmline_tmp_root() {
  local root=${TMPDIR:-/tmp}
  [[ $root == /* ]] || root=./$root
  printf '%s\n' "$root"
}

# Body-free residual-transport guard for hash boundaries. Fails closed when
# modern BASH_FUNC_*%% or exact legacy "() {" records remain in the environment
# inherited by the next hash child, including malformed names and protected
# same-name collisions. Reads values only into non-exported scratch, never
# evaluates or emits them. TEXT=()example remains ordinary data. Callers that
# already unexported live functions call only this cheap check; direct
# unsanitized sites call __lmline_prepare_hash_environment instead.
__lmline_check_no_function_transport() (
  [[ -o posix ]] || POSIXLY_CORRECT=1 || exit 1
  set +x
  unset -f command || exit 1
  command builtin local entry name_part value found
  command builtin export -n entry name_part value found || exit 1
  # Scan a pipe-owned NUL stream without changing caller stdin or using
  # descriptor redirections across the Bash 4.2+ range.
  set -o pipefail
  found=$(command /usr/bin/env -0 | {
    found=0
    while IFS= command builtin read -r -d '' entry; do
      if [[ $entry == *=* ]]; then
        name_part=${entry%%=*}
        value=${entry#*=}
        if [[ $name_part == BASH_FUNC_*%% || ${value:0:4} == '() {' ]]; then
          found=1
        fi
      fi
    done
    command builtin printf '%s' "$found"
  }) || exit 1
  [[ $found == 0 ]]
)

__lmline_unexport_function_impl() {
  local name=$1
  # A caller can shadow the special builtins used for unexporting. These
  # shadows are not needed in the private hash scope; removing them lets the
  # real builtin clear the record while keeping the live function defined.
  unset -f command builtin export 2>/dev/null || :
  case $name in
    command|builtin|export)
      # Legacy Bash can retain an exported variable record after unset -f.
      command builtin export -n -- "$name" 2>/dev/null || :
      return 0
      ;;
  esac
  command builtin export -nf -- "$name" 2>/dev/null && return 0
  # Bash 4.2 can still retain legacy records for exported functions named
  # after special builtins. A plain identifier that is a live function may
  # be removed in this private scope; malformed inherited names still fail
  # closed.
  [[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  \declare -F -- "$name" >/dev/null 2>&1 || return 1
  unset -f -- "$name" 2>/dev/null
}

__lmline_unexport_functions_list() {
  local remaining=$1 name
  while [[ -n $remaining ]]; do
    name=${remaining%%$'\n'*}
    if [[ $remaining == *$'\n'* ]]; then
      remaining=${remaining#*$'\n'}
    else
      remaining=
    fi
    [[ -n $name ]] || continue
    __lmline_unexport_function "$name" 2>/dev/null || return 1
  done
}

# Private to the caller's subshell. POSIX mode makes the special builtin
# take precedence over caller function overrides. An already-POSIX shell
# needs no assignment to its possibly readonly POSIXLY_CORRECT.
__lmline_unexport_all_exported() {
  __lmline_unexport_function() { __lmline_unexport_function_impl "$@"; }
  local functions_remaining
  functions_remaining=$(__lmline_collect_exported_functions 2>/dev/null) || return 1
  __lmline_unexport_functions() { __lmline_unexport_functions_list "$functions_remaining"; }
  if [[ -o posix ]]; then
    __lmline_unexport_functions || return 1
  else
    __lmline_in_posix_mode __lmline_unexport_functions || return 1
  fi
}

# A positional prefix assignment to a function is exported to commands that
# function runs on some legacy Bash versions. Enable POSIX mode with an option
# instead, so the mode cannot leak into the hash subprocess environment.
__lmline_in_posix_mode() {
  local status
  if [[ -o posix ]]; then
    "$@"
    return $?
  fi
  set -o posix || return 1
  "$@"
  status=$?
  set +o posix || return 1
  return "$status"
}

# Direct unsanitized hash sites call this only inside a private subshell.
# Unexport live functions without changing caller state or command resolution,
# then reject residual modern/legacy transport (including malformed names).
# Protected Bash never imports inherited bodies; even a live same-name function
# cannot erase its raw record. Ordinary Bash can also retain malformed or
# legacy records. Common hash consumers keep their one-time caller scrub and
# call only __lmline_check_no_function_transport via __lmline_hash_stdin.
__lmline_prepare_hash_environment() {
  local name functions_remaining boundary_dir
  # Startup and standalone config/sandbox hashes run before policy is loaded.
  # Load names-only collectors privately too; context-only callers must not
  # gain policy functions as a side effect of computing an identity.
  if ! (
    [[ -o posix ]] || POSIXLY_CORRECT=1 || exit 1
    unset -f command || exit 1
    command builtin declare -F __lmline_collect_exported_functions
  ) >/dev/null 2>&1; then
    boundary_dir=${BASH_SOURCE[0]%/*}
    [[ $boundary_dir != "${BASH_SOURCE[0]}" ]] || boundary_dir=.
    # shellcheck source=lmline/validation-boundary.bash
    source "$boundary_dir/validation-boundary.bash" || return 1
  fi
  if [[ -o privileged ]]; then
    functions_remaining=$(__lmline_collect_shell_functions 2>/dev/null) || return 1
  else
    functions_remaining=$(__lmline_collect_exported_functions 2>/dev/null) || return 1
  fi
  __lmline_unexport_function() { __lmline_unexport_function_impl "$@"; }
  __lmline_unexport_functions() { __lmline_unexport_functions_list "$functions_remaining"; }
  if [[ -o posix ]]; then
    __lmline_unexport_functions || return 1
  else
    __lmline_in_posix_mode __lmline_unexport_functions || return 1
  fi
  __lmline_check_no_function_transport || return 1
}

# Body helpers assume the prepared hash boundary; callers establish it once
# in their own subshell.
__lmline_settings_cksum_body() {
  cksum
}

# Set the caller's local root only when it adds a second search location.
__lmline_find_project_root() {
  root=$(command git rev-parse --show-toplevel 2>/dev/null) || root=
  if [[ -n $root && $root -ef $PWD ]]; then root=; fi
}

# Hash the project files the last load actually applied. The recorded gate
# comes first so a shell that did not apply project files never discovers them,
# even when a project file itself turned consent off after being loaded.
__lmline_project_cksum_body() {
  if [[ "${__LMLINE_PROJECT_FILES_APPLIED:-0}" != 1 ]]; then
    printf 'no-project-config\n'
    return 0
  fi
  local root=${1-}
  local -a files=()
  if (( $# == 0 )); then __lmline_find_project_root; fi
  [[ -n "$root" && -f "$root/.lmline.bash" ]] && files+=("$root/.lmline.bash")
  [[ -f "$PWD/.lmline.bash" ]] && files+=("$PWD/.lmline.bash")
  if (( ${#files[@]} == 0 )); then
    printf 'no-project-file\n'
    return 0
  fi
  # A single cksum preserves file boundaries and reports any read error.
  cksum "${files[@]}"
}

# Public standalone helpers keep their original interface for init.bash
# priming, load completion and tests; each prepares the boundary once.
__lmline_settings_cksum() (
  __lmline_prepare_hash_environment || return 1
  __lmline_settings_cksum_body
)

__lmline_project_cksum() (
  # A shell that recorded no applied project files has a constant identity, so
  # decide it before paying for the hash boundary.
  if [[ "${__LMLINE_PROJECT_FILES_APPLIED:-0}" != 1 ]]; then
    __lmline_project_cksum_body
    return 0
  fi
  __lmline_prepare_hash_environment || exit 1
  __lmline_project_cksum_body "$@"
)

# One boundary for both reload checksums, emitted as "settings<TAB>project".
# A missing settings file leaves the first field empty (the reload helper maps
# that to no-settings-file); a failed settings hash makes the caller reload
# conservatively. A failed project hash leaves the second field empty without
# hiding a genuine settings change.
__lmline_reload_cksums() (
  local settings_file=${1-} settings_sum='' project_sum=''
  # Hash only what can vary: a missing settings file and a shell without
  # applied project files have a constant identity, so they need no boundary.
  if [[ -f "$settings_file" || "${__LMLINE_PROJECT_FILES_APPLIED:-0}" == 1 ]]; then
    __lmline_prepare_hash_environment || exit 1
  fi
  if [[ -f "$settings_file" ]]; then
    settings_sum=$(__lmline_settings_cksum_body <"$settings_file") || exit 1
    [[ -n "$settings_sum" ]] || exit 1
  fi
  project_sum=$(__lmline_project_cksum_body 2>/dev/null) || project_sum=
  printf '%s\t%s\n' "$settings_sum" "$project_sum"
)

__lmline_quote_single() {
  local value=$1
  printf "'%s'" "${value//\'/\'\\\'\'}"
}

# An output variable avoids a command substitution in the config loader; callers
# without one keep the original stdout form.
__lmline_parse_export_value() {
  local raw=$1 output_var=${2-} parsed
  case "$raw" in
    \'*\')
      parsed=${raw#\'}
      parsed=${parsed%\'}
      parsed=${parsed//\'\\\'\'/\'}
      ;;
    \"*\")
      return 1
      ;;
    *[\`\$\<\>\|\&\;\(\)\{\}[:space:]]*)
      return 1
      ;;
    *)
      parsed=$raw
      ;;
  esac
  if [[ -n "$output_var" ]]; then
    printf -v "$output_var" '%s' "$parsed"
  else
    printf '%s\n' "$parsed"
  fi
}

# Compare the literal scheme and authority, not a URL prefix. A path or
# query update can keep the key; an ambiguous authority cannot.
__lmline_same_destination() {
  local origin='^[^:]+://[^/?#]+' previous
  [[ $1 =~ $origin ]] || return 1
  previous=${BASH_REMATCH[0]}
  [[ $2 =~ $origin && ${BASH_REMATCH[0]} == "$previous" ]]
}

__lmline_load_export_file() {
  local file=$1 line key raw value file_keys='' project_owner=${3-}
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == export\ LMLINE_* ]] || continue
    line=${line#export }
    key=${line%%=*}
    raw=${line#*=}
    [[ "$key" =~ ^LMLINE_[A-Z0-9_]+$ && "$line" == *=* ]] || continue
    # Config files cannot relocate settings; project files cannot set their gate.
    [[ $key != LMLINE_CONFIG_DIR ]] || continue
    if [[ ${2-} == project && $key == LMLINE_PROJECT_CONFIG ]]; then
      continue
    fi
    __lmline_parse_export_value "$raw" value || continue
    printf -v "$key" '%s' "$value"
    export "${key?}"
    file_keys+="$key"$'\n'
  done <"$file" || return 1
  # A project declaring a destination must opt in to its credential in
  # the same file. Track implicit clears like explicit empty assignments
  # so leaving the project restores the previous configuration.
  if [[ ${2-} == project ]]; then
    if __lmline_key_in_list "$file_keys" LMLINE_BASE_URL &&
      ! __lmline_key_in_list "$file_keys" LMLINE_MODELS_URL; then
      export LMLINE_MODELS_URL=''
      file_keys+=$'LMLINE_MODELS_URL\n'
    fi
    if __lmline_key_in_list "$file_keys" LMLINE_MODELS_URL &&
      ! __lmline_key_in_list "$file_keys" LMLINE_API_KEY_FILE; then
      export LMLINE_API_KEY_FILE=''
      file_keys+=$'LMLINE_API_KEY_FILE\n'
    fi
    # Keep file provenance for the effective route and credential. A later
    # key-only file cannot silently replace a key paired with another route.
    if __lmline_key_in_list "$file_keys" LMLINE_BASE_URL; then
      __LMLINE_PROJECT_BASE_OWNER=$project_owner
    fi
    if __lmline_key_in_list "$file_keys" LMLINE_MODELS_URL; then
      __LMLINE_PROJECT_MODELS_OWNER=$project_owner
    fi
    if __lmline_key_in_list "$file_keys" LMLINE_API_KEY_FILE; then
      __LMLINE_PROJECT_KEY_OWNER=$project_owner
    fi
  fi
  __LMLINE_LOAD_KEYS+="$file_keys"
}

# Reload bookkeeping: which settings the loaded files define, so a later
# reload can drop values the files no longer contain (config unset, profile
# switches, file removal) instead of leaving them stale in long-lived
# shells. Key lists are newline-delimited strings (safe under set -u on
# bash 4.2); per-key values live in double-underscore variables that config
# files cannot define, so project files can neither observe nor corrupt them.
: "${__LMLINE_ENV_BASELINE_SET:=0}"
: "${__LMLINE_ENV_BASELINE_KEYS:=}"
: "${__LMLINE_FILE_KEYS:=}"
: "${__LMLINE_LOAD_KEYS:=}"

__lmline_key_in_list() {
  [[ $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]
}

# Snapshot user-owned LMLINE_* values once per process, before file values
# are applied, so reloads can restore them when files stop defining a key.
__lmline_capture_env_baseline() {
  if (( __LMLINE_ENV_BASELINE_SET )); then
    return 0
  fi
  __LMLINE_ENV_BASELINE_SET=1
  local k IFS=$' \t\n'
  __LMLINE_ENV_EXPORTS=
  # Bash before 4.4 lacks the attribute expansion. Query names only once.
  if (( BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4 )); then
    __LMLINE_ENV_EXPORTS=$(compgen -e LMLINE_) || __LMLINE_ENV_EXPORTS=
  fi
  for k in "${!LMLINE_@}"; do
    [[ "$k" =~ ^LMLINE_[A-Z0-9_]+$ && ${!k+x} ]] || continue
    if (( BASH_VERSINFO[0] > 4 || BASH_VERSINFO[1] >= 4 )) && [[ ${!k@a} == *x* ]]; then
      __LMLINE_ENV_EXPORTS+="$k"$'\n'
    fi
    __LMLINE_ENV_BASELINE_KEYS+="$k"$'\n'
    printf -v "__LMLINE_ENV_BASELINE_$k" '%s' "${!k}"
  done
}

# Track caller consent separately from file-applied values. User settings may
# override it; project files cannot own the gate that decides whether they load.
__lmline_init_project_config_consent() {
  local base
  [[ ${__LMLINE_PROJECT_CONFIG_CALLER_SET+x} ]] && return 0
  if __lmline_key_in_list "$__LMLINE_ENV_BASELINE_KEYS" LMLINE_PROJECT_CONFIG; then
    base=__LMLINE_ENV_BASELINE_LMLINE_PROJECT_CONFIG
    __LMLINE_PROJECT_CONFIG_CALLER_SET=1
    __LMLINE_PROJECT_CONFIG_CALLER_VALUE=${!base}
    if __lmline_key_in_list "$__LMLINE_ENV_EXPORTS" LMLINE_PROJECT_CONFIG; then
      __LMLINE_PROJECT_CONFIG_CALLER_EXPORTED=1
    else
      __LMLINE_PROJECT_CONFIG_CALLER_EXPORTED=0
    fi
  else
    __LMLINE_PROJECT_CONFIG_CALLER_SET=0
    __LMLINE_PROJECT_CONFIG_CALLER_VALUE=
    __LMLINE_PROJECT_CONFIG_CALLER_EXPORTED=0
  fi
}

# Refresh consent only when the live value is not an unchanged settings-file
# value; this keeps user-settings precedence while ignoring stale file values.
__lmline_sync_project_config_consent() {
  local exported_names export_name
  __lmline_capture_env_baseline
  __lmline_init_project_config_consent
  if __lmline_key_in_list "$__LMLINE_FILE_KEYS" LMLINE_PROJECT_CONFIG &&
     [[ ${LMLINE_PROJECT_CONFIG+x} && "$LMLINE_PROJECT_CONFIG" == "${__LMLINE_FILESTAMP_LMLINE_PROJECT_CONFIG-}" ]]; then
    return 0
  fi
  if [[ ${LMLINE_PROJECT_CONFIG+x} ]]; then
    __LMLINE_PROJECT_CONFIG_CALLER_SET=1
    __LMLINE_PROJECT_CONFIG_CALLER_VALUE=$LMLINE_PROJECT_CONFIG
    __LMLINE_PROJECT_CONFIG_CALLER_EXPORTED=0
    exported_names=$(compgen -e LMLINE_PROJECT_CONFIG) || exported_names=
    while IFS= read -r export_name; do
      if [[ $export_name == LMLINE_PROJECT_CONFIG ]]; then
        __LMLINE_PROJECT_CONFIG_CALLER_EXPORTED=1
        break
      fi
    done <<<"$exported_names"
  else
    __LMLINE_PROJECT_CONFIG_CALLER_SET=0
    __LMLINE_PROJECT_CONFIG_CALLER_VALUE=
    __LMLINE_PROJECT_CONFIG_CALLER_EXPORTED=0
  fi
}

__lmline_restore_project_config_caller() {
  if [[ ${__LMLINE_PROJECT_CONFIG_CALLER_SET:-0} == 1 ]]; then
    printf -v LMLINE_PROJECT_CONFIG '%s' "${__LMLINE_PROJECT_CONFIG_CALLER_VALUE-}"
    if [[ ${__LMLINE_PROJECT_CONFIG_CALLER_EXPORTED:-0} == 1 ]]; then
      builtin export LMLINE_PROJECT_CONFIG
    else
      builtin export -n LMLINE_PROJECT_CONFIG
    fi
  else
    unset LMLINE_PROJECT_CONFIG
  fi
}

# Drop values the current files no longer define. A previously file-owned key
# missing now is restored to its pre-file environment value (or unset) --
# but only while it still holds the value the files set, so intentional user
# changes made meanwhile are never cleared.
__lmline_reconcile_config_load() {
  local old_keys=$__LMLINE_FILE_KEYS new_keys='' k cur stamp ref base
  local IFS=$'\n'
  if [[ -n "$__LMLINE_LOAD_KEYS" ]]; then
    local -A seen_keys=()
    # Loaders append only validated LMLINE_* names, so split on newlines here.
    # shellcheck disable=SC2086
    for k in $__LMLINE_LOAD_KEYS; do
      [[ -n "$k" ]] || continue
      if [[ -n "${seen_keys[$k]-}" ]]; then
        continue
      fi
      seen_keys[$k]=1
      new_keys+="$k"$'\n'
    done
    new_keys=${new_keys%$'\n'}
  fi
  for k in $old_keys; do
    [[ -n "$k" ]] || continue
    if __lmline_key_in_list "$new_keys" "$k"; then
      continue
    fi
    if [[ $k == LMLINE_PROJECT_CONFIG ]]; then
      __lmline_restore_project_config_caller
      unset "__LMLINE_FILESTAMP_$k"
      continue
    fi
    ref=__LMLINE_FILESTAMP_$k
    cur=${!k-}
    stamp=${!ref-}
    if [[ ${!k+x} && "$cur" == "$stamp" ]]; then
      if __lmline_key_in_list "$__LMLINE_ENV_BASELINE_KEYS" "$k"; then
        base=__LMLINE_ENV_BASELINE_$k
        printf -v "$k" '%s' "${!base}"
        if __lmline_key_in_list "$__LMLINE_ENV_EXPORTS" "$k"; then
          builtin export "${k?}"
        else
          builtin export -n "${k?}"
        fi
      else
        unset "$k"
      fi
    fi
    unset "__LMLINE_FILESTAMP_$k"
  done
  __LMLINE_FILE_KEYS=$new_keys
  for k in $new_keys; do
    [[ -n "$k" ]] || continue
    printf -v "__LMLINE_FILESTAMP_$k" '%s' "${!k-}"
  done
}

# Load the shared renderer lazily when the CLI provides it; config can also
# run before context.bash, so callers without that loader fail safely.
__lmline_safe_path_display() {
  local path=${1-}
  if ! declare -F __lmline_display_field >/dev/null 2>&1; then
    declare -F __lmline_load_display_support >/dev/null 2>&1 || return 1
    __lmline_load_display_support >/dev/null 2>&1 || return 1
  fi
  __lmline_display_field "$path" 2>/dev/null
}

# Portable mutual exclusion for config-dir writes. mkdir is atomic on POSIX
# filesystems and macOS has no flock(1), so a lock directory is used instead.
# Stale locks require manual removal with all writers stopped: checking a PID
# then deleting can erase a successor. BASHPID distinguishes subshells because
# $$ remains the parent shell PID there. LMLINE_NO_LOCK=1 disables locking entirely
# (for filesystems where mkdir atomicity is unreliable, e.g. some NFS mounts).
__lmline_lock_acquire() {
  local lockdir=$1 timeout=${2:-5} tries i=0 display_path
  [[ "${LMLINE_NO_LOCK:-0}" == 1 ]] && return 0
  tries=$(( timeout * 10 ))
  if ! mkdir -p "${lockdir%/*}" 2>/dev/null; then
    display_path=$(__lmline_safe_path_display "${lockdir%/*}") || display_path='[unavailable]'
    printf 'lmline: could not create config directory: %s\n' "$display_path" >&2
    return 1
  fi
  while :; do
    if mkdir "$lockdir" 2>/dev/null; then
      # Private mode is hardening, not a lock precondition: some filesystems
      # reject chmod even though the freshly created directory is writable.
      chmod 700 "$lockdir" 2>/dev/null || true
      __lmline_lock_owner=$BASHPID
      # Only the first claimant may create the owner record.
      if (set -o noclobber; printf '%s\n' "$__lmline_lock_owner" >"$lockdir/pid") 2>/dev/null; then
        return 0
      fi
      # Do not strand a directory that no process can own or release.
      rmdir "$lockdir" 2>/dev/null || true
    fi
    if (( ++i >= tries )); then
      display_path=$(__lmline_safe_path_display "$lockdir") || display_path='[unavailable]'
      printf 'lmline: config is locked by another lmline process (remove %s only after stopping all writers if stale)\n' "$display_path" >&2
      return 1
    fi
    sleep 0.1
  done
}

# Releases only a lock owned by this process. A stale holder whose lock was
# stolen must not delete the thief's replacement directory.
__lmline_lock_release() {
  local lockdir=${1-} phase=${2:-direct} cur display_path
  [[ "${LMLINE_NO_LOCK:-0}" == 1 ]] && return 0
  [[ -n "$lockdir" ]] || return 0
  [[ -d "$lockdir" ]] || return 0
  cur=$(cat "$lockdir/pid" 2>/dev/null) || cur=
  case $cur in *[!0123456789]*) cur= ;; esac
  if [[ "$cur" != "$BASHPID" ]]; then
    case $phase in explicit|exit-cleanup) ;; *) phase=direct ;; esac
    display_path=$(__lmline_safe_path_display "$lockdir") || display_path='[unavailable]'
    printf 'lmline: lock %s is not owned by this process (owner %s holder %s acquired %s); release phase %s; leaving it intact\n' \
      "$display_path" "$BASHPID" "${cur:-unknown}" "${__lmline_lock_owner:-unknown}" "$phase" >&2
    return 0
  fi
  rm -rf "$lockdir"
}

# Refuse spellings that re-enter a named component with "." or "..", such as
# "<link>/.", "<link>/./" or "<link>/../target": those resolve a symlink
# before [[ -L ]] can see it. Leading "./" and "../" prefixes, empty
# components and absolute paths stay usable; on macOS /tmp itself is a
# symlink, so checking every component would reject legitimate paths.
__lmline_path_has_traversal_after_component() {
  local path=$1 component named=0
  local -a components
  IFS=/ read -r -a components <<<"$path"
  for component in "${components[@]}"; do
    [[ -n $component ]] || continue
    if [[ $component == . || $component == .. ]]; then
      (( named )) && return 0
    else
      named=1
    fi
  done
  return 1
}

# Establish a real, user-owned directory with private permissions before it
# receives private data. Callers add their own policy (path emptiness, symlink
# refusal) around this shared mechanism.
__lmline_private_dir_ready() {
  local dir=$1 permissions previous_umask mkdir_status=0
  [[ -n "$dir" ]] || return 1
  __lmline_path_has_traversal_after_component "$dir" && return 1
  # Callers check symlinks before this point, and a trailing slash resolves a
  # symlink before [[ -L ]] can see it. Normalize here so chmod and stat never
  # operate on a symlink path, whatever form the caller supplied.
  while [[ $dir == */ && $dir != / ]]; do
    dir=${dir%/}
  done
  # Skip the external mkdir on warm writes, but retain a shell-function
  # override. Set and restore umask in this shell so a non-exported override
  # still sees the private mask for every component mkdir creates.
  if builtin declare -F mkdir >/dev/null 2>&1 || [[ ! -d "$dir" ]]; then
    previous_umask=$(umask) || return 1
    umask 077
    mkdir -p "$dir" 2>/dev/null || mkdir_status=1
    umask "$previous_umask"
    (( mkdir_status == 0 )) || return 1
  fi
  [[ -d "$dir" && -O "$dir" ]] || return 1
  chmod 700 "$dir" 2>/dev/null || return 1
  # Check the destination itself, including when the path ends in a symlink.
  permissions=$(stat -c %a "$dir/." 2>/dev/null || stat -f %Lp "$dir/." 2>/dev/null) || return 1
  [[ $permissions =~ ^0?700$ ]]
}

__lmline_init_dirs() {
  local dir=$1
  : "${LMLINE_DEFAULTS_DIR:=$dir/defaults}"
  : "${LMLINE_USER_RULES_DIR:=${LMLINE_CONFIG_DIR:-$HOME/.config/lmline}}"
}

# Loads the full config hierarchy in precedence order: persistent settings,
# then project config from the Git root, then project config from $PWD.
# All entry points (CLI, engine, bash/zsh init) share this single loader.
# Project files are only read when LMLINE_PROJECT_CONFIG is enabled in user
# settings or the caller environment (off by default); project files cannot
# set the gate. Reconcile settings before checking consent so removing the
# opt-in also drops stale project-owned values.
__lmline_load_all_config() {
  local config_dir=${LMLINE_CONFIG_DIR:-$HOME/.config/lmline} root key_mismatch=0
  __lmline_capture_env_baseline
  __lmline_sync_project_config_consent
  __lmline_restore_project_config_caller
  __LMLINE_LOAD_KEYS=
  __lmline_load_export_file "$config_dir/settings.bash"
  __lmline_reconcile_config_load
  __LMLINE_PROJECT_FILES_APPLIED=0
  __LMLINE_PROJECT_CKSUM=no-project-config
  if [[ "${LMLINE_PROJECT_CONFIG:-0}" == 1 ]]; then
    __LMLINE_PROJECT_FILES_APPLIED=1
    __LMLINE_PROJECT_BASE_OWNER=none
    __LMLINE_PROJECT_MODELS_OWNER=none
    __LMLINE_PROJECT_KEY_OWNER=none
    # Hash the bytes about to be applied, not a later read of the files: an
    # atomic save between load and hash must stay detectable on the next call.
    __lmline_find_project_root
    __LMLINE_PROJECT_CKSUM=$(__lmline_project_cksum "$root" 2>/dev/null) || __LMLINE_PROJECT_CKSUM=
    if [[ -n $root ]]; then
      __lmline_load_export_file "$root/.lmline.bash" project root
    fi
    __lmline_load_export_file "$PWD/.lmline.bash" project pwd
    # One API key is shared by inference and catalog requests; it must be
    # paired with every project file that owns an effective destination.
    if [[ -n ${LMLINE_API_KEY_FILE-} ]]; then
      if [[ $__LMLINE_PROJECT_BASE_OWNER != none &&
            $__LMLINE_PROJECT_KEY_OWNER != "$__LMLINE_PROJECT_BASE_OWNER" ]] ||
         [[ $__LMLINE_PROJECT_MODELS_OWNER != none &&
            $__LMLINE_PROJECT_KEY_OWNER != "$__LMLINE_PROJECT_MODELS_OWNER" ]]; then
        key_mismatch=1
      fi
    fi
    if ((key_mismatch)); then
      export LMLINE_API_KEY_FILE=''
    fi
    __lmline_reconcile_config_load
  fi
  # Widget settings are not the environment of the next standalone CLI.
  # In particular, after cd that CLI must not inherit a previous project's URL.
  if [[ ${__LMLINE_WIDGET_SHELL-} == 1 ]]; then
    if [[ -n $__LMLINE_FILE_KEYS ]]; then
      local IFS=$'\n'
      # Only validated names, delimited by newlines.
      # shellcheck disable=SC2086
      builtin export -n ${__LMLINE_FILE_KEYS?}
    fi
    __lmline_widget_defaults
  fi
  # Record the directory whose project files were just applied. The reload
  # helper compares it so a cd into another project forces re-evaluation
  # even when the user settings file is unchanged.
  __LMLINE_CONFIG_PWD=$PWD
  return 0
}

# Re-reads settings.bash and any applicable project files when their content
# changed on disk since the last load, so edits take effect without restarting
# the shell.
# Content identity (not second-precision mtimes) catches atomic replacements
# made within the same second. Widgets call this before routing; config_dir
# must come from the caller because LMLINE_CONFIG_DIR is not exported by the
# shell integrations.
__lmline_reload_settings_if_changed() {
  local config_dir=${1:-${LMLINE_CONFIG_DIR:-$HOME/.config/lmline}} file __lmline_sums sum project_sum project_config_changed=1 project_config_enabled=0 consent_stamp
  __lmline_sync_project_config_consent
  [[ ${LMLINE_PROJECT_CONFIG:-0} == 1 ]] && project_config_enabled=1
  [[ $project_config_enabled == "${__LMLINE_PROJECT_FILES_APPLIED:-0}" ]] && project_config_changed=0
  if __lmline_key_in_list "$__LMLINE_FILE_KEYS" LMLINE_PROJECT_CONFIG; then
    consent_stamp=${__LMLINE_FILESTAMP_LMLINE_PROJECT_CONFIG-}
    if [[ ! ${LMLINE_PROJECT_CONFIG+x} || "$LMLINE_PROJECT_CONFIG" != "$consent_stamp" ]]; then
      project_config_changed=1
    fi
  fi
  file=$config_dir/settings.bash
  sum='' project_sum=no-project-config
  if [[ -f $file || ${__LMLINE_PROJECT_FILES_APPLIED:-0} == 1 ]]; then
    __lmline_sums=$(__lmline_reload_cksums "$file" 2>/dev/null) || __lmline_sums=
    sum=${__lmline_sums%%$'\t'*}
    project_sum=${__lmline_sums#*$'\t'}
  fi
  if [[ -f "$file" ]]; then
    if [[ -z "$sum" ]]; then
      # Without a content identity, do not assume the file is unchanged:
      # reload safely, then invalidate the old sum so recovery cannot trust it.
      __lmline_load_all_config
      __LMLINE_SETTINGS_CKSUM=
      return 0
    fi
  else
    # A deleted file is also a change: reload so file-owned values are dropped.
    sum="no-settings-file"
  fi
  if [[ "$sum" == "${__LMLINE_SETTINGS_CKSUM:-}" &&
        -n "$project_sum" && "$project_sum" == "${__LMLINE_PROJECT_CKSUM-}" &&
        "$PWD" == "${__LMLINE_CONFIG_PWD-}" &&
        $project_config_changed == 0 ]]; then
    return 0
  fi
  __LMLINE_SETTINGS_CKSUM=$sum
  __lmline_load_all_config
  return 0
}

__lmline_normalize_nonnegative_decimal() {
  local LC_ALL=C value=${1-}
  [[ $value =~ ^[0-9]+$ ]] || return 1
  value=${value#"${value%%[!0]*}"}
  printf '%s\n' "${value:-0}"
}

__lmline_decimal_gt() {
  local LC_ALL=C left=$1 right=$2
  (( ${#left} > ${#right} )) && return 0
  (( ${#left} < ${#right} )) && return 1
  # Inputs are canonical ASCII decimals; compare equal-length strings in C
  # locale so the result cannot overflow Bash arithmetic.
  # shellcheck disable=SC2071
  if [[ "$left" > "$right" ]]; then
    return 0
  fi
  return 1
}

__lmline_clamp_int() {
  local name=$1 default=$2 max=${3:-0} allow_zero=${4:-0} value pattern='^[1-9][0-9]*$' LC_ALL=C
  [[ "$allow_zero" == 1 ]] && pattern='^[0-9]+$'
  value=${!name-}
  if [[ ! "$value" =~ $pattern ]]; then
    value=$default
  else
    if [[ "$allow_zero" == 1 ]]; then
      # Bash reads leading zeros as octal, so canonicalize accepted decimals
      # before any arithmetic: 010 becomes 10 and 08 becomes 8.
      value=${value#"${value%%[!0]*}"}
      [[ -z "$value" ]] && value=0
    fi
    # Compare decimals as strings so arbitrarily long inputs cannot wrap
    # Bash arithmetic and miss the bound.
    local max_norm=$max
    max_norm=${max_norm#"${max_norm%%[!0]*}"}
    [[ -z "$max_norm" ]] && max_norm=0
    if [[ "$max_norm" != 0 ]]; then
      __lmline_decimal_gt "$value" "$max_norm" && value=$max_norm
    elif __lmline_decimal_gt "$value" 9223372036854775807; then
      # Unbounded settings must still fit Bash arithmetic; anything larger
      # falls back to the existing default instead of erroring or wrapping.
      value=$default
    fi
  fi
  printf -v "$name" '%s' "$value"
}

__lmline_report_data_file_error() {
  local label=$1 reason=$2 path=$3 raw=${4:-0} display_path
  if (( raw )); then
    display_path=$path
  else
    display_path=$(__lmline_safe_path_display "$path") || display_path='[unavailable]'
  fi
  printf 'lmline: %s %s: %s\n' "$label" "$reason" "$display_path" >&2
}

__lmline_resolve_data_file() {
  local label=$1 explicit=$2 user_file=$3 default_file=$4 raw=${5:-0} outvar=${6:-} path
  if [[ -n "$explicit" ]]; then
    [[ -r "$explicit" ]] || {
      __lmline_report_data_file_error "$label" 'file is not readable' "$explicit" "$raw"
      return 1
    }
    if [[ -n "$outvar" ]]; then
      printf -v "$outvar" '%s' "$explicit"
    else
      printf '%s\n' "$explicit"
    fi
    return 0
  fi
  for path in "$user_file" "$default_file"; do
    [[ -e "$path" ]] || continue
    [[ -r "$path" ]] || {
      __lmline_report_data_file_error "$label" 'file is not readable' "$path" "$raw"
      return 1
    }
    if [[ -n "$outvar" ]]; then
      printf -v "$outvar" '%s' "$path"
    else
      printf '%s\n' "$path"
    fi
    return 0
  done
  __lmline_report_data_file_error "$label" 'default file is missing or unreadable' "$default_file" "$raw"
  return 1
}

__lmline_clipboard_provider_file() {
  __lmline_resolve_data_file clipboard_providers \
    "${LMLINE_CLIPBOARD_PROVIDERS_FILE:-}" \
    "$LMLINE_USER_RULES_DIR/clipboard_providers.tsv" \
    "$LMLINE_DEFAULTS_DIR/clipboard_providers.tsv"
}

__lmline_clipboard_provider_names() {
  local file
  file=$(__lmline_clipboard_provider_file) || return 1
  # Match Bash's IFS-tab splitting: ignore empty columns but retain spaces.
  awk 'BEGIN { FS = sprintf("%c", 9) }
    $0 == "" || /^#/ { next }
    {
      i = 1
      while (i <= NF && $i == "") i++
      if (i > NF) next
      name = $i
      i++
      while (i <= NF && $i == "") i++
      if (i <= NF) print name
    }' <"$file"
}

__lmline_read_list_file() {
  local file=${1-} outvar=${2-} line content=""
  if [[ -n "$file" && -r "$file" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      line=${line%%#*}
      line=${line#"${line%%[![:space:]]*}"}
      line=${line%"${line##*[![:space:]]}"}
      [[ -n "$line" ]] && content+="$line"$'\n'
    done <"$file"
  fi
  # The final predicate is a filter, not a read result. A file ending in a
  # comment or blank line must still report a complete, successful scan.
  if [[ -n "$outvar" ]]; then
    printf -v "$outvar" '%s' "${content%$'\n'}"
  elif [[ -n "$content" ]]; then
    printf '%s\n' "${content%$'\n'}"
  fi
  return 0
}
