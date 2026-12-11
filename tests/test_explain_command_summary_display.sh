#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=lmline/context.bash
source "$repo_dir/lmline/context.bash"
# shellcheck source=lmline/actions.bash
source "$repo_dir/lmline/actions.bash"
# shellcheck source=lmline/policy.bash
source "$repo_dir/lmline/policy.bash"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-command-summary-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin"
control=$'\033[2J'
name="safe${control}cmd"
printf '#!/bin/sh\n' >"$work/bin/$name"
chmod +x "$work/bin/$name"
__lmline_run_explain_engine() { printf 'Synthetic explanation\n'; }

line=$name
PATH="$work/bin:$PATH" LMLINE_CONFIG_DIR="$work/config" \
  LMLINE_INCLUDE_SHELL_CONTEXT=0 LMLINE_INCLUDE_CWD_CONTEXT=0 \
  LMLINE_INCLUDE_GIT_CONTEXT=0 LMLINE_INCLUDE_PROJECT_CONTEXT=0 \
  LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 LMLINE_TOOL_MODE=none LMLINE_STREAM=0 \
  __lmline_print_explanation synthetic-engine bash "$line" "${#line}" 'lmline: ' \
    >"$work/out" 2>"$work/err" || fail 'synthetic explanation failed'

! grep -Fq "$control" "$work/out" || fail 'command summary leaked a terminal control sequence'
grep -Fq "safecmd is $work/bin/safecmd" "$work/out" || fail 'command summary lost its useful printable name and path'
grep -q '^Synthetic explanation$' "$work/out" || fail 'synthetic engine output missing'
[[ ! -s "$work/err" ]] || fail 'valid synthetic explanation wrote diagnostics'

ok 'explanation command summaries are terminal-safe and retain ordinary output'
