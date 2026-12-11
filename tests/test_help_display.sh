#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-help-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
lmline=$repo_dir/lmline/lmline

check_topic() {
  local topic=$1 status=0 output
  if LMLINE_CONFIG_DIR="$work/config" "$lmline" help "$topic" >"$work/out" 2>"$work/err"; then
    fail 'unknown help topic unexpectedly succeeded'
  else
    status=$?
  fi
  [[ $status == 2 ]] || fail 'unknown help topic changed its exit status'
  output=$(cat "$work/err")
  [[ "$output" == *'lmline: unknown help topic: '* ]] || fail 'unknown help topic lost its diagnostic'
  for control in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
    $'\342\200\256' $'\001' $'\177' $'\n'; do
    [[ "$output" != *"$control"* ]] || fail 'unknown help topic diagnostic leaked terminal controls or newlines'
  done
  [[ ! -s "$work/out" ]] || fail 'unknown help topic wrote its diagnostic to stdout'
}

status=0
LMLINE_CONFIG_DIR="$work/config" "$lmline" help ordinary-unknown >"$work/out" 2>"$work/err" || status=$?
[[ $status == 2 ]] || fail 'ordinary unknown help topic changed its exit status'
[[ $(cat "$work/err") == 'lmline: unknown help topic: ordinary-unknown' ]] || fail 'ordinary help-topic diagnostic lost its useful text'

check_topic $'\033]52;c;payload\007'
check_topic $'\033[2J'
check_topic $'\302\23331m'
check_topic $'left\342\200\256right'
check_topic $'first\tsecond'
check_topic $'first\rsecond'
check_topic $'first\nforged line'

mkdir "$work/no-filter"
cat >"$work/no-filter/awk" <<'STUB'
#!/bin/sh
exit 127
STUB
chmod +x "$work/no-filter/awk"
status=0
PATH="$work/no-filter:$PATH" LMLINE_CONFIG_DIR="$work/config" \
  "$lmline" help $'\033]52;c;payload\007' >"$work/out" 2>"$work/err" || status=$?
[[ $status == 2 ]] || fail 'unknown help topic changed status when display filtering failed'
[[ $(cat "$work/err") == 'lmline: unknown help topic: unknown-help-topic' ]] || fail 'failed display filtering did not use a safe fallback'

ok 'unknown help topics are displayed as one terminal-safe diagnostic'
