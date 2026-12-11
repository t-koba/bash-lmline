#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-command-info-diagnostic.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
lmline=$repo_dir/lmline/lmline

check_setting() {
  local key=$1 value=$2 status=0 output control
  if env LMLINE_CONFIG_DIR="$work/config" LMLINE_TOOL_INFO_TIMEOUT=2 \
    LMLINE_TOOL_INFO_LINES=40 LMLINE_TOOL_INFO_LINE_BYTES=240 "$key=$value" \
    "$lmline" command-info definitely-not-a-command >"$work/out" 2>"$work/err"; then
    fail 'invalid command-info setting unexpectedly succeeded'
  else
    status=$?
  fi
  [[ $status == 2 ]] || fail 'invalid command-info setting changed its exit status'
  output=$(cat "$work/err")
  [[ "$output" == *"lmline: invalid $key:"* && "$output" == *'expected a positive integer)'* ]] || fail 'command-info diagnostic lost its setting context'
  [[ "$value" != invalid-number || "$output" == *'LMLINE_TOOL_INFO_TIMEOUT: invalid-number (expected a positive integer)'* ]] || fail 'command-info diagnostic lost a safe setting value'
  for control in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
    $'\342\200\256' $'\001' $'\177' $'\t' $'\r' $'\n'; do
    [[ "$output" != *"$control"* ]] || fail 'command-info diagnostic leaked terminal controls or newlines'
  done
  [[ ! -s "$work/out" ]] || fail 'command-info diagnostic wrote to stdout'
}

check_setting LMLINE_TOOL_INFO_TIMEOUT invalid-number
check_setting LMLINE_TOOL_INFO_TIMEOUT $'\033[2J'
check_setting LMLINE_TOOL_INFO_LINES $'\033]52;c;payload\007'
check_setting LMLINE_TOOL_INFO_LINE_BYTES $'\302\23331m'
check_setting LMLINE_TOOL_INFO_TIMEOUT $'first\nforged line'

ok 'command-info validation values are displayed as terminal-safe diagnostics'
