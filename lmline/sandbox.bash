#!/usr/bin/env bash

# Execution backends and microsandbox CLI integration.

if ! declare -F __lmline_prepare_hash_environment >/dev/null 2>&1; then
  # shellcheck source=lmline/config.bash
  source "${BASH_SOURCE[0]%/*}/config.bash"
fi

: "${LMLINE_EXEC_BACKEND:=auto}"
: "${LMLINE_MICROSANDBOX_COMMAND:=msb}"
: "${LMLINE_MICROSANDBOX_IMAGE:=debian}"
: "${LMLINE_MICROSANDBOX_MEMORY:=512M}"
: "${LMLINE_MICROSANDBOX_CPUS:=1}"
: "${LMLINE_MICROSANDBOX_NAME:=}"
: "${LMLINE_MICROSANDBOX_WORKDIR:=/workspace}"
: "${LMLINE_MICROSANDBOX_WORKSPACE_MODE:=readonly}"
: "${LMLINE_MICROSANDBOX_SETUP_TIMEOUT:=30}"
: "${LMLINE_MICROSANDBOX_REQUIRED_COMMANDS:=}"

__lmline_exec_backend_setting() {
  case "${LMLINE_EXEC_BACKEND:-auto}" in
    auto|local|microsandbox|off) printf '%s\n' "${LMLINE_EXEC_BACKEND:-auto}" ;;
    *) printf 'invalid\n'; return 1 ;;
  esac
}

__lmline_microsandbox_command_path() {
  local command_name=${LMLINE_MICROSANDBOX_COMMAND:-msb}
  [[ -n "$command_name" ]] || return 1
  command -v "$command_name" 2>/dev/null
}

__lmline_microsandbox_available() {
  __lmline_microsandbox_command_path >/dev/null 2>&1
}

__lmline_select_exec_backend() {
  local setting
  if ! setting=$(__lmline_exec_backend_setting); then
    printf 'invalid\n'
    return 1
  fi
  case "$setting" in
    off)
      printf 'off\n'
      return 1
      ;;
    local)
      printf 'local\n'
      ;;
    microsandbox)
      __lmline_microsandbox_available || {
        printf 'microsandbox\n'
        return 1
      }
      printf 'microsandbox\n'
      ;;
    auto)
      if __lmline_microsandbox_available; then
        printf 'microsandbox\n'
      else
        printf 'local\n'
      fi
      ;;
  esac
}

# Portable deadline for model-requested execution. Uses GNU timeout when
# available (124 on timeout, or 137 after forced termination). The fallback
# polls in Bash and always returns 124 on timeout, including after KILL
# following a 1s TERM grace period. GNU timeout signals only its direct
# command, so callers that must also stop same-group helpers (clipboard
# providers) call __lmline_timeout_run_supervised directly.
# Keep timeout values within the range the portable Bash arithmetic loop
# can represent on 32-bit hosts. The largest supported value is still 68 years.
__lmline_timeout_seconds_valid() {
  local timeout_s=${1-}
  [[ $timeout_s =~ ^[1-9][0-9]*$ ]] || return 1
  (( ${#timeout_s} < 10 )) && return 0
  (( ${#timeout_s} == 10 )) || return 1
  # Equal-width decimal strings compare safely without shell arithmetic overflow.
  # shellcheck disable=SC2071
  [[ $timeout_s < 2147483648 ]]
}

# Cancellation covers the isolated job's process group, not detached processes.
__lmline_timeout_run_supervised() {
  local timeout_s=$1
  shift
  __lmline_timeout_seconds_valid "$timeout_s" || timeout_s=3
  (
    local child i j status=0 pending=
    # Record cancellation before launch, including while the PGID is unvalidated.
    # These traps and monitor mode changes are confined to this supervisor.
    trap 'pending=${pending:-130}' INT
    trap 'pending=${pending:-129}' HUP
    trap 'pending=${pending:-143}' TERM
    __lmline_timeout_cancel() {
      # Neither a second interrupt nor the leader exiting may skip escalation.
      trap '' INT HUP TERM
      local result=${pending:-$1}
      kill -TERM -- "-$child" 2>/dev/null || true
      sleep 1
      kill -KILL -- "-$child" 2>/dev/null || true
      wait "$child" 2>/dev/null || true
      exit "$result"
    }
    # Scope monitor mode to this supervisor. A monitored background job gets
    # its own PGID; turn monitoring off in the child so its descendants share it.
    set -m || return 1
    [[ $- == *m* ]] || return 1
    (set +m; "$@") &
    # This single monitored subshell is its process-group leader, so $! is
    # both PID and PGID. Do not re-query it through command substitution: a
    # racing Ctrl-C can be lost while Bash waits for that short-lived process.
    child=$!
    # Stop job notifications without changing the already-created job's PGID.
    set +m
    # Only signal the positive PID from this isolated launch, never our group.
    if [[ ! $child =~ ^[0-9]+$ ]] || (( child <= 1 )); then
      return "${pending:-1}"
    fi
    # From here on cancellation can safely target the isolated group, even if
    # a signal interrupts wait or races with normal command completion.
    trap '__lmline_timeout_cancel 130' INT
    trap '__lmline_timeout_cancel 129' HUP
    trap '__lmline_timeout_cancel 143' TERM
    [[ -z $pending ]] || __lmline_timeout_cancel "$pending"
    # Poll in tenths: a full-second granularity would tax every fast
    # command (clipboard providers especially) with a second of latency.
    for ((i = 0; i < timeout_s; i++)); do
      for ((j = 0; j < 10; j++)); do
        sleep 0.1
        kill -0 "$child" 2>/dev/null || break 2
      done
    done
    if kill -0 "$child" 2>/dev/null; then
      __lmline_timeout_cancel 124
    fi
    wait "$child" || status=$?
    return $status
  )
}

__lmline_timeout_run() {
  local timeout_s=$1
  shift
  __lmline_timeout_seconds_valid "$timeout_s" || timeout_s=3
  if command -v timeout >/dev/null 2>&1; then
    local status=0
    timeout -k 1s "$timeout_s" "$@" || status=$?
    return "$status"
  fi
  __lmline_timeout_run_supervised "$timeout_s" "$@"
}

__lmline_microsandbox_with_host_timeout() {
  local timeout_s=$1
  shift
  __lmline_timeout_run "$timeout_s" "$@"
}

__lmline_microsandbox_cli_capture() {
  local command_line=$1 timeout_s=$2 stdout_file=$3 stderr_file=$4 status=0
  local msb image=${LMLINE_MICROSANDBOX_IMAGE:-debian} name=${LMLINE_MICROSANDBOX_NAME:-}
  local memory=${LMLINE_MICROSANDBOX_MEMORY:-512M} cpus=${LMLINE_MICROSANDBOX_CPUS:-1}
  local workdir=${LMLINE_MICROSANDBOX_WORKDIR:-/workspace}
  [[ "$cpus" =~ ^[1-9][0-9]*$ ]] || cpus=1
  msb=$(__lmline_microsandbox_command_path) || return 1
  if [[ -n "$name" ]]; then
    __lmline_microsandbox_with_host_timeout "$timeout_s" \
      "$msb" --error exec "$name" --timeout "${timeout_s}s" -w "$workdir" -- sh -c "$command_line" \
      >"$stdout_file" 2>"$stderr_file" || status=$?
  else
    __lmline_microsandbox_with_host_timeout "$timeout_s" \
      "$msb" --error run "$image" --timeout "${timeout_s}s" -c "$cpus" -m "$memory" --entrypoint /bin/sh -- -c "$command_line" \
      >"$stdout_file" 2>"$stderr_file" || status=$?
  fi
  __LMLINE_EXEC_STATUS=$status
  __LMLINE_EXEC_BACKEND_USED=microsandbox
  return 0
}

# Only the first plain numeric version token is meaningful. Compare decimal
# components without arithmetic so leading zeroes and large values are safe.
# Unknown output is not evidence of an outdated CLI (or of a secure runtime).
__lmline_microsandbox_version_warning() {
  local token major minor patch
  local -a tokens
  while IFS=$' \t\r' read -r -a tokens; do
    ((${#tokens[@]})) || continue
    for token in "${tokens[@]}"; do
      [[ $token =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || continue
      major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[3]}
      if [[ $major =~ ^0+$ ]] && {
        [[ $minor =~ ^0*[0-6]$ ]] ||
          [[ $minor =~ ^0*7$ && $patch =~ ^0*([0-9]|1[01])$ ]]
      }; then
        printf 'warning=msb_version_below_0_7_12\nminimum_recommended=0.7.12\n' >&2
      fi
      return 0
    done
  done <<<"$1"
  return 0
}

__lmline_microsandbox_check() {
  local msb version status=0
  msb=$(__lmline_microsandbox_command_path) || {
    printf 'available=0\n'
    printf 'command=%s\n' "${LMLINE_MICROSANDBOX_COMMAND:-msb}"
    printf 'reason=command_not_found\n'
    return 1
  }
  version=$("$msb" --version 2>/dev/null) || status=$?
  printf 'available=1\n'
  printf 'command=%s\n' "${LMLINE_MICROSANDBOX_COMMAND:-msb}"
  printf 'path=%s\n' "$msb"
  if (( status == 0 )) && [[ -n "$version" ]]; then
    printf 'version=%s\n' "$version"
    __lmline_microsandbox_version_warning "$version"
  else
    printf 'version=unknown\n'
  fi
}

__lmline_sandbox_hash() (
  __lmline_prepare_hash_environment || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print substr($1, 1, 16)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print substr($1, 1, 16)}'
  else
    cksum | awk '{print $1}'
  fi
)

__lmline_default_sandbox_name() {
  local root=${1:-$PWD} hash
  hash=$(printf '%s' "$root" | __lmline_sandbox_hash)
  printf 'lmline-%s\n' "$hash"
}

__lmline_project_root_for_sandbox() {
  local root
  if command -v git >/dev/null 2>&1 && root=$(git rev-parse --show-toplevel 2>/dev/null); then
    (cd -P -- "$root" 2>/dev/null && pwd -P)
  else
    pwd -P
  fi
}

__lmline_sandbox_required_commands() {
  local c file
  if declare -F __lmline_local_commands_file >/dev/null 2>&1; then
    file=$(__lmline_local_commands_file 2>/dev/null || true)
    [[ -n "$file" ]] && __lmline_read_list_file "$file"
  fi
  if declare -F __lmline_collect_suggested_commands >/dev/null 2>&1; then
    __lmline_collect_suggested_commands 2>/dev/null || true
  fi
  for c in ${LMLINE_MICROSANDBOX_REQUIRED_COMMANDS:-}; do
    printf '%s\n' "$c"
  done
}

__lmline_env_manifest_for_sandbox() {
  local root=$1 name=$2
  jq -n \
    --arg root "$root" \
    --arg name "$name" \
    --arg shell "${SHELL:-}" \
    --arg path "${PATH:-}" \
    --arg lang "${LANG:-}" \
    --arg lc_all "${LC_ALL:-}" \
    --arg lc_messages "${LC_MESSAGES:-}" \
    --arg ostype "${OSTYPE:-}" \
    --arg uname "$(uname -a 2>/dev/null || true)" \
    '{
      sandboxName: $name,
      hostProjectRoot: $root,
      hostShell: $shell,
      hostPath: $path,
      lang: $lang,
      lcAll: $lc_all,
      lcMessages: $lc_messages,
      ostype: $ostype,
      uname: $uname
    }'
}

__lmline_microsandbox_mount_arg() {
  local workspace_mode=$1 root=$2 workdir=$3 option
  case "$workspace_mode" in
    readonly) option=ro ;;
    writable) option=rw ;;
    none) return 1 ;;
    *) return 2 ;;
  esac
  printf '%s:%s:%s\n' "$root" "$workdir" "$option"
}

__lmline_quote_words_for_setup_check() {
  local word
  for word in "$@"; do
    printf ' %q' "$word"
  done
}

__lmline_microsandbox_setup() {
  local name=$1 image=$2 workspace_mode=$3 root=$4 workdir=$5 timeout_s=${6:-${LMLINE_MICROSANDBOX_SETUP_TIMEOUT:-30}}
  local memory=${LMLINE_MICROSANDBOX_MEMORY:-512M} cpus=${LMLINE_MICROSANDBOX_CPUS:-1}
  local msb mount_arg created=0 required check_script check_text manifest_file inspect_status=0
  local status=0 version manifest_target=$name:/etc/lmline-env.json
  [[ "$cpus" =~ ^[1-9][0-9]*$ ]] || cpus=1
  [[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || timeout_s=30
  command -v jq >/dev/null 2>&1 || {
    printf 'lmline: jq is required for sandbox setup\n' >&2
    return 1
  }
  msb=$(__lmline_microsandbox_command_path) || {
    printf 'lmline: microsandbox CLI not found: %s\n' "${LMLINE_MICROSANDBOX_COMMAND:-msb}" >&2
    printf 'lmline: install microsandbox and make msb available on PATH, or set LMLINE_MICROSANDBOX_COMMAND\n' >&2
    return 1
  }
  if version=$("$msb" --version 2>/dev/null); then
    __lmline_microsandbox_version_warning "$version"
  fi
  "$msb" --error inspect "$name" >/dev/null 2>&1 || inspect_status=$?
  if (( inspect_status == 0 )); then
    "$msb" --error start -q "$name" >/dev/null 2>&1 || true
  else
    local -a create_cmd
    create_cmd=("$msb" --error create "$image" --name "$name" -c "$cpus" -m "$memory" -w "$workdir")
    case "$workspace_mode" in
      readonly|writable)
        mount_arg=$(__lmline_microsandbox_mount_arg "$workspace_mode" "$root" "$workdir") || return 1
        create_cmd+=(--volume "$mount_arg")
        ;;
      none) ;;
      *)
        printf 'lmline: invalid workspace mode: %s\n' "$workspace_mode" >&2
        return 2
        ;;
    esac
    __lmline_microsandbox_with_host_timeout "$timeout_s" "${create_cmd[@]}" >/dev/null || return 1
    created=1
  fi

  manifest_file=$(mktemp "$(__lmline_tmp_root)/lmline-sandbox-env.XXXXXX") || return 1
  if __lmline_env_manifest_for_sandbox "$root" "$name" >"$manifest_file"; then
    "$msb" --error copy "$manifest_file" "$manifest_target" >/dev/null || {
      status=$?
      printf 'lmline: failed to copy sandbox manifest to %s (msb exit %s)\n' "$manifest_target" "$status" >&2
    }
  else
    status=1
  fi
  rm -f -- "$manifest_file" || return 1
  (( status == 0 )) || return "$status"

  required=$(__lmline_sandbox_required_commands | awk 'NF && !seen[$0]++')
  if [[ -n "$required" ]]; then
    check_script='for c in'
    while IFS= read -r c; do
      [[ -n "$c" ]] || continue
      check_script+=$(__lmline_quote_words_for_setup_check "$c")
    done <<<"$required"
    check_script+='; do if command -v "$c" >/dev/null 2>&1; then printf "ok %s\n" "$c"; else printf "missing %s\n" "$c"; fi; done'
    check_text=$(__lmline_microsandbox_with_host_timeout "$timeout_s" \
      "$msb" --error exec "$name" --timeout "${timeout_s}s" -- sh -c "$check_script") || status=$?
    if (( status != 0 )); then
      printf 'lmline: sandbox command check failed\n' >&2
      return 1
    fi
  fi

  printf 'sandbox_name=%s\n' "$name"
  printf 'created=%s\n' "$created"
  printf 'image=%s\n' "$image"
  printf 'project_root=%s\n' "$root"
  printf 'workdir=%s\n' "$workdir"
  printf 'workspace_mode=%s\n' "$workspace_mode"
  if [[ -n "${check_text:-}" ]]; then
    printf 'command_check:\n'
    printf '%s\n' "$check_text" | sed 's/^/  /'
  fi
}
