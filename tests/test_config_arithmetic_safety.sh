#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: project config is data, so numeric settings must not become shell arithmetic code.

safety_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-config-arithmetic.XXXXXX")
trap 'rm -rf "$safety_tmp"' EXIT
project=$safety_tmp/project
config=$safety_tmp/config
mkdir -p "$project" "$config"
command_marker=$safety_tmp/command-substitution-ran
timeout_marker=$safety_tmp/timeout-substitution-ran
printf '%s\n' \
  "export LMLINE_MAX_PIPELINE_COMMANDS='a[\$(printf x > \"$command_marker\")]'" \
  "export LMLINE_ENGINE_TIMEOUT='a[\$(printf x > \"$timeout_marker\")]'" >"$project/.lmline.bash"

cat >"$safety_tmp/bash-case.sh" <<'BASH_CASE'
repo=$1 project=$2 config=$3 command_marker=$4 timeout_marker=$5
cd "$project" || exit 11
source "$repo/lmline/config.bash" || exit 12
__lmline_load_all_config || exit 13
[[ "$LMLINE_MAX_PIPELINE_COMMANDS" == "a[\$(printf x > \"$command_marker\")]" ]] || exit 14
[[ "$LMLINE_ENGINE_TIMEOUT" == "a[\$(printf x > \"$timeout_marker\")]" ]] || exit 15
[[ ! -e "$command_marker" && ! -e "$timeout_marker" ]] || exit 16

source "$repo/lmline/policy.bash" || exit 17
source "$repo/lmline/context.bash" || exit 18
source "$repo/lmline/chat.bash" || exit 19
export LMLINE_TOOL_COMMAND_EXISTS=1 LMLINE_TOOL_COMMAND_INFO=1

__lmline_collect_command_summaries "printf synthetic" >"$config/summary" || true
[[ -s "$config/summary" && ! -e "$command_marker" ]] || exit 21
__lmline_tool_command_info "lmline_missing_synthetic_a lmline_missing_synthetic_b" >"$config/info" || exit 22
grep -q "exists=missing" "$config/info" || exit 23
[[ ! -e "$command_marker" ]] || exit 24
tool_info=$(__lmline_tool_output command_info '{"commands":"lmline_missing_synthetic_a lmline_missing_synthetic_b"}') || exit 25
[[ $(grep -c "^### " <<<"$tool_info") == 2 && ! -e "$command_marker" ]] || exit 26
command_exists=$(__lmline_tool_output command_exists '{"commands":["lmline_missing_synthetic_a","lmline_missing_synthetic_b"]}') || exit 27
[[ $(grep -c "^| " <<<"$command_exists") == 2 && ! -e "$command_marker" ]] || exit 28

LMLINE_MAX_PIPELINE_COMMANDS=0001
summary=$(__lmline_collect_command_summaries "printf synthetic | cat" || true)
[[ -n "$summary" && $(printf "%s\n" "$summary" | wc -l | tr -d "[:space:]") == 1 ]] || exit 30
info=$(__lmline_tool_command_info "lmline_missing_synthetic_a lmline_missing_synthetic_b") || exit 31
[[ $(grep -c "^### " <<<"$info") == 1 ]] || exit 32
command_exists=$(__lmline_tool_output command_exists '{"commands":["lmline_missing_synthetic_a","lmline_missing_synthetic_b"]}') || exit 33
[[ $(grep -c "^| " <<<"$command_exists") == 1 ]] || exit 34

if __lmline_async_request_timed_out 1 1; then exit 35; fi
[[ ! -e "$timeout_marker" ]] || exit 36
__lmline_clamp_int LMLINE_ENGINE_TIMEOUT 60 2147483642
[[ "$LMLINE_ENGINE_TIMEOUT" == 60 && ! -e "$timeout_marker" ]] || exit 37
LMLINE_ENGINE_TIMEOUT=70
if __lmline_async_request_timed_out 1 75; then exit 38; fi
__lmline_async_request_timed_out 1 76 || exit 39
LMLINE_ENGINE_TIMEOUT=999999999999999999999
if __lmline_async_request_timed_out 1 2147483647; then exit 40; fi
__lmline_clamp_int LMLINE_ENGINE_TIMEOUT 60 2147483642
[[ "$LMLINE_ENGINE_TIMEOUT" == 2147483642 ]] || exit 41
BASH_CASE

if ! (
  cd "$project" || exit 10
  LMLINE_CONFIG_DIR="$config" LMLINE_PROJECT_CONFIG=1 \
    bash --noprofile --norc "$safety_tmp/bash-case.sh" \
      "$repo_dir" "$project" "$config" "$command_marker" "$timeout_marker"
); then
  fail "Bash config arithmetic safety"
fi
ok "Bash project numeric settings remain inert and valid limits are preserved"

if command -v zsh >/dev/null 2>&1; then
  if ! (
    cd "$project" || exit 40
    LMLINE_CONFIG_DIR="$config" LMLINE_PROJECT_CONFIG=1 zsh -fic '
      source "$1/lmline/init.zsh" || exit 41
      [[ "$LMLINE_ENGINE_TIMEOUT" == "a[\$(printf x > \"$3\")]" ]] || exit 42
      if __lmline_zsh_async_request_timed_out 1 1; then exit 43; fi
      [[ ! -e "$3" ]] || exit 44
      LMLINE_ENGINE_TIMEOUT=70
      if __lmline_zsh_async_request_timed_out 1 75; then exit 45; fi
      __lmline_zsh_async_request_timed_out 1 76 || exit 46
      LMLINE_ENGINE_TIMEOUT=999999999999999999999
      __lmline_zsh_async_request_timed_out 1 2147483647 && exit 47
      exit 0
    ' _ "$repo_dir" "$project" "$timeout_marker"
  ); then
    fail "Zsh config arithmetic safety"
  fi
  ok "Zsh project timeout settings remain inert and preserve timeout grace"
else
  printf 'skip - zsh unavailable for config arithmetic safety\n'
fi
