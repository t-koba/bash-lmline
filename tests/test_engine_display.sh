#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# Exercise untrusted configuration diagnostics through dry-run/error paths only.
display_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-engine-display.XXXXXX")
trap 'rm -rf -- "$display_tmp"' EXIT
printf '\n' >"$display_tmp/line"
printf '## available_tools\n' >"$display_tmp/context"

assert_safe_one_line() {
  local file=$1 description=$2
  ! grep -Fq $'\033' "$file" || fail "$description forwards a terminal escape"
  [[ $(wc -l <"$file") -eq 1 ]] || fail "$description emits more than one line"
}

unsafe_header=$'Bad\033[2J\nforged=1'
status=0
LMLINE_CONFIG_DIR="$display_tmp/config" \
LMLINE_BASE_URL='https://api.example.invalid/v1' LMLINE_MODEL=synthetic \
LMLINE_AUTH_HEADER="$unsafe_header" \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$display_tmp/line" --context-file "$display_tmp/context" --n 1 --dry-run-payload \
  >"$display_tmp/header.out" 2>"$display_tmp/header.err" || status=$?
[[ $status == 2 ]] || fail "invalid auth header changes its rejection status"
assert_safe_one_line "$display_tmp/header.err" "invalid auth header diagnostic"
grep -Fq 'invalid LMLINE_AUTH_HEADER: Bad forged=1' "$display_tmp/header.err" \
  || fail "invalid auth header diagnostic loses ordinary text"
ok "engine validation diagnostics sanitize untrusted auth-header values"

unsafe_path=$display_tmp/$'missing\033[2J\nforged=1'
status=0
LMLINE_CONFIG_DIR="$display_tmp/config" \
LMLINE_BASE_URL='https://api.example.invalid/v1' LMLINE_MODEL=synthetic \
LMLINE_API_KEY_FILE="$unsafe_path" \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$display_tmp/line" --context-file "$display_tmp/context" --n 1 --dry-run-payload \
  >"$display_tmp/path.out" 2>"$display_tmp/path.err" || status=$?
[[ $status == 1 ]] || fail "unreadable key file changes its rejection status"
assert_safe_one_line "$display_tmp/path.err" "unreadable key-file diagnostic"
grep -Fq 'could not read LMLINE_API_KEY_FILE:' "$display_tmp/path.err" \
  || fail "unreadable key-file diagnostic loses its reason"
grep -Fq 'forged=1' "$display_tmp/path.err" \
  || fail "unreadable key-file diagnostic loses printable path text"
ok "engine validation diagnostics sanitize untrusted path values"

unsafe_base=$'https://api.openai.com/v1\033[2J\nforged=1'
LMLINE_CONFIG_DIR="$display_tmp/config" LMLINE_BASE_URL="$unsafe_base" \
LMLINE_MODEL=synthetic LMLINE_API_KEY_FILE='' \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$display_tmp/line" --context-file "$display_tmp/context" --n 1 --dry-run-payload \
  >"$display_tmp/base.out" 2>"$display_tmp/base.err"
assert_safe_one_line "$display_tmp/base.err" "missing-key warning"
grep -Fq 'warning: no API key configured for https://api.openai.com/v1 forged=1' "$display_tmp/base.err" \
  || fail "missing-key warning loses ordinary base URL text"
ok "engine warnings sanitize untrusted base URLs without contacting a provider"
