#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-project-type.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
root="$work/project"
mkdir "$root"
: >"$root/marker"
safe_type=synthetic-project-type
unsafe_prefix=synthetic-unsafe-project-type
control=$'\033[2J'
printf '%s\tmarker\n%s%s\tmarker\n' "$safe_type" "$unsafe_prefix" "$control" >"$work/markers.tsv"

(
  cd -- "$root" || exit
  LMLINE_CONFIG_DIR="$work/config" LMLINE_PROJECT_MARKERS_FILE="$work/markers.tsv" \
    LMLINE_INCLUDE_PROJECT_CONTEXT=1 LMLINE_INCLUDE_SHELL_CONTEXT=0 \
    LMLINE_INCLUDE_CWD_CONTEXT=0 LMLINE_INCLUDE_GIT_CONTEXT=0 \
    LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 LMLINE_TOOL_MODE=none \
    "$repo_dir/lmline/lmline" context
) >"$work/out" 2>"$work/err" || fail 'context failed with a local project marker catalog'
output=$(cat "$work/out")
[[ "$output" == *'## project_type'* && "$output" == *"$safe_type"* ]] || fail 'ordinary project type label was lost'
[[ "$output" != *"$unsafe_prefix"* ]] || fail 'unsafe project type label reached context output'
assert_safe_text "$output" 'project type context output'
[[ ! -s "$work/err" ]] || fail 'valid project context wrote an error'

ok 'project context filters unsafe labels and retains ordinary labels'
