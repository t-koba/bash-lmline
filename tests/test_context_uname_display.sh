#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-uname-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
bindir="$work/bin"
mkdir "$bindir"
cat >"$bindir/uname" <<'UNAME'
#!/bin/sh
printf 'synthetic-host\033[2J\n'
UNAME
chmod +x "$bindir/uname"

PATH="$bindir:$PATH" LMLINE_CONFIG_DIR="$work/config" \
  LMLINE_INCLUDE_SHELL_CONTEXT=1 LMLINE_INCLUDE_CWD_CONTEXT=0 \
  LMLINE_INCLUDE_GIT_CONTEXT=0 LMLINE_INCLUDE_PROJECT_CONTEXT=0 \
  LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 LMLINE_TOOL_MODE=none \
  "$repo_dir/lmline/lmline" context >"$work/out" 2>"$work/err" || fail 'context failed with a local uname stub'
output=$(cat "$work/out")
[[ "$output" == *'## shell'* && "$output" == *'uname=synthetic-host'* ]] || fail 'shell section lost ordinary uname context'
[[ "$output" != *$'\033'* ]] || fail 'uname output leaked a terminal control sequence'
[[ ! -s "$work/err" ]] || fail 'valid shell context wrote an error'

ok 'shell context filters uname output while retaining ordinary text'
