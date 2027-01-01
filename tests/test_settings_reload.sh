#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: long-lived shells drop stale file settings on reload while preserving intentional environment values.

reload_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-settings-reload-test.XXXXXX")
trap 'rm -rf "$reload_tmp"' EXIT
cd "$reload_tmp" || fail "test working directory"

# Count full loads, not elapsed time: unchanged startup loads once, checksum
# failure forces a conservative reread, and a change between checks reloads.
for startup_shell in bash zsh; do
  command -v "$startup_shell" >/dev/null 2>&1 || continue
  for startup_case in absent present failed raced; do
    startup_cfg=$reload_tmp/startup-$startup_shell-$startup_case
    mkdir -p "$startup_cfg"
    if [[ "$startup_case" != absent ]]; then
      printf '%s\n' 'export LMLINE_PROGRESS=startup' >"$startup_cfg/settings.bash"
    fi
    LMLINE_CONFIG_DIR="$startup_cfg" "$startup_shell" -fic '
      expected=startup
      case "$3" in
        failed) cksum() { return 1; } ;;
        raced)
          expected=raced
          cksum() {
            command cksum || return
            if [[ ! -e "$LMLINE_CONFIG_DIR/raced" ]]; then
              : >"$LMLINE_CONFIG_DIR/raced"
              printf "%s\n" "export LMLINE_PROGRESS=raced" >"$LMLINE_CONFIG_DIR/settings.bash"
            fi
          }
          ;;
      esac
      PS4="+ "
      set -x
      source "$1/lmline/init.$2"
      set +x
      [[ "$3" == absent || "$LMLINE_PROGRESS" == "$expected" ]]
    ' _ "$repo_dir" "$startup_shell" "$startup_case" \
      >"$startup_cfg/stdout" 2>"$startup_cfg/trace" || fail "$startup_shell startup config ($startup_case)"
    startup_loads=$(grep -Ec '^\++ __lmline_(zsh_)?load_all_config$' "$startup_cfg/trace")
    expected_loads=1
    [[ "$startup_case" != raced && "$startup_case" != failed ]] || expected_loads=2
    [[ "$startup_loads" == "$expected_loads" ]] || fail "$startup_shell startup load count ($startup_case): $startup_loads"
  done
done

# init.bash already resolves this source root physically; its modules reuse
# that exact root, while standalone module sourcing still resolves symlinks.
path_link=$reload_tmp/lmline-link
ln -s "$repo_dir/lmline" "$path_link"
expected_lmline_dir=$(cd -P -- "$path_link" && pwd -P)
mkdir -p "$reload_tmp/path-init-config"
LMLINE_CONFIG_DIR="$reload_tmp/path-init-config" bash --norc -ic '
  source "$1/init.bash"
  __lmline_load_runtime || exit 1
  [[ "$__LMLINE_DIR" == "$2" && "$__LMLINE_CONTEXT_DIR" == "$2" && \
    "$__LMLINE_POLICY_DIR" == "$2" && "$__LMLINE_ACTIONS_DIR" == "$2" ]]
' _ "$path_link" "$expected_lmline_dir" >/dev/null 2>&1 || fail "Bash init reuses its canonical source root"
bash --noprofile --norc -c '
  unset __LMLINE_DIR
  source "$1/context.bash"
  source "$1/policy.bash"
  source "$1/actions.bash"
  [[ "$__LMLINE_CONTEXT_DIR" == "$2" && "$__LMLINE_POLICY_DIR" == "$2" && \
    "$__LMLINE_ACTIONS_DIR" == "$2" ]]
' _ "$path_link" "$expected_lmline_dir" || fail "standalone modules retain physical path resolution"

# Long-lived Bash shell: removed file values must not linger, while
# intentional environment values are never cleared.
LMLINE_CONFIG_DIR="$reload_tmp/bash-config" bash --norc -c '
  set -euo pipefail
  export LMLINE_PROGRESS=env-value
  LMLINE_ASYNC_NOTIFY=0
  source "$1/lmline/config.bash"
  # The config parser can assign directly into its caller without a subshell,
  # while its original stdout form remains available for compatibility.
  parse_output_test() {
    local cfg=$1 quoted=$2 double_quoted=$3 out_value=sentinel parse_output
    mkdir -p "$cfg" || return 36
    __lmline_parse_export_value "$quoted" out_value >"$cfg/parser.stdout" || return 37
    [[ "$out_value" == "with spaces" && ! -s "$cfg/parser.stdout" ]] || return 38
    out_value=sentinel
    if __lmline_parse_export_value "$double_quoted" out_value >"$cfg/parser.stdout" 2>"$cfg/parser.stderr"; then
      return 39
    fi
    [[ "$out_value" == sentinel && ! -s "$cfg/parser.stdout" && ! -s "$cfg/parser.stderr" ]] || return 40
    parse_output=$(__lmline_parse_export_value plain) || return 41
    [[ "$parse_output" == plain ]]
  }
  parse_output_test "$2" "$4" "$5" || exit $?
  cfg=$2
  cli=$3
  R() { __lmline_reload_settings_if_changed "$cfg"; }
  # A: config unset drops the value.
  "$cli" config set LMLINE_ASYNC_NOTIFY 1 >/dev/null
  R
  [[ "${LMLINE_ASYNC_NOTIFY:-}" == 1 ]] || exit 11
  "$cli" config unset LMLINE_ASYNC_NOTIFY >/dev/null
  R
  [[ $LMLINE_ASYNC_NOTIFY == 0 ]] || exit 12
  if printenv LMLINE_ASYNC_NOTIFY >/dev/null; then exit 12; fi
  # B: deleted settings file drops file-owned values.
  "$cli" config set LMLINE_ASYNC 1 >/dev/null
  R
  [[ "${LMLINE_ASYNC:-}" == 1 ]] || exit 13
  rm "$cfg/settings.bash"
  R
  [[ -z "${LMLINE_ASYNC-}" ]] || exit 14
  # C: pre-file environment values are restored, not cleared.
  "$cli" config set LMLINE_PROGRESS file-value >/dev/null
  R
  [[ "${LMLINE_PROGRESS:-}" == file-value ]] || exit 15
  "$cli" config unset LMLINE_PROGRESS >/dev/null
  R
  [[ "${LMLINE_PROGRESS:-}" == env-value ]] || exit 16
  [[ $(printenv LMLINE_PROGRESS) == env-value ]] || exit 16
  # D: user changes made mid-session are preserved.
  "$cli" config set LMLINE_DEBUG 1 >/dev/null
  R
  export LMLINE_DEBUG=user-value
  "$cli" config unset LMLINE_DEBUG >/dev/null
  R
  [[ "${LMLINE_DEBUG:-}" == user-value ]] || exit 17
  # E: profile switches drop keys the new profile does not set.
  "$cli" endpoint add reload-one https://reload-one.invalid/v1 --temperature 0.2 >/dev/null
  "$cli" model add reload-one m1 >/dev/null
  "$cli" endpoint add reload-two https://reload-two.invalid/v1 >/dev/null
  "$cli" model add reload-two m2 >/dev/null
  "$cli" use reload-one m1 >/dev/null
  R
  [[ "${LMLINE_TEMPERATURE:-}" == 0.2 ]] || exit 18
  "$cli" use reload-two m2 >/dev/null
  R
  [[ -z "${LMLINE_TEMPERATURE-}" ]] || exit 19
  # F: ordinary values still apply.
  "$cli" config set LMLINE_ASYNC 1 >/dev/null
  R
  [[ "${LMLINE_ASYNC:-}" == 1 ]] || exit 20
  # G: candidate policy normalizes a file-owned decimal locally, so config
  # reconciliation can still remove the raw file value on the next reload.
  source "$1/lmline/policy.bash"
  "$cli" config set LMLINE_MAX_CANDIDATE_BYTES 010 >/dev/null
  R
  [[ "${LMLINE_MAX_CANDIDATE_BYTES:-}" == 010 ]] || exit 21
  ! __lmline_candidate_truncated 123456789
  [[ "${LMLINE_MAX_CANDIDATE_BYTES:-}" == 010 ]] || exit 22
  "$cli" config unset LMLINE_MAX_CANDIDATE_BYTES >/dev/null
  R
  [[ -z "${LMLINE_MAX_CANDIDATE_BYTES-}" ]] || exit 23
  # H: reconciliation keeps first-seen key order and last values without AWK.
  awk() { printf "unexpected\n" >>"$cfg/awk-passes"; return 29; }
  R() {
    : >"$cfg/awk-passes"
    __lmline_reload_settings_if_changed "$cfg"
    [[ ! -s "$cfg/awk-passes" ]] || exit 29
  }
  printf "%s\n" "export LMLINE_PROJECT_CONFIG=0" >"$cfg/settings.bash"
  printf "%s\n" \
    "export LMLINE_PROJECT_CONFIG=1" \
    "export LMLINE_TOOL_COMMAND_INFO=1" >"$PWD/.lmline.bash"
  R
  [[ "$LMLINE_PROJECT_CONFIG" == 0 && -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 30
  printf "%s\n" "export LMLINE_PROJECT_CONFIG=1" >"$cfg/settings.bash"
  R
  [[ "${LMLINE_PROJECT_CONFIG:-}" == 1 && "${LMLINE_TOOL_COMMAND_INFO:-}" == 1 ]] || exit 24
  # Revoking consent drops project-owned values before checking the gate,
  # even when the project file itself still tries to enable project config.
  : >"$cfg/settings.bash"
  R
  [[ -z "${LMLINE_PROJECT_CONFIG-}" && -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 25
  R
  [[ -z "${LMLINE_PROJECT_CONFIG-}" && -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 26
  printf "%s\n" \
    "export LMLINE_DEBUG=0" \
    "export LMLINE_PROGRESS=first" \
    "export LMLINE_DEBUG=1" >"$cfg/settings.bash"
  R
  [[ "${LMLINE_DEBUG:-}" == 1 && "${LMLINE_PROGRESS:-}" == first ]] || exit 27
  expected_keys="LMLINE_DEBUG
LMLINE_PROGRESS"
  [[ "$__LMLINE_FILE_KEYS" == "$expected_keys" ]] || exit 32
  [[ -z "${LMLINE_PROJECT_CONFIG-}" && -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 28
  rm "$cfg/settings.bash"
  R
  [[ -z "${LMLINE_DEBUG-}" && "${LMLINE_PROGRESS:-}" == env-value ]] || exit 31
' _ "$repo_dir" "$reload_tmp/bash-config" "$repo_dir/lmline/lmline" "'with spaces'" '"double quoted"' || fail "Bash settings reload drops obsolete values"

if command -v zsh >/dev/null 2>&1; then
  # Same coverage through the zsh integration and its bridge loader.
  LMLINE_CONFIG_DIR="$reload_tmp/zsh-config" zsh -fic '
    export LMLINE_PROGRESS=env-value
    LMLINE_ASYNC_NOTIFY=0
    source "$1/lmline/init.zsh"
    cfg=$2
    cli=$3
    R() { __lmline_zsh_reload_settings_if_changed; }
    "$cli" config set LMLINE_ASYNC_NOTIFY 1 >/dev/null
    R
    [[ "${LMLINE_ASYNC_NOTIFY:-}" == 1 ]] || exit 11
    "$cli" config unset LMLINE_ASYNC_NOTIFY >/dev/null
    R
    [[ $LMLINE_ASYNC_NOTIFY == 0 ]] || exit 12
    if printenv LMLINE_ASYNC_NOTIFY >/dev/null; then exit 12; fi
    "$cli" config set LMLINE_ASYNC 1 >/dev/null
    R
    [[ "${LMLINE_ASYNC:-}" == 1 ]] || exit 13
    rm "$cfg/settings.bash"
    R
    [[ $LMLINE_ASYNC == 0 ]] || exit 14
    "$cli" config set LMLINE_PROGRESS file-value >/dev/null
    R
    [[ "${LMLINE_PROGRESS:-}" == file-value ]] || exit 15
    "$cli" config unset LMLINE_PROGRESS >/dev/null
    R
    [[ "${LMLINE_PROGRESS:-}" == env-value ]] || exit 16
    [[ $(printenv LMLINE_PROGRESS) == env-value ]] || exit 16
    "$cli" config set LMLINE_DEBUG 1 >/dev/null
    R
    export LMLINE_DEBUG=user-value
    "$cli" config unset LMLINE_DEBUG >/dev/null
    R
    [[ "${LMLINE_DEBUG:-}" == user-value ]] || exit 17
    "$cli" endpoint add reload-one https://reload-one.invalid/v1 --temperature 0.2 >/dev/null
    "$cli" model add reload-one m1 >/dev/null
    "$cli" endpoint add reload-two https://reload-two.invalid/v1 >/dev/null
    "$cli" model add reload-two m2 >/dev/null
    "$cli" use reload-one m1 >/dev/null
    R
    [[ "${LMLINE_TEMPERATURE:-}" == 0.2 ]] || exit 18
    "$cli" use reload-two m2 >/dev/null
    R
    [[ -z "${LMLINE_TEMPERATURE-}" ]] || exit 19
    "$cli" config set LMLINE_ASYNC 1 >/dev/null
    R
    [[ "${LMLINE_ASYNC:-}" == 1 ]] || exit 20
    # H: consent revocation clears old project values through the bridge.
    printf "%s\n" "export LMLINE_PROJECT_CONFIG=1" >"$cfg/settings.bash"
    printf "%s\n" "export LMLINE_TOOL_COMMAND_INFO=1" >"$PWD/.lmline.bash"
    R
    [[ "${LMLINE_PROJECT_CONFIG:-}" == 1 && "${LMLINE_TOOL_COMMAND_INFO:-}" == 1 ]] || exit 21
    : >"$cfg/settings.bash"
    R
    [[ -z "${LMLINE_PROJECT_CONFIG-}" && -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 22
    R
    [[ -z "${LMLINE_PROJECT_CONFIG-}" && -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 23
    printf "%s\n" \
      "export LMLINE_PROJECT_CONFIG=1" \
      "export LMLINE_TOOL_COMMAND_INFO=1" >"$PWD/.lmline.bash"
    printf "%s\n" "export LMLINE_DEBUG=1" >"$cfg/settings.bash"
    R
    [[ "${LMLINE_DEBUG:-}" == 1 ]] || exit 24
    [[ -z "${LMLINE_PROJECT_CONFIG-}" && -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 25
  ' _ "$repo_dir" "$reload_tmp/zsh-config" "$repo_dir/lmline/lmline" || fail "zsh settings reload drops obsolete values"
  # Environment-origin project consent survives fresh bridge processes, while
  # a persistent opt-out takes precedence and removing it restores the env gate.
  LMLINE_CONFIG_DIR="$reload_tmp/zsh-env-config" LMLINE_PROJECT_CONFIG=1 zsh -fic '
    cfg=$2
    mkdir -p "$cfg" || exit 30
    : >"$cfg/settings.bash"
    printf "%s\n" "export LMLINE_PROJECT_CONFIG=0" >"$cfg/settings.bash"
    printf "%s\n" "export LMLINE_PROGRESS=project-value" >"$PWD/.lmline.bash"
    unset LMLINE_PROGRESS
    source "$1/lmline/init.zsh"
    [[ "${LMLINE_PROJECT_CONFIG:-}" == 0 && -z "${LMLINE_PROGRESS-}" ]] || exit 31
    source "$1/lmline/init.zsh"
    [[ "${LMLINE_PROJECT_CONFIG:-}" == 0 && -z "${LMLINE_PROGRESS-}" ]] || exit 33
    for value in one two three; do
      printf "%s\n" "export LMLINE_DEBUG=$value" >"$cfg/settings.bash"
      __lmline_zsh_reload_settings_if_changed
      [[ "${LMLINE_PROJECT_CONFIG:-}" == 1 && "${LMLINE_PROGRESS:-}" == project-value ]] || exit 32
    done
  ' _ "$repo_dir" "$reload_tmp/zsh-env-config" || fail "zsh environment project consent survives reload"
  # A caller can revoke environment-owned consent while the prompt is alive;
  # the next real widget dispatch must use the caller model, not project data.
  revoke_dir="$reload_tmp/zsh-live-revoke"
  mkdir -p "$revoke_dir/config"
  cat >"$revoke_dir/engine" <<'EOF_ENGINE'
#!/usr/bin/env bash
printf '%s|%s\n' "${LMLINE_MODEL-}" "${LMLINE_PROJECT_CONFIG-}" >>"$LMLINE_TEST_DISPATCH_LOG"
printf 'lmline-candidate: printf safe\n'
EOF_ENGINE
  chmod +x "$revoke_dir/engine"
  printf '%s\n' \
    "export LMLINE_MODEL=project-model" \
    "export LMLINE_PROJECT_CONFIG=0" >"$revoke_dir/.lmline.bash"
  (
    cd "$revoke_dir" || exit 1
    LMLINE_CONFIG_DIR="$revoke_dir/config" LMLINE_PROJECT_CONFIG=1 \
      LMLINE_MODEL=caller-model LMLINE_ENGINE="$revoke_dir/engine" \
      LMLINE_TEST_DISPATCH_LOG="$revoke_dir/dispatch.log" zsh -fic '
        source "$1/lmline/init.zsh"
        [[ "$LMLINE_MODEL" == project-model && "$LMLINE_PROJECT_CONFIG" == 1 ]] || exit 35
        export LMLINE_PROJECT_CONFIG=0
        BUFFER="echo before"
        CURSOR=${#BUFFER}
        zle() { return 0; }
        lmline-zsh-generate-widget || :
      ' _ "$repo_dir"
  ) || fail "zsh caller consent revocation reaches the Generate dispatch boundary"
  [[ $(<"$revoke_dir/dispatch.log") == 'caller-model|0' ]] || fail "zsh Generate dispatch retained project settings after consent revocation"
  LMLINE_CONFIG_DIR="$reload_tmp/zsh-injection-config" \
    LMLINE_MODEL=$'ordinary\nLMLINE_TOOL_COMMAND_INFO=1' zsh -fic '
    cfg=$2
    mkdir -p "$cfg" || exit 40
    printf "%s\n" "export LMLINE_DEBUG=zero" >"$cfg/settings.bash"
    unset LMLINE_TOOL_COMMAND_INFO
    source "$1/lmline/init.zsh"
    expected=$(printf "ordinary\nLMLINE_TOOL_COMMAND_INFO=1")
    [[ "$LMLINE_MODEL" == "$expected" && -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 41
    printf "%s\n" "export LMLINE_DEBUG=one" >"$cfg/settings.bash"
    __lmline_zsh_reload_settings_if_changed
    [[ "$LMLINE_MODEL" == "$expected" ]] || exit 42
    [[ -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 43
  ' _ "$repo_dir" "$reload_tmp/zsh-injection-config" || fail "zsh bridge preserves multiline environment values"
  LMLINE_CONFIG_DIR="$reload_tmp/zsh-resourced-config" zsh -fic '
    cfg=$2
    mkdir -p "$cfg" || exit 50
    unset LMLINE_TOOL_COMMAND_INFO LMLINE_PROJECT_CONFIG
    printf "%s\n" "export LMLINE_TOOL_COMMAND_INFO=1" >"$cfg/settings.bash"
    source "$1/lmline/init.zsh"
    [[ "${LMLINE_TOOL_COMMAND_INFO-}" == 1 ]] || exit 51
    source "$1/lmline/init.zsh"
    [[ "${LMLINE_TOOL_COMMAND_INFO-}" == 1 ]] || exit 52
    : >"$cfg/settings.bash"
    __lmline_zsh_reload_settings_if_changed
    [[ -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 53
    __lmline_zsh_reload_settings_if_changed
    [[ -z "${LMLINE_TOOL_COMMAND_INFO-}" ]] || exit 54
  ' _ "$repo_dir" "$reload_tmp/zsh-resourced-config" || fail "zsh re-source preserves settings ownership"
  # Each public widget refreshes settings once before routing. Generate used
  # to repeat the checksum inside bridge_candidates after its entry check.
  LMLINE_CONFIG_DIR="$reload_tmp/zsh-widget-reload" zsh -fic '
    source "$1/lmline/init.zsh"
    typeset -gi __LMLINE_ZSH_RELOAD_CALLS=0
    __lmline_zsh_reload_settings_if_changed() {
      __LMLINE_ZSH_RELOAD_CALLS=$((__LMLINE_ZSH_RELOAD_CALLS + 1))
    }
    __lmline_zsh_run_bridge() { __LMLINE_ZSH_BRIDGE_OUTPUT=""; return 0; }
    __lmline_zsh_hint() { :; }
    LMLINE_ASYNC=0
    BUFFER="printf ok"
    CURSOR=${#BUFFER}
    lmline-zsh-generate-widget
    [[ $__LMLINE_ZSH_RELOAD_CALLS == 1 ]] || exit 70
    __LMLINE_ZSH_RELOAD_CALLS=0
    lmline-zsh-rewrite-widget
    [[ $__LMLINE_ZSH_RELOAD_CALLS == 1 ]] || exit 71
    __LMLINE_ZSH_RELOAD_CALLS=0
    lmline-zsh-fix-widget
    [[ $__LMLINE_ZSH_RELOAD_CALLS == 1 ]] || exit 72
  ' _ "$repo_dir" || fail "Zsh widgets reload settings once before routing"
fi

# Widget entry points must refresh file settings even when routing is stubbed:
# a long-lived shell otherwise keeps the startup value for fix/explain/clip.
# Each case owns a fresh config directory, so no earlier checksum can be reused.
for bash_widget in fix explain clip; do
  widget_cfg=$reload_tmp/widget-bash-$bash_widget
  mkdir -p "$widget_cfg"
  printf '%s\n' 'export LMLINE_PROGRESS=1' >"$widget_cfg/settings.bash"
  LMLINE_CONFIG_DIR="$widget_cfg" bash --norc -e -i -c '
    cd "$2" || exit 1
    source "$1/lmline/init.bash"
    __lmline_load_runtime || exit 1
    __lmline_run_internal_job() { return 3; }
    __lmline_print_explanation() { return 0; }
    __lmline_print_clip() { return 0; }
    [[ $LMLINE_PROGRESS == 1 ]] || exit 11
    printf "%s\n" "export LMLINE_PROGRESS=9" >"$2/settings.bash"
    READLINE_LINE="echo hi"
    READLINE_POINT=${#READLINE_LINE}
    case "$3" in
      fix) __lmline_fix_widget ;;
      explain) __lmline_explain_widget ;;
      clip) __lmline_clip_widget ;;
    esac >/dev/null 2>&1
    [[ $LMLINE_PROGRESS == 9 ]] || exit 12
  ' _ "$repo_dir" "$widget_cfg" "$bash_widget" >/dev/null 2>&1 \
    || fail "bash $bash_widget widget ignores edited settings"
done
ok "bash fix, explain and clip widgets reload settings on entry"

if command -v zsh >/dev/null 2>&1; then
  for zsh_widget in explain clip; do
    for zsh_stream in 0 1; do
      widget_cfg=$reload_tmp/widget-zsh-$zsh_widget-$zsh_stream
      mkdir -p "$widget_cfg"
      printf '%s\n' 'export LMLINE_PROGRESS=1' >"$widget_cfg/settings.bash"
      LMLINE_CONFIG_DIR="$widget_cfg" zsh -fic '
        cd "$2" || exit 1
        source "$1/lmline/init.zsh" || exit 1
        typeset -gi BRIDGE_CALLS=0
        __lmline_zsh_run_bridge() { BRIDGE_CALLS=$((BRIDGE_CALLS + 1)); __LMLINE_ZSH_BRIDGE_OUTPUT=""; return 0; }
        __lmline_zsh_bridge() { BRIDGE_CALLS=$((BRIDGE_CALLS + 1)); return 0; }
        LMLINE_STREAM=$3
        BUFFER="echo hi"
        CURSOR=${#BUFFER}
        [[ $LMLINE_PROGRESS == 1 ]] || exit 11
        printf "%s\n" "export LMLINE_PROGRESS=9" >"$2/settings.bash"
        case "$4" in
          explain) lmline-zsh-explain-widget ;;
          clip) lmline-zsh-clip-widget ;;
        esac >/dev/null 2>&1
        [[ $BRIDGE_CALLS == 1 ]] || exit 12
        [[ $LMLINE_PROGRESS == 9 ]] || exit 13
      ' _ "$repo_dir" "$widget_cfg" "$zsh_stream" "$zsh_widget" >/dev/null 2>&1 \
        || fail "zsh $zsh_widget widget ignores edited settings (stream=$zsh_stream)"
    done
  done
  ok "zsh explain and clip widgets reload settings on entry"
fi

ok "settings reload drops obsolete values"

# A long-lived shell must re-evaluate project files when it leaves one project
# and enters another, even when the user settings file did not change.
reload_context=$reload_tmp/context
mkdir -p "$reload_context/config" "$reload_context/A" "$reload_context/none" "$reload_context/B"
printf '%s\n' \
  'export LMLINE_API_KEY_FILE=global-path' 'export LMLINE_MODELS_URL=https://a.invalid/models' \
  'export LMLINE_PROJECT_CONFIG=1' 'export LMLINE_SPINNER=2' \
  >"$reload_context/config/settings.bash"
printf '%s\n' 'export LMLINE_SPINNER=1' 'export LMLINE_BASE_URL=https://b.invalid' 'export LMLINE_CONFIG_DIR=redirected' 'export LMLINE_ENGINE=project-engine' 'export LMLINE_CANDIDATE_COUNT=8' >"$reload_context/A/.lmline.bash"
printf '%s\n' 'export LMLINE_SPINNER=0' 'export LMLINE_API_KEY_FILE=project-path' 'export LMLINE_BASE_URL=https://c.invalid' >"$reload_context/B/.lmline.bash"
LMLINE_CONFIG_DIR="$reload_context/config" bash --norc -ic '
  cd "$2/A"
  source "$1/lmline/init.bash"
  [[ $LMLINE_CONFIG_DIR == "$2/config" && $LMLINE_ENGINE == project-engine && $LMLINE_SPINNER == 1 && -z $LMLINE_API_KEY_FILE && -z $LMLINE_MODELS_URL ]] || exit 41
  cd "$2/none"
  if printenv LMLINE_BASE_URL >/dev/null; then exit 55; fi
  __lmline_reload_settings_if_changed "$3"
  [[ $LMLINE_ENGINE -ef "$1/lmline/engine" && $LMLINE_CANDIDATE_COUNT == 3 ]] || exit 56
  [[ $LMLINE_SPINNER == 2 && $LMLINE_API_KEY_FILE == global-path && $LMLINE_MODELS_URL == https://a.invalid/models ]] || exit 42
  cd "$2/B"
  __lmline_reload_settings_if_changed "$3"
  [[ $LMLINE_SPINNER == 0 && $LMLINE_API_KEY_FILE == project-path ]] || exit 43
' _ "$repo_dir" "$reload_context" "$reload_context/config" \
  || fail "bash reload keeps stale project settings after cd"

if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$reload_context/config" zsh -fic '
    source "$1/lmline/init.zsh"
    cd "$2/A"
    __lmline_zsh_load_all_config
    [[ $LMLINE_CONFIG_DIR == "$2/config" && $LMLINE_ENGINE == project-engine && $LMLINE_SPINNER == 1 && -z $LMLINE_API_KEY_FILE && -z $LMLINE_MODELS_URL ]] || exit 51
    export LMLINE_MODEL=caller-choice
    cd "$2/none"
    if printenv LMLINE_BASE_URL >/dev/null; then exit 55; fi
    __lmline_zsh_reload_settings_if_changed
    [[ $LMLINE_ENGINE -ef "$1/lmline/engine" && $LMLINE_CANDIDATE_COUNT == 3 ]] || exit 56
    [[ $LMLINE_SPINNER == 2 && $LMLINE_API_KEY_FILE == global-path && $LMLINE_MODELS_URL == https://a.invalid/models ]] || exit 52
    cd "$2/B"
    __lmline_zsh_reload_settings_if_changed
    [[ $LMLINE_SPINNER == 0 && $LMLINE_API_KEY_FILE == project-path ]] || exit 53
    [[ $LMLINE_MODEL == caller-choice ]] || exit 54
  ' _ "$repo_dir" "$reload_context" >/dev/null 2>&1 \
    || fail "zsh reload keeps stale project settings after cd"
  ok "shell reloads re-evaluate project settings after cd"
else
  ok "bash reload re-evaluates project settings after cd"
fi

# An edit to the applicable project file must be visible in the same directory:
# an unchanged user settings checksum alone cannot prove the config is current.
project_edit=$reload_tmp/project-edit
for shell_name in bash zsh; do
  mkdir -p "$project_edit/$shell_name/config" "$project_edit/$shell_name/project"
  printf '%s\n' 'export LMLINE_PROJECT_CONFIG=1' \
    >"$project_edit/$shell_name/config/settings.bash"
  printf '%s\n' 'export LMLINE_SPINNER=1' \
    >"$project_edit/$shell_name/project/.lmline.bash"
done
LMLINE_CONFIG_DIR="$project_edit/bash/config" bash --norc -c '
  set -euo pipefail
  source "$1/lmline/config.bash"
  cd "$2/project"
  __lmline_load_all_config
  __LMLINE_SETTINGS_CKSUM=$(__lmline_settings_cksum <"$3/settings.bash")
  [[ $LMLINE_SPINNER == 1 ]] || exit 61
  printf "%s\n" "export LMLINE_SPINNER=0" >"$2/project/.lmline.bash"
  __lmline_reload_settings_if_changed "$3"
  [[ $LMLINE_SPINNER == 0 ]] || exit 62
' _ "$repo_dir" "$project_edit/bash" "$project_edit/bash/config" \
  || fail "bash reload ignores project file edits"
if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$project_edit/zsh/config" zsh -fic '
    cd "$2/project" || exit 1
    source "$1/lmline/init.zsh" || exit 1
    [[ $LMLINE_SPINNER == 1 ]] || exit 63
    printf "%s\n" "export LMLINE_SPINNER=0" >"$2/project/.lmline.bash"
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ $LMLINE_SPINNER == 0 ]] || exit 64
  ' _ "$repo_dir" "$project_edit/zsh" >/dev/null 2>&1 \
    || fail "zsh reload ignores project file edits"
  ok "shell reloads re-evaluate edited project files"
else
  ok "bash reload re-evaluates edited project files"
fi

# Replace the project file atomically after its old bytes are loaded but before
# each integration records its project checksum. The next reload must apply it.
project_atomic=$reload_tmp/project-atomic
for shell_name in bash zsh; do
  mkdir -p "$project_atomic/$shell_name/config" "$project_atomic/$shell_name/project"
  printf '%s\n' 'export LMLINE_PROJECT_CONFIG=1' 'export LMLINE_PROGRESS=0' \
    >"$project_atomic/$shell_name/config/settings.bash"
  printf '%s\n' 'export LMLINE_SPINNER=1' \
    >"$project_atomic/$shell_name/project/.lmline.bash"
done
LMLINE_CONFIG_DIR="$project_atomic/bash/config" bash --norc -c '
  set -euo pipefail
  source "$1/lmline/config.bash"
  cd "$2/project"
  __lmline_load_all_config
  __LMLINE_SETTINGS_CKSUM=$(__lmline_settings_cksum <"$3/settings.bash")
  __LMLINE_PROJECT_CKSUM=$(__lmline_project_cksum)
  __LMLINE_CONFIG_PWD=$PWD
  project_file=$PWD/.lmline.bash
  replacement_file=$PWD/.lmline.next
  printf "%s\n" "export LMLINE_SPINNER=2" >"$replacement_file"
  printf "%s\n" "export LMLINE_PROJECT_CONFIG=1" "export LMLINE_PROGRESS=1" >"$3/settings.bash"
  orig_load=$(declare -f __lmline_load_export_file | sed "1s/__lmline_load_export_file/orig_load_export_file/")
  eval "$orig_load"
  replacement_done=0
  __lmline_load_export_file() {
    local file=$1
    orig_load_export_file "$file" || return $?
    if [[ "$file" == "$project_file" && -f "$replacement_file" ]]; then
      command mv -f "$replacement_file" "$project_file" || return $?
      replacement_done=1
    fi
  }
  __lmline_reload_settings_if_changed "$3"
  [[ $replacement_done == 1 && ! -e "$replacement_file" && $LMLINE_SPINNER == 1 ]] || exit 61
  __lmline_reload_settings_if_changed "$3"
  [[ $LMLINE_SPINNER == 2 ]] || exit 62
' _ "$repo_dir" "$project_atomic/bash" "$project_atomic/bash/config" \
  || fail 'bash reload misses an atomic project replacement on the following reload'
ok 'bash reload applies an atomic project replacement on the following reload'
if command -v zsh >/dev/null 2>&1; then
  # The Zsh loader uses a child Bash bridge; inject the atomic save after its
  # project-file read and before its post-load reconciliation can return.
  cat >"$project_atomic/zsh/atomic-save-hook.bash" <<'LMLINE_ATOMIC_SAVE_HOOK_EOF'
__lmline_atomic_save_test_hook() {
  local command=$BASH_COMMAND
  trap - DEBUG
  if [[ $command == *__lmline_load_export_file* && $command == *'/.lmline.bash'* ]]; then
    LMTEST_PROJECT_READ=1
  elif [[ ${LMTEST_PROJECT_READ:-0} == 1 && $command == __lmline_reconcile_config_load &&
          -f ${LMTEST_REPLACEMENT_FILE:-} ]]; then
    command mv -f "$LMTEST_REPLACEMENT_FILE" "$LMTEST_PROJECT_FILE" || return $?
    LMTEST_PROJECT_READ=0
  fi
  trap '__lmline_atomic_save_test_hook' DEBUG
}
set -T
trap '__lmline_atomic_save_test_hook' DEBUG
LMLINE_ATOMIC_SAVE_HOOK_EOF
  LMLINE_CONFIG_DIR="$project_atomic/zsh/config" zsh -fic '
    cd "$2/project" || exit 1
    source "$1/lmline/init.zsh" || exit 1
    [[ $LMLINE_SPINNER == 1 ]] || exit 63
    project_file="$PWD/.lmline.bash"
    replacement_file="$PWD/.lmline.next"
    hook_file="$4/atomic-save-hook.bash"
    printf "%s\n" "export LMLINE_SPINNER=2" >"$replacement_file"
    printf "%s\n" "export LMLINE_PROJECT_CONFIG=1" "export LMLINE_PROGRESS=1" >"$3/settings.bash"
    export LMTEST_PROJECT_FILE="$project_file" LMTEST_REPLACEMENT_FILE="$replacement_file"
    bash() {
      if [[ "$1" == -c ]]; then
        BASH_ENV="$hook_file" command bash "$@"
      else
        command bash "$@"
      fi
    }
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ ! -e "$replacement_file" && $LMLINE_SPINNER == 1 ]] || exit 64
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ $LMLINE_SPINNER == 2 ]] || exit 65
  ' _ "$repo_dir" "$project_atomic/zsh" "$project_atomic/zsh/config" "$project_atomic/zsh" >/dev/null 2>&1 \
    || fail 'zsh reload misses an atomic project replacement on the following reload'
  ok 'shell reloads apply atomic project replacements on the following reload'
else
  ok 'bash reload applies atomic project replacement on the following reload'
fi

# A project file cannot set either side of the consent gate. Ignoring its
# attempt must leave the bridge checksum stable so reload does not repeat.
project_gate=$reload_tmp/zsh-project-gate
mkdir -p "$project_gate/config" "$project_gate/project"
printf '%s\n' 'export LMLINE_PROJECT_CONFIG=1' >"$project_gate/config/settings.bash"
printf '%s\n' 'export LMLINE_PROJECT_CONFIG=0' 'export LMLINE_SPINNER=2' \
  >"$project_gate/project/.lmline.bash"
if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$project_gate/config" zsh -fic '
    cd "$2/project" || exit 1
    typeset -g project_enabled=USER_VALUE
    source "$1/lmline/init.zsh" || exit 1
    [[ "$project_enabled" == USER_VALUE ]] || exit 40
    [[ "${LMLINE_SPINNER:-}" == 2 && $LMLINE_PROJECT_CONFIG == 1 ]] || exit 41
    bridges=0
    bash() { bridges=$((bridges + 1)); command bash "$@"; }
    expected=$(__lmline_zsh_project_cksum) || exit 42
    for check in one two three; do
      __lmline_zsh_reload_settings_if_changed || exit 43
      [[ "${__LMLINE_ZSH_PROJECT_CKSUM-}" == "$expected" ]] || exit 44
    done
    (( bridges == 0 ))
  ' _ "$repo_dir" "$project_gate" >/dev/null 2>&1 \
    || fail 'zsh ignores project consent entries and settles'
  ok 'zsh ignores project consent entries and settles'
fi

# One prepared boundary serves both reload checksums: its tab-separated pair
# must equal the standalone helper outputs, and the project gate still holds.
combined=$reload_tmp/combined
mkdir -p "$combined/config" "$combined/project"
printf '%s\n' 'export LMLINE_PROJECT_CONFIG=1' >"$combined/config/settings.bash"
printf '%s\n' 'export LMLINE_SPINNER=1' >"$combined/project/.lmline.bash"
LMLINE_CONFIG_DIR="$combined/config" bash --norc -c '
  set -euo pipefail
  source "$1/lmline/config.bash"
  cd "$2/project"
  __lmline_load_all_config
  tab=$(printf "\t")
  pair=$(__lmline_reload_cksums "$3/settings.bash")
  [[ $pair == *"$tab"* ]] || exit 91
  settings_sum=${pair%%"$tab"*}
  project_sum=${pair#*"$tab"}
  [[ $settings_sum == "$(__lmline_settings_cksum <"$3/settings.bash")" ]] || exit 92
  [[ $project_sum == "$(__lmline_project_cksum)" ]] || exit 93
  __LMLINE_PROJECT_FILES_APPLIED=0
  pair=$(__lmline_reload_cksums "$3/settings.bash")
  [[ ${pair#*"$tab"} == no-project-config ]] || exit 94
' _ "$repo_dir" "$combined" "$combined/config" \
  || fail "bash reload checksum pair matches standalone helpers"
ok "bash reload checksum pair matches standalone helpers"

# Independent checksum failures must not suppress a real settings-file change.
failed_project=$reload_tmp/failed-project
for shell_name in bash zsh; do
  mkdir -p "$failed_project/$shell_name/config" "$failed_project/$shell_name/project"
  printf '%s\n' \
    'export LMLINE_PROJECT_CONFIG=1' 'export LMLINE_TOOL_COMMAND_INFO=1' \
    'export LMLINE_PROGRESS=1' \
    >"$failed_project/$shell_name/config/settings.bash"
  printf '%s\n' 'export LMLINE_SPINNER=1' \
    >"$failed_project/$shell_name/project/.lmline.bash"
done
LMLINE_CONFIG_DIR="$failed_project/bash/config" bash --norc -c '
  set -euo pipefail
  source "$1/lmline/config.bash"
  cd "$2/project"
  unset LMLINE_TOOL_COMMAND_INFO
  __lmline_load_all_config
  __LMLINE_SETTINGS_CKSUM=$(__lmline_settings_cksum <"$3/settings.bash")
  # Fail only project hashing, after priming the settings checksum.
  __lmline_project_cksum_body() { return 1; }
  [[ $LMLINE_PROGRESS == 1 ]] || exit 71
  printf "%s\n" \
    "export LMLINE_PROJECT_CONFIG=1" "export LMLINE_TOOL_COMMAND_INFO=1" \
    "export LMLINE_PROGRESS=9" >"$3/settings.bash"
  __lmline_reload_settings_if_changed "$3"
  [[ $LMLINE_PROGRESS == 9 && $LMLINE_TOOL_COMMAND_INFO == 1 ]] || exit 72
  printf "%s\n" "export LMLINE_SPINNER=0" >.lmline.bash
  __lmline_reload_settings_if_changed "$3" || exit 1
  [[ $LMLINE_SPINNER == 0 ]] || exit 76
  # If the settings checksum itself fails, safely reread the file so edits and
  # consent revocations are still applied instead of preserving stale values.
  cksum() { return 1; }
  printf "%s\n" \
    "export LMLINE_PROJECT_CONFIG=1" "export LMLINE_PROGRESS=10" \
    >"$3/settings.bash"
  __lmline_reload_settings_if_changed "$3"
  [[ $LMLINE_PROGRESS == 10 && -z ${LMLINE_TOOL_COMMAND_INFO-} ]] || exit 75
' _ "$repo_dir" "$failed_project/bash" "$failed_project/bash/config" \
  || fail "bash checksum failure suppresses settings reload"
if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$failed_project/zsh/config" zsh -fic '
    cd "$2/project" || exit 1
    unset LMLINE_TOOL_COMMAND_INFO
    source "$1/lmline/init.zsh" || exit 1
    __lmline_zsh_project_cksum() { return 1; }
    [[ $LMLINE_PROGRESS == 1 ]] || exit 73
    printf "%s\n" \
      "export LMLINE_PROJECT_CONFIG=1" "export LMLINE_TOOL_COMMAND_INFO=1" \
      "export LMLINE_PROGRESS=9" >"$3/settings.bash"
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ $LMLINE_PROGRESS == 9 && $LMLINE_TOOL_COMMAND_INFO == 1 ]] || exit 74
    printf "%s\n" "export LMLINE_SPINNER=0" >.lmline.bash
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ $LMLINE_SPINNER == 0 ]] || exit 76
    # Fail the settings hash after the project hash failure case; the bridge
    # must still apply the new value and revoke the old file-owned opt-in.
    cksum() { return 1; }
    printf "%s\n" \
      "export LMLINE_PROJECT_CONFIG=1" "export LMLINE_PROGRESS=10" \
      >"$3/settings.bash"
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ $LMLINE_PROGRESS == 10 && -z ${LMLINE_TOOL_COMMAND_INFO-} ]] || exit 75
  ' _ "$repo_dir" "$failed_project/zsh" "$failed_project/zsh/config" >/dev/null 2>&1 \
    || fail "zsh checksum failure suppresses settings reload"
  ok "failed settings or project checksums cannot suppress settings reloads"
else
  ok "bash failed settings or project checksum cannot suppress settings reload"
fi

# Recovering from a failed settings checksum must not trust the checksum
# cached before the fallback load: A -> failed hash/load B -> recover to A.
recovered_settings=$reload_tmp/recovered-settings
for shell_name in bash zsh; do
  mkdir -p "$recovered_settings/$shell_name"
  printf '%s\n' 'export LMLINE_PROJECT_CONFIG=0' 'export LMLINE_PROGRESS=A' \
    >"$recovered_settings/$shell_name/settings.bash"
done
LMLINE_CONFIG_DIR="$recovered_settings/bash" bash --norc -c '
  set -euo pipefail
  unset LMLINE_TOOL_COMMAND_INFO
  source "$1/lmline/config.bash"
  __lmline_load_all_config
  __LMLINE_SETTINGS_CKSUM=$(__lmline_settings_cksum <"$2/settings.bash")
  fail_checksum=0
  cksum() { [[ $fail_checksum == 0 ]] || return 1; command cksum "$@"; }
  printf "%s\n" "export LMLINE_PROJECT_CONFIG=0" \
    "export LMLINE_TOOL_COMMAND_INFO=1" "export LMLINE_PROGRESS=B" >"$2/settings.bash"
  fail_checksum=1
  __lmline_reload_settings_if_changed "$2"
  [[ $LMLINE_PROGRESS == B && $LMLINE_TOOL_COMMAND_INFO == 1 ]] || exit 81
  fail_checksum=0
  printf "%s\n" "export LMLINE_PROJECT_CONFIG=0" "export LMLINE_PROGRESS=A" \
    >"$2/settings.bash"
  __lmline_reload_settings_if_changed "$2"
  [[ $LMLINE_PROGRESS == A && -z ${LMLINE_TOOL_COMMAND_INFO-} ]] || exit 82
' _ "$repo_dir" "$recovered_settings/bash" \
  || fail "bash checksum recovery reloads the current settings"
if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$recovered_settings/zsh" zsh -fic '
    unset LMLINE_TOOL_COMMAND_INFO
    source "$1/lmline/init.zsh" || exit 1
    fail_checksum=0
    cksum() { [[ $fail_checksum == 0 ]] || return 1; command cksum "$@"; }
    printf "%s\n" "export LMLINE_PROJECT_CONFIG=0" \
      "export LMLINE_TOOL_COMMAND_INFO=1" "export LMLINE_PROGRESS=B" >"$2/settings.bash"
    fail_checksum=1
    __lmline_zsh_reload_settings_if_changed || exit 2
    [[ $LMLINE_PROGRESS == B && $LMLINE_TOOL_COMMAND_INFO == 1 ]] || exit 83
    fail_checksum=0
    printf "%s\n" "export LMLINE_PROJECT_CONFIG=0" "export LMLINE_PROGRESS=A" \
      >"$2/settings.bash"
    # A failed import must neither dispatch with stale consent nor cache A.
    bash() { return 1; }
    __lmline_zsh_begin_request() { exit 85; }
    BUFFER="# probe" CURSOR=7
    lmline-zsh-generate-widget
    unfunction bash
    __lmline_zsh_reload_settings_if_changed || exit 3
    [[ $LMLINE_PROGRESS == A && -z ${LMLINE_TOOL_COMMAND_INFO-} ]] || exit 84
  ' _ "$repo_dir" "$recovered_settings/zsh" >/dev/null 2>&1 \
    || fail "zsh checksum recovery reloads the current settings"
  ok "checksum recovery reloads current settings and revokes stale opt-ins"
else
  ok "bash checksum recovery reloads current settings and revokes stale opt-ins"
fi

# Project files cannot alter consent; a caller revocation is remembered under
# user-settings precedence and takes effect as soon as that setting is removed.
consent_reload=$reload_tmp/consent-reload
for shell_name in bash zsh; do
  mkdir -p "$consent_reload/$shell_name/config" "$consent_reload/$shell_name/project"
  printf '%s\n' 'export LMLINE_PROJECT_CONFIG=1' \
    >"$consent_reload/$shell_name/config/settings.bash"
  printf '%s\n' \
    'export LMLINE_PROJECT_CONFIG=0' 'export LMLINE_MODEL=project-model' \
    >"$consent_reload/$shell_name/project/.lmline.bash"
done
LMLINE_CONFIG_DIR="$consent_reload/bash/config" LMLINE_PROJECT_CONFIG=0 bash --norc -c '
  set -euo pipefail
  source "$1/lmline/config.bash"
  cd "$2/project"
  __lmline_load_all_config
  __LMLINE_SETTINGS_CKSUM=$(__lmline_settings_cksum <"$3/settings.bash")
  [[ $LMLINE_MODEL == project-model && $LMLINE_PROJECT_CONFIG == 1 ]] || exit 81
  printf "%s\n" \
    "export LMLINE_PROJECT_CONFIG=0" "export LMLINE_MODEL=project-edited" \
    >"$2/project/.lmline.bash"
  __lmline_reload_settings_if_changed "$3"
  [[ $LMLINE_MODEL == project-edited && $LMLINE_PROJECT_CONFIG == 1 ]] || exit 82
  export LMLINE_PROJECT_CONFIG=0
  __lmline_reload_settings_if_changed "$3"
  [[ $LMLINE_MODEL == project-edited && $LMLINE_PROJECT_CONFIG == 1 ]] || exit 83
  rm "$3/settings.bash"
  __lmline_reload_settings_if_changed "$3"
  [[ ${LMLINE_PROJECT_CONFIG:-0} == 0 && -z ${LMLINE_MODEL-} ]] || exit 84
' _ "$repo_dir" "$consent_reload/bash" "$consent_reload/bash/config" \
  || fail "bash caller consent and user-settings precedence"
if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$consent_reload/zsh/config" LMLINE_PROJECT_CONFIG=0 zsh -fic '
    cd "$2/project" || exit 1
    source "$1/lmline/init.zsh" || exit 1
    [[ $LMLINE_MODEL == project-model && $LMLINE_PROJECT_CONFIG == 1 ]] || exit 85
    printf "%s\n" \
      "export LMLINE_PROJECT_CONFIG=0" "export LMLINE_MODEL=project-edited" \
      >"$2/project/.lmline.bash"
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ $LMLINE_MODEL == project-edited && $LMLINE_PROJECT_CONFIG == 1 ]] || exit 86
    export LMLINE_PROJECT_CONFIG=0
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ $LMLINE_MODEL == project-edited && $LMLINE_PROJECT_CONFIG == 1 ]] || exit 87
    rm "$3/settings.bash"
    __lmline_zsh_reload_settings_if_changed || exit 1
    [[ ${LMLINE_PROJECT_CONFIG:-0} == 0 && -z ${LMLINE_MODEL-} ]] || exit 88
  ' _ "$repo_dir" "$consent_reload/zsh" "$consent_reload/zsh/config" >/dev/null 2>&1 \
    || fail "zsh caller consent and user-settings precedence"
  ok "interactive consent changes respect user-settings precedence"
else
  ok "bash caller consent and user-settings precedence"
fi

