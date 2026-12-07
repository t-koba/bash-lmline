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
unset LMLINE_MODELS_MAX_PAGES LMLINE_MODELS_PAGINATION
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
  "${LMLINE_TEST_FIRST_URL:-$LMLINE_MODELS_URL}"|"$LMLINE_TEST_NEXT_URL"|"${LMLINE_TEST_LAST_URL:-}")
    [[ $globoff == 1 && $timeout == 17 && -z $payload ]] || exit 8
    page=$state/page1
    [[ $url != "$LMLINE_TEST_NEXT_URL" ]] || page=$state/page2
    [[ $url != "${LMLINE_TEST_LAST_URL:-}" ]] || page=$state/page3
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

# A custom selector over a top-level array remains valid for auto-discovery.
original_models_jq=$LMLINE_MODELS_JQ
export LMLINE_MODELS_JQ='.[]'
printf '%s\n' '[{"id":"keep/text","endpoints":["/responses"]}]' >"$tmp/page1"
LMLINE_MODELS_MAX_PAGES=1 run_engine || fail "top-level array discovery: $(cat "$tmp/error")"
expect_urls "$LMLINE_MODELS_URL" "$LMLINE_BASE_URL/responses"
[[ $(candidates_of <"$tmp/output") == 'echo discovered' ]] || fail 'top-level array inference candidate'
export LMLINE_MODELS_JQ=$original_models_jq

# Incidental nested method metadata cannot promote an embedding-only model.
printf '%s\n' '{"entries":[{"id":"keep/text","supportedGenerationMethods":["embedContent"],"ui":{"supportedGenerationMethods":["generateContent"]},"endpoints":["/responses"]}],"has_more":false}' >"$tmp/page1"
reject 'models endpoint returned no usable model id' "$LMLINE_MODELS_URL"

printf '%s\n' "$visual" >"$tmp/page1"
printf '%s\n' '{"entries":[{"id":"keep/visual-later","task":"image generation"}],"has_more":false}' >"$tmp/page2"
reject 'models endpoint returned no usable model id' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"

printf '%s\n' "$visual" >"$tmp/page1"
printf '{"entries":%s,"has_more":true,"last_id":42}\n' "$text" >"$tmp/page2"
reject 'invalid model discovery response or pagination metadata on page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"
# A usable model on a continued page still cannot bypass missing terminal
# metadata and start inference.
printf '%s\n' "$visual" >"$tmp/page1"
printf '%s\n' '{"entries":[{"id":"keep/text","endpoints":["/responses"]}]}' >"$tmp/page2"
reject 'invalid model discovery response or pagination metadata on page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"
printf '%s\n' "$visual" >"$tmp/page2"
reject 'repeated model catalog cursor on page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"
LMLINE_MODELS_MAX_PAGES=1 reject 'model discovery exceeds LMLINE_MODELS_MAX_PAGES' "$LMLINE_MODELS_URL"
LMLINE_MODELS_MAX_PAGES=0 reject 'expected a positive integer'
LMLINE_MODELS_MAX_PAGES=9223372036854775808 reject 'exceeds the shell integer range'
printf '%s\n' '{"private_body":"PRIVATE-BODY","has_more":false}' >"$tmp/page2"
reject 'could not extract model IDs from page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"
rm "$tmp/page2"
reject 'failed to fetch page 2' "$LMLINE_MODELS_URL" "$LMLINE_TEST_NEXT_URL"

LMLINE_MODELS_MAX_PAGES=0 run_engine --dry-run-payload || fail 'dry-run discovery'
[[ ! -s "$tmp/requests" ]] || fail 'dry-run made a provider request'
jq -e '.model == "<auto-discover>"' "$tmp/output" >/dev/null || fail 'dry-run model placeholder'
# Apply the endpoint's persisted mode through lmline use. No model is selected
# for these runs, and the offset is absent from the stored URL.
cli="$repo_dir/lmline/lmline"
catalog='https://catalog.test.invalid/[literal]?limit=2&tag=a%26b&tag=c'
fragment='#preview?offset=999'
export LMLINE_TEST_FIRST_URL="$catalog&offset=0$fragment"
export LMLINE_TEST_NEXT_URL="$catalog&offset=2$fragment"
export LMLINE_TEST_LAST_URL="$catalog&offset=4$fragment"
"$cli" endpoint add catalog "$LMLINE_BASE_URL" --models-url "$catalog$fragment" --models-pagination offset \
  --models-jq '.data[] | select(.id != "drop/text")' --models-prefix "$LMLINE_MODELS_PREFIX" \
  --models-include "$LMLINE_MODELS_INCLUDE" --models-exclude "$LMLINE_MODELS_EXCLUDE" >/dev/null
"$cli" model add catalog keep/text --api-format responses >/dev/null
"$cli" use catalog keep/text >/dev/null
"$cli" config unset LMLINE_MODEL
printf '%s\n' '{"data":[{"id":"keep/visual","task":"image generation"},{"id":"drop/text"}]}' >"$tmp/page1"
printf '%s\n' '{"data":[{"id":"keep/text","endpoints":["/responses"]}, {"id":"keep/skip-text"}]}' >"$tmp/page2"
# A later page that would fail must not be fetched once a usable model exists.
printf '%s\n' '{"data":{"private_body":"PRIVATE-BODY"}}' >"$tmp/page3"
LMLINE_MODELS_MAX_PAGES=3 run_engine || fail "offset discovery: $(cat "$tmp/error")"
expect_urls "$LMLINE_TEST_FIRST_URL" "$LMLINE_TEST_NEXT_URL" "$LMLINE_BASE_URL/responses"
[[ $(candidates_of <"$tmp/output") == 'echo discovered' ]] || fail 'offset discovery candidate'

# A full first page with a usable model stops without a second request.
printf '%s\n' '{"data":[{"id":"keep/text","endpoints":["/responses"]}, {"id":"keep/visual","task":"image generation"}]}' >"$tmp/page1"
printf '%s\n' '{"data":{"private_body":"PRIVATE-BODY"}}' >"$tmp/page2"
LMLINE_MODELS_MAX_PAGES=3 run_engine || fail "offset first-page discovery: $(cat "$tmp/error")"
expect_urls "$LMLINE_TEST_FIRST_URL" "$LMLINE_BASE_URL/responses"
[[ $(candidates_of <"$tmp/output") == 'echo discovered' ]] || fail 'offset first-page candidate'

# An oversized page is rejected even though exactly limit means more may exist.
printf '%s\n' '{"data":[{"id":"keep/visual","task":"image generation"}, {"id":"keep/text","endpoints":["/responses"]}, {"id":"keep/other"}]}' >"$tmp/page1"
reject 'invalid model discovery response or pagination metadata on page 1' "$LMLINE_TEST_FIRST_URL"

# Failures still surface when no usable model was found yet.
printf '%s\n' '{"data":[{"id":"keep/visual","task":"image generation"},{"id":"drop/text"}]}' >"$tmp/page1"
printf '%s\n' '{"data":[{"id":"keep/text","endpoints":["/responses"]}, {"id":"keep/skip-text"}]}' >"$tmp/page2"
LMLINE_MODELS_MAX_PAGES=1 reject 'model discovery exceeds LMLINE_MODELS_MAX_PAGES' "$LMLINE_TEST_FIRST_URL"
printf '%s\n' '{"data":{"private_body":"PRIVATE-BODY"}}' >"$tmp/page2"
reject 'invalid model discovery response or pagination metadata on page 2' "$LMLINE_TEST_FIRST_URL" "$LMLINE_TEST_NEXT_URL"
printf '%s\n' '{"data":[42]}' >"$tmp/page2"
reject 'model discovery could not extract model IDs from page 2' "$LMLINE_TEST_FIRST_URL" "$LMLINE_TEST_NEXT_URL"
rm "$tmp/page2"
reject 'failed to fetch page 2' "$LMLINE_TEST_FIRST_URL" "$LMLINE_TEST_NEXT_URL"
# A short page ends pagination: no usable model means failure without a third request.
printf '%s\n' '{"data":[{"id":"keep/visual","task":"image generation"},{"id":"drop/text"}]}' >"$tmp/page1"
printf '%s\n' '{"data":[{"id":"keep/visual","task":"image generation"}]}' >"$tmp/page2"
printf '%s\n' '{"data":{"private_body":"PRIVATE-BODY"}}' >"$tmp/page3"
reject 'models endpoint returned no usable model id' "$LMLINE_TEST_FIRST_URL" "$LMLINE_TEST_NEXT_URL"

"$cli" config set LMLINE_MODELS_URL "$catalog&offset=-1$fragment"
reject 'invalid model catalog query'
LMLINE_MODELS_MAX_PAGES=0 run_engine --dry-run-payload || fail 'offset dry-run validated the catalog URL'
[[ ! -s "$tmp/requests" ]] || fail 'offset dry-run made a provider request'

"$cli" endpoint add plain "$LMLINE_BASE_URL" >/dev/null
"$cli" model add plain keep/text >/dev/null
"$cli" use plain keep/text >/dev/null
grep -qx 'value=cursor' < <("$cli" config describe LMLINE_MODELS_PAGINATION) || fail 'pagination mode leaked across endpoints'

ok 'engine supports cursor and offset discovery and does not infer after a paging failure'
