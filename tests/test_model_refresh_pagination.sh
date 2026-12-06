#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: a partial catalog can remove models that were still advertised.

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-pagination-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
export LMLINE_CONFIG_DIR="$tmp/config" LMLINE_TEST_PAGES="$tmp"
unset LMLINE_MODELS_MAX_PAGES LMLINE_MODELS_PAGINATION
mkdir "$tmp/bin"
export PATH="$tmp/bin:$PATH"
cli="$repo_dir/lmline/lmline"
models="$LMLINE_CONFIG_DIR/models.tsv"
base=https://catalog.test.invalid/v1
url="$base/models?limit=2&after=seed%2fcursor&tag=a%26b&%61fter=duplicate&tag=c#view?after=fragment"
next="$base/models?limit=2&after=page%202%2F%2B%3F%26%23%25%0A%C3%A9&tag=a%26b&tag=c#view?after=fragment"
last="$base/models?limit=2&after=next&tag=a%26b&tag=c#view?after=fragment"

# Serve numbered pages and check private header-file transport without logging
# the header contents.
cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
[[ $1 == -q ]] || exit 8
state=${LMLINE_TEST_PAGES:?}
count=0
[[ ! -f $state/requests ]] || count=$(wc -l <"$state/requests")
url=${@: -1}
printf '%s\n' "$url" >>"$state/requests"
auth=0
while (($# > 1)); do
  if [[ $1 == -H && $2 == @* ]]; then
    grep -qx 'Authorization: Bearer SYNTHETIC-PAGE-HEADER' "${2#@}" || exit 9
    auth=1
  fi
  [[ $1 != *SYNTHETIC-PAGE-HEADER* ]] || exit 9
  shift
done
[[ $auth == 1 ]] || exit 9
page="$state/page$((count + 1))"
[[ -f $page ]] || { printf 'synthetic HTTP failure for %s\n' "$url" >&2; exit 22; }
cat "$page"
CURL
chmod +x "$tmp/bin/curl"

"$cli" endpoint add catalog "$base" --models-url "$url" \
  --models-jq '.entries[]' --models-prefix 'keep/' --models-include '(first|second|third|manual|blocked)' \
  --models-exclude 'blocked' >/dev/null
printf 'SYNTHETIC-PAGE-HEADER\n' | "$cli" endpoint set-secret catalog >/dev/null 2>/dev/null
"$cli" model add catalog obsolete >/dev/null
"$cli" model add catalog manual --api-format messages >/dev/null
"$cli" endpoint add other "$base" >/dev/null
"$cli" model add other untouched --api-format chat >/dev/null
cp "$models" "$tmp/original"

refresh() {
  rm -f "$tmp/requests"
  "$cli" model refresh catalog >"$tmp/output" 2>&1
}

expect_urls() {
  if (($# == 0)); then
    [[ ! -e "$tmp/requests" ]] || fail 'unexpected catalog request'
    return
  fi
  printf '%s\n' "$@" >"$tmp/expected"
  diff -u "$tmp/expected" "$tmp/requests" || fail 'catalog request URLs or count'
}

first='{"entries":["keep/first"],"has_more":true,"last_id":"page 2/+?&#%\né"}'
printf '%s\n' "$first" >"$tmp/page1"
printf '%s\n' '{"entries":["keep/second","manual","keep/blocked","keep/not-included"],"has_more":true,"last_id":"next"}' >"$tmp/page2"
printf '%s\n' '{"entries":["keep/third","keep/first"],"has_more":false,"last_id":null}' >"$tmp/page3"
LMLINE_MODELS_MAX_PAGES=3 refresh || fail "multi-page refresh: $(cat "$tmp/output")"
expect_urls "$url" "$next" "$last"
expected=$'catalog\tkeep/first\tchat\ncatalog\tkeep/second\tchat\ncatalog\tkeep/third\tchat\ncatalog\tmanual\tmessages\nother\tuntouched\tchat'
actual=$(awk -F '\t' 'BEGIN { OFS="\t" } {print $1,$2,$6}' "$models" | sort)
[[ $actual == "$expected" ]] || fail "merged rows do not match paginated imports and unfiltered membership: $actual"
! grep -Fq -e 'SYNTHETIC-PAGE-HEADER' -e 'after=' "$tmp/output" || fail 'request details leaked in progress output'

printf '%s\n' '{"entries":["keep/first"]}' >"$tmp/page1"
refresh || fail 'unpaginated refresh'
expect_urls "$url"
grep -q $'^catalog\tkeep/first\t' "$models" || fail 'unpaginated refresh did not import model'

cp "$tmp/original" "$models"
printf '%s\n' "$first" >"$tmp/page1"
reject() {
  local label=$1 diagnostic=$2
  shift 2
  if refresh; then fail "$label: refresh succeeded"; fi
  expect_urls "$@"
  grep -Fq "$diagnostic" "$tmp/output" || fail "$label: wrong diagnostic"
  ! grep -Fq -e 'SYNTHETIC-PAGE-HEADER' -e 'after=' -e 'catalog.test.invalid' "$tmp/output" || fail "$label: request details leaked"
  cmp -s "$tmp/original" "$models" || fail "$label: stored models changed"
}

for metadata in '"has_more":"true"' '"has_more":null' '"has_more":true' \
  '"has_more":true,"last_id":""' '"has_more":true,"last_id":42'; do
  printf '{"entries":["keep/second"],%s}\n' "$metadata" >"$tmp/page2"
  reject "$metadata" 'invalid model refresh response or pagination metadata' "$url" "$next"
done
printf '%s\n' '{"entries":["keep/second"],"has_more":true,"last_id":"next"}' >"$tmp/page2"
printf '%s\n' "$first" >"$tmp/page3"
reject 'repeated cursor' 'repeated model catalog cursor' "$url" "$next" "$last"
printf '%s\n' '{"entries":["keep/second"],"has_more":true,"last_id":"seed/cursor"}' >"$tmp/page2"
reject 'repeated initial cursor' 'repeated model catalog cursor' "$url" "$next"
LMLINE_MODELS_MAX_PAGES=1 reject 'page bound' 'exceeds LMLINE_MODELS_MAX_PAGES' "$url"
printf '{"entries":["keep/second"],"has_more":fal\000se}\n' >"$tmp/page2"
reject 'invalid JSON' 'invalid model refresh response or pagination metadata' "$url" "$next"
printf '%s\n' '{"entries":42}' >"$tmp/page2"
reject 'page extraction error' 'could not extract model IDs' "$url" "$next"
rm "$tmp/page2"
reject 'page HTTP error' 'failed to fetch page 2' "$url" "$next"

if "$cli" endpoint add catalog "$base" --models-pagination unknown >"$tmp/output" 2>&1; then
  fail 'invalid endpoint pagination mode accepted'
fi
url="$base/models?tag=a%26b&%6cimit=02&%6fffset=08&tag=c#view?offset=fragment"
next="$base/models?tag=a%26b&%6cimit=02&%6fffset=10&tag=c#view?offset=fragment"
last="$base/models?tag=a%26b&%6cimit=02&%6fffset=12&tag=c#view?offset=fragment"
"$cli" endpoint add catalog "$base" --models-url "$url" --models-pagination offset --models-jq '.data[]' >/dev/null
# Both updates rewrite the endpoint row and must preserve the pagination mode.
"$cli" endpoint add catalog "$base" --temperature 0.3 >/dev/null
printf 'SYNTHETIC-PAGE-HEADER\n' | "$cli" endpoint set-secret catalog >/dev/null 2>/dev/null
[[ $("$cli" endpoint list --raw | awk -F '\t' '$1 == "catalog" {print $15}') == offset ]] || fail 'endpoint list lost its pagination mode'
printf '%s\n' '{"data":["keep/first","drop/filtered"],"has_more":false}' >"$tmp/page1"
printf '%s\n' '{"data":["keep/second","manual"]}' >"$tmp/page2"
printf '%s\n' '{"data":["keep/third"],"has_more":true}' >"$tmp/page3"
LMLINE_MODELS_MAX_PAGES=3 refresh || fail "offset refresh: $(cat "$tmp/output")"
expect_urls "$url" "$next" "$last"
actual=$(awk -F '\t' 'BEGIN { OFS="\t" } {print $1,$2,$6}' "$models" | sort)
[[ $actual == "$expected" ]] || fail "offset catalog did not merge all pages: $actual"

cp "$tmp/original" "$models"
LMLINE_MODELS_MAX_PAGES=1 reject 'offset page bound' 'exceeds LMLINE_MODELS_MAX_PAGES' "$url"
for malformed in '{"data":' '{"data":{}}' '{"data":null}' '{"entries":[]}' '{"data":[]} {"data":[]}'; do
  printf '%s\n' "$malformed" >"$tmp/page2"
  reject 'bad offset page' 'invalid model refresh response or pagination metadata on page 2' "$url" "$next"
done
rm "$tmp/page2"
reject 'offset HTTP error' 'failed to fetch page 2' "$url" "$next"

for query in 'tag=a#limit=2' 'limit=0' 'limit=' 'limit=-1' 'limit=1.5' 'limit=2&%6cimit=2' \
    'limit=9223372036854775808' 'limit=2&offset' 'limit=2&offset=%2B1' 'limit=2&offset=0&%6fffset=0'; do
  "$cli" endpoint add catalog "$base" --models-url "$base/models?$query" >/dev/null
  reject "invalid offset query ($query)" 'invalid model catalog query'
done
url="$base/models?limit=2&offset=9223372036854775806"
"$cli" endpoint add catalog "$base" --models-url "$url" >/dev/null
reject 'offset overflow' 'model catalog offset exceeds the shell integer range' "$url"

"$cli" endpoint add catalog "$base" --models-pagination cursor >/dev/null
LMLINE_MODELS_MAX_PAGES=1 refresh || fail 'switched back to cursor with no next page'
expect_urls "$url"

ok 'model refresh supports cursor and offset pagination and commits only complete catalogs'
