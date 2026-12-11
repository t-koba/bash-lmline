#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-credential-path.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
source "$repo_dir/lmline/context.bash"
source "$repo_dir/lmline/actions.bash"

check_path_error() {
  local path=$1 diagnostic=$2 status=0 output control
  if LMLINE_CREDENTIAL_ARGUMENTS_FILE="$path" \
    __lmline_redact_clip_text 'test-marker' <<< 'synthetic text' >"$work/out" 2>"$work/err"; then
    fail 'invalid credential arguments file unexpectedly succeeded'
  else
    status=$?
  fi
  [[ $status == 1 ]] || fail 'credential arguments failure status changed'
  output=$(cat "$work/err")
  [[ "$output" == *"lmline: credential arguments file $diagnostic:"* ]] || fail 'credential arguments error lost its context'
  for control in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
    $'\342\200\xae' $'\001' $'\177' $'\t' $'\r' $'\n'; do
    [[ "$output" != *"$control"* ]] || fail 'credential arguments diagnostic leaked terminal controls or newlines'
  done
  [[ ! -s "$work/out" ]] || fail 'credential arguments error wrote to stdout'
}

control=$'\033[2J'
missing_path="$work/${control}missing-policy.tsv"
check_path_error "$missing_path" 'is not readable'

newline=$'\n'
invalid_path="$work/${control}bad${newline}policy.tsv"
printf 'mytool\t\t\t\tunknown-type\n' >"$invalid_path"
check_path_error "$invalid_path" 'has an invalid row'

mkdir "$work/no-awk"
printf '#!/bin/sh\nexit 127\n' >"$work/no-awk/awk"
chmod +x "$work/no-awk/awk"
status=0
if PATH="$work/no-awk:$PATH" LMLINE_CREDENTIAL_ARGUMENTS_FILE="$missing_path" \
  __lmline_redact_clip_text 'test-marker' <<< 'synthetic text' >"$work/out" 2>"$work/err"; then
  fail 'unreadable credential file unexpectedly succeeded without awk'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'credential file failure status changed without awk'
[[ $(cat "$work/err") == 'lmline: credential arguments file is not readable: [unavailable]' ]] ||
  fail 'credential path did not fail closed when display filtering failed'
[[ ! -s "$work/out" ]] || fail 'credential file error wrote to stdout without awk'

ok 'credential argument file paths are displayed safely on errors'
