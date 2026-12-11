#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-lock-path.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
source "$repo_dir/lmline/context.bash"
unset LMLINE_NO_LOCK
control=$'\033[2J'

check_safe_path() {
  local output=$1 phrase=$2 marker=$3 forbidden
  [[ "$output" == *"$phrase"* && "$output" == *"$marker"* ]] || fail 'lock diagnostic lost its path context'
  for forbidden in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
    $'\342\200\xae' $'\001' $'\177' $'\t' $'\r' $'\n'; do
    [[ "$output" != *"$forbidden"* ]] || fail 'lock diagnostic leaked terminal controls or newlines'
  done
}

lockdir="$work/lock-${control}held"
mkdir "$lockdir"
status=0
if __lmline_lock_acquire "$lockdir" 0 >"$work/out" 2>"$work/err"; then
  fail 'lock acquisition unexpectedly succeeded for an existing lock'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'lock acquisition failure status changed'
output=$(cat "$work/err")
check_safe_path "$output" 'config is locked by another lmline process' "$work/lock-"
[[ -d "$lockdir" ]] || fail 'failed acquisition changed the existing lock'

printf '0\n' >"$lockdir/pid"
__lmline_lock_release "$lockdir" >"$work/out" 2>"$work/err" || fail 'non-owner lock release changed status'
output=$(cat "$work/err")
check_safe_path "$output" 'is not owned by this process' "$work/lock-"
[[ -d "$lockdir" ]] || fail 'non-owner lock release removed the lock'

# Malformed pid records are not valid holder identifiers and must not be
# reflected as arbitrary terminal text.
malformed_lockdir="$work/malformed-owner.lock"
mkdir "$malformed_lockdir"
printf '%s\n' $'\033[31m999\033[0m' >"$malformed_lockdir/pid"
__lmline_lock_release "$malformed_lockdir" >"$work/out" 2>"$work/err" || fail 'malformed owner release changed status'
output=$(cat "$work/err")
check_safe_path "$output" 'is not owned by this process' "$malformed_lockdir"
[[ "$output" == *'holder unknown'* ]] || fail 'malformed owner was not reported as unknown'
[[ -d "$malformed_lockdir" ]] || fail 'malformed owner release removed the lock'

blocked_root="$work/blocker-${control}"
printf 'file\n' >"$blocked_root"
status=0
if __lmline_lock_acquire "$blocked_root/subdir/lock" 0 >"$work/out" 2>"$work/err"; then
  fail 'lock acquisition unexpectedly succeeded below a file'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'config-directory creation failure status changed'
output=$(cat "$work/err")
check_safe_path "$output" 'could not create config directory' "$work/blocker-"

# Exercise the CLI's lazy display-support loader before context.bash is needed.
cli_blocker="$work/cli-blocker-${control}"
printf 'file\n' >"$cli_blocker"
status=0
if LMLINE_CONFIG_DIR="$cli_blocker/config" LMLINE_LOCK_TIMEOUT=0 \
  "$repo_dir/lmline/lmline" config set LMLINE_PROGRESS no >"$work/out" 2>"$work/err"; then
  fail 'config set unexpectedly succeeded below a file'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'config set directory failure status changed'
output=$(cat "$work/err")
check_safe_path "$output" 'could not create config directory' "$work/cli-blocker-"
[[ ! -s "$work/out" ]] || fail 'config set path error wrote to stdout'

ok 'config lock paths are displayed safely without changing ownership behavior'
