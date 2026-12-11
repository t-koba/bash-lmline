#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-support-path.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
control=$'\033[2J'
install_root="$work/install-${control}"
mkdir "$install_root"
physical_install_root=$(cd -P -- "$install_root" && pwd -P)
safe_physical_install_root=${physical_install_root//"$control"/}

check_missing_support() {
  local module=$1 status=0 output forbidden install="$install_root/$1"
  cp -R "$repo_dir/lmline" "$install"
  rm -f -- "$install/$module"
  if LMLINE_CONFIG_DIR="$work/config" "$install/lmline" command-info missing-command >"$work/out" 2>"$work/err"; then
    fail 'CLI unexpectedly succeeded with a missing support file'
  else
    status=$?
  fi
  [[ $status == 1 ]] || fail 'missing support file changed the CLI failure status'
  output=$(cat "$work/err")
  [[ "$output" == *'lmline: required support file missing:'* && "$output" == *"$module"* ]] || fail 'missing support diagnostic lost its filename'
  [[ "$module" != actions.bash || "$output" == *"$safe_physical_install_root"* ]] || fail 'missing support diagnostic lost its safe installation path'
  for forbidden in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
    $'\342\200\xae' $'\001' $'\177' $'\t' $'\r' $'\n'; do
    [[ "$output" != *"$forbidden"* ]] || fail 'missing support diagnostic leaked terminal controls or newlines'
  done
  [[ ! -s "$work/out" ]] || fail 'missing support diagnostic wrote to stdout'
}

check_missing_support context.bash
check_missing_support actions.bash

ok 'missing support-file paths are displayed safely'
