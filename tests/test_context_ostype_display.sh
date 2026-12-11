#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-ostype-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
lmline=$repo_dir/lmline/lmline
control=$'\033[2J'

run_context() {
  local ostype=$1
  OSTYPE="$ostype" LMLINE_CONFIG_DIR="$work/config" \
    LMLINE_INCLUDE_SHELL_CONTEXT=1 LMLINE_INCLUDE_CWD_CONTEXT=0 \
    LMLINE_INCLUDE_GIT_CONTEXT=0 LMLINE_INCLUDE_PROJECT_CONTEXT=0 \
    LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 LMLINE_TOOL_MODE=none \
    "$lmline" context >"$work/out" 2>"$work/err"
}

run_context "synthetic-${control}host" || fail 'context failed with synthetic OSTYPE'
output=$(cat "$work/out")
[[ "$output" == *'bash='* && "$output" == *'ostype=synthetic-'* ]] || fail 'shell metadata lost its useful context'
[[ "$output" != *"$control"* ]] || fail 'OSTYPE leaked a terminal control sequence'
[[ "$output" == *'ostype=synthetic-host'* ]] || fail 'sanitized OSTYPE lost its printable suffix'
[[ ! -s "$work/err" ]] || fail 'valid shell metadata wrote an error'

run_context safe-test-ostype || fail 'context failed with ordinary OSTYPE'
output=$(cat "$work/out")
[[ "$output" == *'ostype=safe-test-ostype'* ]] || fail 'ordinary OSTYPE output changed'

ok 'shell context sanitizes inherited OSTYPE and retains ordinary metadata'
