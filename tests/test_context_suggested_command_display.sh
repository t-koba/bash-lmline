#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-suggested-command.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
bindir="$work/bin"
mkdir "$bindir"
safe_name=lmline-safe-suggested-command
unsafe_prefix=lmline-unsafe-suggested-command
control=$'\033[2J'
unsafe_name="$unsafe_prefix$control"
printf '#!/bin/sh\nexit 0\n' >"$bindir/$safe_name"
printf '#!/bin/sh\nexit 0\n' >"$bindir/$unsafe_name"
chmod +x "$bindir/$safe_name" "$bindir/$unsafe_name"
printf '%s\n%s\n' "$safe_name" "$unsafe_name" >"$work/suggestions.txt"

PATH="$bindir:$PATH" LMLINE_CONFIG_DIR="$work/config" \
  LMLINE_SUGGESTED_COMMANDS_FILE="$work/suggestions.txt" \
  LMLINE_INCLUDE_SUGGESTED_COMMANDS=1 LMLINE_INCLUDE_SHELL_CONTEXT=0 \
  LMLINE_INCLUDE_CWD_CONTEXT=0 LMLINE_INCLUDE_GIT_CONTEXT=0 \
  LMLINE_INCLUDE_PROJECT_CONTEXT=0 LMLINE_TOOL_MODE=none \
  "$repo_dir/lmline/lmline" context >"$work/out" 2>"$work/err" || fail 'context collection failed'
output=$(cat "$work/out")
[[ "$output" == *'## suggested_commands'* ]] || fail 'suggested commands section was missing'
[[ "$output" == *"$safe_name"* ]] || fail 'ordinary suggested command was lost'
[[ "$output" != *"$unsafe_prefix"* ]] || fail 'unsafe suggested command name reached context output'
assert_safe_text "$output" 'suggested command context output'
[[ ! -s "$work/err" ]] || fail 'valid context collection wrote an error'

ok 'context excludes unsafe suggested command names and retains ordinary names'
