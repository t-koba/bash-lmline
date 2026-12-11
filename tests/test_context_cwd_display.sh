#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-cwd-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
lmline=$repo_dir/lmline/lmline
control=$'\033[2J'
unsafe_dir="$work/project-${control}name"
normal_dir="$work/normal-project"
mkdir "$unsafe_dir" "$normal_dir"
normal_physical_dir=$(cd -- "$normal_dir" && pwd -P)

run_context() {
  local cwd=$1
  (
    cd -- "$cwd" || exit
    LMLINE_CONFIG_DIR="$work/config" LMLINE_INCLUDE_CWD_CONTEXT=1 \
      LMLINE_INCLUDE_SHELL_CONTEXT=0 LMLINE_INCLUDE_GIT_CONTEXT=0 \
      LMLINE_INCLUDE_PROJECT_CONTEXT=0 LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 \
      LMLINE_TOOL_MODE=none "$lmline" context
  ) >"$work/out" 2>"$work/err"
}

run_context "$unsafe_dir" || fail 'context failed for a valid working directory'
output=$(cat "$work/out")
[[ "$output" == *$'## cwd\n'* && "$output" == *'project-'* ]] || fail 'cwd field lost its section or path context'
[[ "$output" != *"$control"* ]] || fail 'cwd field leaked a terminal control sequence'
[[ ! -s "$work/err" ]] || fail 'valid cwd context wrote an error'

run_context "$normal_dir" || fail 'context failed for an ordinary working directory'
output=$(cat "$work/out")
[[ "$output" == $'\n## cwd\n'"$normal_physical_dir" ]] || fail 'ordinary cwd output changed'
[[ ! -s "$work/err" ]] || fail 'ordinary cwd context wrote an error'

ok 'context cwd paths are terminal-safe and ordinary paths remain unchanged'
