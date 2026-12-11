#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-payload-diagnostic.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
lmline=$repo_dir/lmline/lmline
expected=' (expected generate, rewrite, explain, fix, or clip)'

check_mode() {
  local mode=$1 status=0 output control
  if LMLINE_CONFIG_DIR="$work/config" "$lmline" payload "$mode" >"$work/out" 2>"$work/err"; then
    fail 'invalid payload mode unexpectedly succeeded'
  else
    status=$?
  fi
  [[ $status == 2 ]] || fail 'invalid payload mode changed its exit status'
  output=$(cat "$work/err")
  [[ "$output" == lmline:\ invalid\ payload\ mode:*"$expected" ]] || fail 'invalid payload diagnostic lost its context'
  for control in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
    $'\342\200\256' $'\001' $'\177' $'\t' $'\r' $'\n'; do
    [[ "$output" != *"$control"* ]] || fail 'invalid payload diagnostic leaked terminal controls or newlines'
  done
  [[ ! -s "$work/out" ]] || fail 'invalid payload diagnostic wrote to stdout'
}

status=0
LMLINE_CONFIG_DIR="$work/config" "$lmline" payload nonsense >"$work/out" 2>"$work/err" || status=$?
[[ $status == 2 ]] || fail 'ordinary invalid payload mode changed its exit status'
[[ $(cat "$work/err") == "lmline: invalid payload mode: nonsense$expected" ]] || fail 'ordinary payload diagnostic lost its useful text'

check_mode $'\033]52;c;payload\007'
check_mode $'\033[2J'
check_mode $'\302\23331m'
check_mode $'left\342\200\256right'
check_mode $'first\tsecond'
check_mode $'first\rsecond'
check_mode $'first\nforged line'

ok 'invalid payload modes are displayed as one terminal-safe diagnostic'
