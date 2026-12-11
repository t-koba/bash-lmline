#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-data-file-path.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
lmline=$repo_dir/lmline/lmline
control=$'\033[2J'
newline=$'\n'
unsafe_explicit="$work/${control}missing-suggestions.tsv"

status=0
if LMLINE_CONFIG_DIR="$work/config" LMLINE_SUGGESTED_COMMANDS_FILE="$unsafe_explicit" \
  LMLINE_INCLUDE_SUGGESTED_COMMANDS=1 LMLINE_INCLUDE_SHELL_CONTEXT=0 \
  LMLINE_INCLUDE_CWD_CONTEXT=0 LMLINE_INCLUDE_GIT_CONTEXT=0 LMLINE_INCLUDE_PROJECT_CONTEXT=0 \
  LMLINE_TOOL_MODE=none "$lmline" context >"$work/out" 2>"$work/err"; then
  fail 'context unexpectedly succeeded with a missing explicit data file'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'missing explicit data file changed the CLI failure status'
output=$(cat "$work/err")
[[ "$output" == *'suggested_commands file is not readable:'* && "$output" == *'missing-suggestions.tsv'* ]] || fail 'explicit data-file diagnostic lost its context'
for forbidden in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
  $'\342\200\xae' $'\001' $'\177' $'\t' $'\r' $'\n'; do
  [[ "$output" != *"$forbidden"* ]] || fail 'explicit data-file diagnostic leaked terminal controls or newlines'
done
[[ ! -s "$work/out" ]] || fail 'explicit data-file error wrote to stdout'

source "$repo_dir/lmline/context.bash"
plain_path="$work/plain-suggestions.tsv"
status=0
if __lmline_resolve_data_file sample "$plain_path" '' '' >"$work/out" 2>"$work/err"; then
  fail 'resolver unexpectedly succeeded with an ordinary missing path'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'ordinary missing path changed the failure status'
[[ $(cat "$work/err") == "lmline: sample file is not readable: $plain_path" ]] || fail 'resolver changed ordinary path diagnostics'

# The default-file branch uses the same safe path formatter.
unsafe_default="$work/default-${control}bad${newline}file.tsv"
status=0
if __lmline_resolve_data_file sample '' "$work/no-user/suggestions.tsv" "$unsafe_default" >"$work/out" 2>"$work/err"; then
  fail 'resolver unexpectedly succeeded with a missing default file'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'missing default data file changed its failure status'
output=$(cat "$work/err")
[[ "$output" == *'sample default file is missing or unreadable:'* ]] || fail 'default data-file diagnostic lost its context'
[[ "$output" == *'file.tsv' ]] || fail 'default data-file diagnostic lost its filename'
for forbidden in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
  $'\342\200\xae' $'\001' $'\177' $'\t' $'\r' $'\n'; do
  [[ "$output" != *"$forbidden"* ]] || fail 'default data-file diagnostic leaked terminal controls or newlines'
done

# config.bash is also sourced before context; missing the display helper must
# use a safe fallback instead of echoing the original path.
status=0
if bash -c 'source "$1"; __lmline_resolve_data_file sample "$2" "" ""' _ \
  "$repo_dir/lmline/config.bash" "$unsafe_explicit" >"$work/out" 2>"$work/err"; then
  fail 'resolver unexpectedly succeeded without display support'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'resolver fallback changed its failure status'
[[ $(cat "$work/err") == 'lmline: sample file is not readable: [unavailable]' ]] || fail 'resolver did not fail closed without display support'
[[ ! -s "$work/out" ]] || fail 'resolver fallback wrote to stdout'

ok 'data-file resolution errors display safe paths and retain failure status'
