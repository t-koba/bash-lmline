#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-chatgpt-url-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/config"
cat >"$work/client.js" <<'JS'
require('fs').writeFileSync(process.env.LMLINE_TEST_CLIENT_MARKER, 'called');
JS

run_generate() {
  local base=$1 status=0
  LMLINE_CONFIG_DIR="$work/config" LMLINE_AUTH_MODE=chatgpt \
    LMLINE_BASE_URL="$base" LMLINE_MODEL=synthetic \
    LMLINE_CHATGPT_CLIENT="$work/client.js" LMLINE_TEST_CLIENT_MARKER="$work/client-called" \
    "$repo_dir/lmline/lmline" generate synthetic >"$work/out" 2>"$work/err" || status=$?
  [[ $status == 2 ]] || fail 'disallowed ChatGPT URL status changed'
  [[ ! -e "$work/client-called" ]] || fail 'ChatGPT client ran before URL rejection'
  [[ ! -s "$work/out" ]] || fail 'URL rejection wrote unexpected stdout'
  grep -Fq 'only the OpenAI API and a loopback proxy are allowed' "$work/err" ||
    fail 'ChatGPT URL rejection reason changed'
}

control=$'\033[2J'
run_generate "https://example.invalid/path${control}" || fail 'synthetic unsafe URL was not rejected'
! grep -Fq "$control" "$work/err" || fail 'ChatGPT URL diagnostic leaked a terminal escape'
grep -Fq 'https://example.invalid/path: only the OpenAI API' "$work/err" || fail 'safe URL context was lost'
! grep -Fq '[2J' "$work/err" || fail 'terminal escape payload was not removed'

run_generate 'https://example.invalid/path' || fail 'ordinary disallowed URL was not rejected'
grep -Fq 'https://example.invalid/path: only the OpenAI API' "$work/err" ||
  fail 'ordinary URL diagnostic text changed'

ok 'ChatGPT URL rejection diagnostics sanitize controls before any client access'
