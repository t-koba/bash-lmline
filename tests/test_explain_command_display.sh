#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=lmline/context.bash
source "$repo_dir/lmline/context.bash"
# shellcheck source=lmline/actions.bash
source "$repo_dir/lmline/actions.bash"
# shellcheck source=lmline/policy.bash
source "$repo_dir/lmline/policy.bash"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-explain-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
__lmline_run_explain_engine() { printf 'Synthetic explanation\n'; }

run_explanation() {
  local line=$1
  LMLINE_CONFIG_DIR="$work/config" LMLINE_INCLUDE_SHELL_CONTEXT=0 \
    LMLINE_INCLUDE_CWD_CONTEXT=0 LMLINE_INCLUDE_GIT_CONTEXT=0 \
    LMLINE_INCLUDE_PROJECT_CONTEXT=0 LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 \
    LMLINE_TOOL_MODE=none LMLINE_STREAM=0 \
    __lmline_print_explanation synthetic-engine bash "$line" "${#line}" 'lmline: ' \
      >"$work/out" 2>"$work/err"
}

control=$'\033[2J'
run_explanation "echo safe ${control}suffix" || fail 'synthetic explanation failed'
command_line=$(grep '^lmline: command:' "$work/out") || fail 'command summary missing'
[[ "$command_line" == *'lmline: command: echo safe '* ]] || fail 'command summary lost its printable prefix'
! grep -Fq "$control" "$work/out" || fail 'command summary leaked a terminal control sequence'
[[ "$command_line" == 'lmline: command: echo safe suffix' ]] || fail 'sanitized command lost its printable suffix'
grep -q '^Synthetic explanation$' "$work/out" || fail 'synthetic engine output missing'
[[ ! -s "$work/err" ]] || fail 'valid synthetic explanation wrote diagnostics'

run_explanation 'echo ordinary text' || fail 'ordinary explanation failed'
command_line=$(grep '^lmline: command:' "$work/out") || fail 'ordinary command summary missing'
[[ "$command_line" == 'lmline: command: echo ordinary text' ]] || fail 'ordinary command display changed'

ok 'explanation command display is terminal-safe and preserves ordinary text'
