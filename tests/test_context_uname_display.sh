#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-uname-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
bindir="$work/bin"
mkdir "$bindir"
cat >"$bindir/uname" <<'UNAME'
#!/bin/sh
case "$*" in
  "-s -r -m") printf 'Linux 6.8.1 x86_64\033[2J\n' ;;
  -a) printf 'Linux synthetic-host 6.8.1 x86_64\033[2J\n' ;;
  *) printf 'unexpected uname flags: %s\n' "$*" >&2; exit 1 ;;
esac
UNAME
chmod +x "$bindir/uname"

PATH="$bindir:$PATH" LMLINE_CONFIG_DIR="$work/config" \
  LMLINE_INCLUDE_SHELL_CONTEXT=1 LMLINE_INCLUDE_CWD_CONTEXT=0 \
  LMLINE_INCLUDE_GIT_CONTEXT=0 LMLINE_INCLUDE_PROJECT_CONTEXT=0 \
  LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 LMLINE_TOOL_MODE=none \
  "$repo_dir/lmline/lmline" context >"$work/out" 2>"$work/err" || fail 'context failed with a local uname stub'
output=$(cat "$work/out")
[[ "$output" == *'## shell'* &&
  "$output" == *'uname=Linux 6.8.1 x86_64'* &&
  "$output" != *'synthetic-host'* ]] ||
  fail 'shell context should include OS details without the host name'
assert_safe_text "$output" 'uname output'
[[ ! -s "$work/err" ]] || fail 'valid shell context wrote an error'

ok 'shell context keeps OS details without disclosing the host name'
