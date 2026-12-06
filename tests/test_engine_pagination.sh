#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: discovery overlooks later usable models or starts inference after a catalog failure.

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-engine-pagination.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
export PATH="$tmp/bin:$PATH" LMLINE_TEST_PAGES="$tmp" LMLINE_CONFIG_DIR="$tmp/config"
export LMLINE_BASE_URL=https://inference.test.invalid/v1 LMLINE_AUTH_MODE=api-key LMLINE_API_KEY_FILE=''
export LMLINE_ENGINE_TIMEOUT=17 LMLINE_MODEL='' LMLINE_API_FORMAT=chat LMLINE_TOOL_MODE=none LMLINE_STREAM=0
export LMLINE_MODELS_URL='https://catalog.test.invalid/[literal]?tag=a%26b#preview'
export LMLINE_TEST_NEXT_URL='https://catalog.test.invalid/[literal]?tag=a%26b&after=cursor%20%2F%2B#preview'
export LMLINE_MODELS_JQ='if has("private_body") then error(.private_body) else .entries[] end'
export LMLINE_MODELS_PREFIX='keep/' LMLINE_MODELS_INCLUDE='(text|visual)' LMLINE_MODELS_EXCLUDE='skip'
unset LMLINE_MODELS_MAX_PAGES
: >"$tmp/line"
: >"$tmp/context"

cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
state=${LMLINE_TEST_PAGES:?}
url=${@: -1}
printf '%s\n' "$url" >>"$state/requests"
[[ $1 == -q ]] || exit 8
out= payload= timeout= globoff=0
while (($# > 1)); do
  case $1 in
    --max-time) timeout=$2; shift ;;
    --globoff) globoff=1 ;;
    -o) out=$2; shift ;;
    --data-binary) payload=${2#@}; shift ;;
  esac
  shift
done
case $url in
  "$LMLINE_MODELS_URL"|"$LMLINE_TEST_NEXT_URL")
    [[ $globoff == 1 && $timeout == 17 && -z $payload ]] || exit 8
    page=$state/page1
    [[ $url != "$LMLINE_TEST_NEXT_URL" ]] || page=$state/page2
    if [[ ! -f $page ]]; then
      printf 'synthetic PRIVATE-BODY HTTP error from %s\n' "$url" >&2
      exit 22
    fi
    cat "$page"
    ;;
  "$LMLINE_BASE_URL/responses")
    jq -e '.model == "keep/text" and (.input | type == "array")' "$payload" >/dev/null
    printf '{"model":"keep/text","output_text":"echo discovered"}\n' >"$out"
    printf '200\tapplication/json'
    ;;
  *) exit 8 ;;
esac
CURL
chmod +x "$tmp/bin/curl"

run_engine() {
  : >"$tmp/requests"
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
    --line-file "$tmp/line" --context-file "$tmp/context" --n 1 "$@" >"$tmp/output" 2>"$tmp/error"
}

expect_urls() {
  printf '%s\n' "$@" >"$tmp/expected"
  diff -u "$tmp/expected" "$tmp/requests" || fail 'discovery or inference request URLs/count'
}

reject() {
  local diagnostic=$1
  shift
  if run_engine; then fail "expected failure: $diagnostic"; fi
  if (($#)); then expect_urls "$@"; else [[ ! -s "$tmp/requests" ]] || fail 'unexpected request'; fi
  grep -Fq "$diagnostic" "$tmp/error" || fail "missing diagnostic: $diagnostic"
  ! grep -Fq -e 'catalog.test.invalid' -e 'cursor /+' -e 'cursor%20' -e 'PRIVATE-BODY' \
    "$tmp/output" "$tmp/error" || fail 'discovery leaked provider details'
}

visual='{"entries":[{"id":"keep/visual","task":"image generation"}],"has_more":true,"last_id":"cursor /+"}'
text='[{"id":"drop/text"},{"id":"keep/skip-text"},{"id":"keep/other"},{"id":"keep/text","endpoints":["/responses"]},{"id":"keep/text-later"}]'
printf '%s\n' "$visual" >"$tmp/page1"
printf '{"entries":%s,"has_more":true,"last_id":"unused"}\n' "$text" >"$tmp/page2"
LMLINE_MODELS_MAX_PAGES=2 run_engine || fail "paginated discovery: $(cat "$tmp/error")"
expect_urls "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL" "$LMLINE_BASE_URL/responses"
[[ $(candidates_of <"$tmp/output") == 'echo discovered' ]] || fail 'paginated inference candidate'

printf '{"entries":%s}\n' "$text" >"$tmp/page1"
LMLINE_MODELS_MAX_PAGES=1 run_engine || fail "unpaginated discovery: $(cat "$tmp/error")"
expect_urls "$LMLINE_MODELS_URL" "$LMLINE_BASE_URL/responses"
[[ $(candidates_of <"$tmp/output") == 'echo discovered' ]] || fail 'unpaginated inference candidate'

printf '%s\n' "$visual" >"$tmp/page1"
printf '%s\n' '{"entries":[{"id":"keep/visual-later","task":"image generation"}],"has_more":false}' >"$tmp/page2"
reject 'models endpoint returned no usable model id' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"

printf '%s\n' "$visual" >"$tmp/page1"
printf '{"entries":%s,"has_more":true,"last_id":42}\n' "$text" >"$tmp/page2"
reject 'invalid model discovery response or pagination metadata on page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"
printf '%s\n' "$visual" >"$tmp/page2"
reject 'repeated model catalog cursor on page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"
LMLINE_MODELS_MAX_PAGES=1 reject 'model discovery exceeds LMLINE_MODELS_MAX_PAGES' "$LMLINE_MODELS_URL"
LMLINE_MODELS_MAX_PAGES=0 reject 'expected a positive integer'
LMLINE_MODELS_MAX_PAGES=9223372036854775808 reject 'exceeds the shell integer range'
printf '%s\n' '{"private_body":"PRIVATE-BODY"}' >"$tmp/page2"
reject 'could not extract model IDs from page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"
rm "$tmp/page2"
reject 'failed to fetch page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"

LMLINE_MODELS_MAX_PAGES=0 run_engine --dry-run-payload || fail 'dry-run discovery'
[[ ! -s "$tmp/requests" ]] || fail 'dry-run made a provider request'
jq -e '.model == "<auto-discover>"' "$tmp/output" >/dev/null || fail 'dry-run model placeholder'
ok 'engine paginates until a usable model, or fails without inference'
