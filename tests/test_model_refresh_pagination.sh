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
"$cli" model add catalog obsolete --api-format chat >/dev/null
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
partial_cursor_expected=$'catalog\tkeep/first\tchat\ncatalog\tkeep/second\tchat\ncatalog\tkeep/third\tchat\ncatalog\tmanual\tmessages\ncatalog\tobsolete\tchat\nother\tuntouched\tchat'
actual=$(awk -F '\t' 'BEGIN { OFS="\t" } {print $1,$2,$6}' "$models" | sort)
[[ $actual == "$partial_cursor_expected" ]] || fail "partial cursor refresh pruned unseen models or merged rows incorrectly: $actual"
grep -Fq '(3 added, 0 updated, 0 removed)' "$tmp/output" || fail 'partial cursor refresh reported removals'
! grep -Fq -e 'SYNTHETIC-PAGE-HEADER' -e 'after=' "$tmp/output" || fail 'request details leaked in progress output'

printf '%s\n' '{"entries":["keep/first"]}' >"$tmp/page1"
refresh || fail 'unpaginated refresh'
expect_urls "$url"
grep -q $'^catalog\tkeep/first\t' "$models" || fail 'unpaginated refresh did not import model'

# URL-encoded cursor keys are still partial starts, even when they are the
# only cursor parameter in the configured URL.
encoded_after_url="$base/models?limit=2&%61fter=seed&tag=c#view?after=fragment"
"$cli" endpoint add catalog "$base" --models-url "$encoded_after_url" --models-pagination cursor >/dev/null
printf '%s\n' '{"entries":["keep/first"]}' >"$tmp/page1"
refresh || fail "encoded cursor start refresh: $(cat "$tmp/output")"
expect_urls "$encoded_after_url"
grep -q $'^catalog\tobsolete\t' "$models" || fail 'encoded initial cursor caused pruning of an unseen model'

# A URL with a nonzero offset stays partial if the endpoint was left in the
# default cursor mode; it must not prune rows from the skipped prefix.
cursor_offset_url="$base/models?limit=2&%6fffset=01#view?offset=fragment"
"$cli" endpoint add catalog "$base" --models-url "$cursor_offset_url" --models-pagination cursor >/dev/null
printf '%s\n' '{"entries":["keep/first"]}' >"$tmp/page1"
refresh || fail "cursor-mode offset refresh: $(cat "$tmp/output")"
expect_urls "$cursor_offset_url"
grep -q $'^catalog\tobsolete\t' "$models" || fail 'cursor-mode nonzero offset caused pruning of an unseen model'

# Even offset=0 can be a single limited page if cursor mode is selected, so
# preserve unseen rows rather than treating the response as a full catalog.
cursor_zero_offset_url="$base/models?limit=2&%6fffset=00#view?offset=fragment"
"$cli" endpoint add catalog "$base" --models-url "$cursor_zero_offset_url" --models-pagination cursor >/dev/null
printf '%s\n' '{"entries":["keep/first"]}' >"$tmp/page1"
refresh || fail "cursor-mode zero-offset refresh: $(cat "$tmp/output")"
expect_urls "$cursor_zero_offset_url"
grep -q $'^catalog\tobsolete\t' "$models" || fail 'cursor-mode zero offset caused pruning of an unseen model'

# A cursor-mode limit URL is ambiguous if the server omits has_more metadata.
cursor_limit_url="$base/models?%6cimit=2#view?limit=fragment"
"$cli" endpoint add catalog "$base" --models-url "$cursor_limit_url" --models-pagination cursor >/dev/null
printf '%s\n' '{"entries":["keep/first"]}' >"$tmp/page1"
refresh || fail "cursor-mode limit-only refresh: $(cat "$tmp/output")"
expect_urls "$cursor_limit_url"
grep -q $'^catalog\tobsolete\t' "$models" || fail 'cursor-mode limit-only response without has_more pruned an unseen model'
grep -Fq '0 removed' "$tmp/output" || fail 'partial cursor-mode limit refresh reported removals'

# A cursor URL without an initial `after` traverses the catalog from its start,
# so a model absent from every successfully fetched page is removable.
full_cursor_url="$base/models?limit=2&tag=a%26b&tag=c#view?after=fragment"
full_cursor_next="$base/models?limit=2&tag=a%26b&tag=c&after=page%202%2F%2B%3F%26%23%25%0A%C3%A9#view?after=fragment"
full_cursor_last="$base/models?limit=2&tag=a%26b&tag=c&after=next#view?after=fragment"
"$cli" endpoint add catalog "$base" --models-url "$full_cursor_url" --models-pagination cursor >/dev/null
printf '%s\n' "$first" >"$tmp/page1"
printf '%s\n' '{"entries":["keep/second","manual","keep/blocked","keep/not-included"],"has_more":true,"last_id":"next"}' >"$tmp/page2"
printf '%s\n' '{"entries":["keep/third","keep/first"],"has_more":false,"last_id":null}' >"$tmp/page3"
refresh || fail "complete cursor refresh: $(cat "$tmp/output")"
expect_urls "$full_cursor_url" "$full_cursor_next" "$full_cursor_last"
actual=$(awk -F '\t' 'BEGIN { OFS="\t" } {print $1,$2,$6}' "$models" | sort)
[[ $actual == "$expected" ]] || fail "complete cursor refresh did not reconcile removals: $actual"
grep -Fq '1 removed' "$tmp/output" || fail 'complete cursor refresh did not report the removed model'

# After following a cursor, a later response without has_more is not proof
# that the traversal reached its terminal page. Reject it before merging.
missing_terminal_url="$base/models?tag=synthetic"
missing_terminal_next="$base/models?tag=synthetic&after=next"
"$cli" endpoint add catalog "$base" --models-url "$missing_terminal_url" --models-pagination cursor >/dev/null
"$cli" model add catalog keep/third --temperature 0.5 --api-format chat >/dev/null
cp "$models" "$tmp/missing-terminal-before"
printf '%s\n' '{"entries":["keep/first"],"has_more":true,"last_id":"next"}' >"$tmp/page1"
printf '%s\n' '{"entries":["keep/second"]}' >"$tmp/page2"
printf '%s\n' '{"entries":["keep/third"],"has_more":false,"last_id":null}' >"$tmp/page3"
if refresh; then fail 'missing has_more after a cursor continuation was accepted'; fi
expect_urls "$missing_terminal_url" "$missing_terminal_next"
grep -Fq 'invalid model refresh response or pagination metadata on page 2' "$tmp/output" || fail 'missing terminal metadata reported the wrong diagnostic'
cmp -s "$tmp/missing-terminal-before" "$models" || fail 'malformed cursor traversal changed stored models or settings'

cp "$tmp/original" "$models"
"$cli" endpoint add catalog "$base" --models-url "$url" --models-pagination cursor >/dev/null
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
printf '%s\n' '{"entries":["keep/first"],"has_more":false}' '{"entries":["keep/second"],"has_more":false}' >"$tmp/page1"
reject 'multiple response documents' 'invalid model refresh response or pagination metadata' "$url"
printf '%s\n' "$first" >"$tmp/page1"
printf '%s\n' '{"entries":42,"has_more":false}' >"$tmp/page2"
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
partial_offset_expected=$'catalog\tkeep/first\tchat\ncatalog\tkeep/second\tchat\ncatalog\tkeep/third\tchat\ncatalog\tmanual\tmessages\ncatalog\tobsolete\tchat\nother\tuntouched\tchat'
actual=$(awk -F '\t' 'BEGIN { OFS="\t" } {print $1,$2,$6}' "$models" | sort)
[[ $actual == "$partial_offset_expected" ]] || fail "partial offset refresh pruned unseen models or merged rows incorrectly: $actual"
grep -Fq '0 removed' "$tmp/output" || fail 'partial offset refresh reported removals'

# A full offset traversal from zero still removes IDs absent from every page
# and preserves settings for models that remain in the catalog.
"$cli" model add catalog keep/first --temperature 0.3 --api-format chat >/dev/null
offset_full_url="$base/models?tag=a%26b&%6cimit=02&%6fffset=00&tag=c#view?offset=fragment"
offset_full_next="$base/models?tag=a%26b&%6cimit=02&%6fffset=2&tag=c#view?offset=fragment"
offset_full_last="$base/models?tag=a%26b&%6cimit=02&%6fffset=4&tag=c#view?offset=fragment"
"$cli" endpoint add catalog "$base" --models-url "$offset_full_url" --models-pagination offset >/dev/null
url=$offset_full_url
next=$offset_full_next
last=$offset_full_last
printf '%s\n' '{"data":["keep/first","drop/filtered"],"has_more":false}' >"$tmp/page1"
printf '%s\n' '{"data":["keep/second","manual"]}' >"$tmp/page2"
printf '%s\n' '{"data":["keep/third"],"has_more":true}' >"$tmp/page3"
LMLINE_MODELS_MAX_PAGES=3 refresh || fail "complete offset refresh: $(cat "$tmp/output")"
expect_urls "$url" "$next" "$last"
actual=$(awk -F '\t' 'BEGIN { OFS="\t" } {print $1,$2,$6}' "$models" | sort)
[[ $actual == "$expected" ]] || fail "complete offset refresh did not reconcile removals: $actual"
grep -q $'^catalog\tkeep/first\t0.3\t' "$models" || fail 'complete offset refresh lost saved model settings'
grep -Fq '1 removed' "$tmp/output" || fail 'complete offset refresh did not report the removed model'

# A suffix refresh must preserve a stored model from a skipped offset page.
partial_url="$base/models?limit=1&offset=1"
partial_next="$base/models?limit=1&offset=2"
partial_last="$base/models?limit=1&offset=3"
"$cli" endpoint add catalog "$base" --models-url "$partial_url" --models-pagination offset >/dev/null
url=$partial_url
next=$partial_next
last=$partial_last
printf '%s\n' '{"data":["keep/second"]}' >"$tmp/page1"
printf '%s\n' '{"data":["keep/third"]}' >"$tmp/page2"
printf '%s\n' '{"data":[]}' >"$tmp/page3"
LMLINE_MODELS_MAX_PAGES=3 refresh || fail "partial suffix refresh: $(cat "$tmp/output")"
expect_urls "$url" "$next" "$last"
grep -q $'^catalog\tkeep/first\t0.3\t' "$models" || fail 'partial suffix refresh deleted a model from the skipped page or lost its settings'
grep -Fq '0 removed' "$tmp/output" || fail 'partial suffix refresh reported removals'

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
printf '%s\n' '{"data":["keep/first","drop/filtered"],"has_more":false}' >"$tmp/page1"
reject 'offset overflow' 'model catalog offset exceeds the shell integer range' "$url"

"$cli" endpoint add catalog "$base" --models-pagination cursor >/dev/null
LMLINE_MODELS_MAX_PAGES=1 refresh || fail 'switched back to cursor with no next page'
expect_urls "$url"

# A terminal page with valid pagination metadata but no interpretable default
# envelope must fail before merging, while an explicit empty data array is a
# valid empty page that can reconcile membership.
envelope_url="$base/models?tag=envelope"
envelope_next="$base/models?tag=envelope&after=next"
"$cli" endpoint add envelope "$base" --models-url "$envelope_url" --models-pagination cursor >/dev/null
printf 'SYNTHETIC-PAGE-HEADER\n' | "$cli" endpoint set-secret envelope >/dev/null 2>/dev/null
"$cli" model add envelope keep-a --temperature 0.5 --api-format chat >/dev/null
"$cli" model add envelope stale --api-format chat >/dev/null
cp "$models" "$tmp/envelope-before"
printf '%s\n' '{"data":[{"id":"keep-a"}],"has_more":true,"last_id":"next"}' >"$tmp/page1"
printf '%s\n' '{"has_more":false,"status":"catalog unavailable"}' >"$tmp/page2"
rm -f "$tmp/requests"
if LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh envelope >"$tmp/output" 2>&1; then
  fail 'clipped terminal page without a default envelope was accepted'
fi
printf '%s\n' "$envelope_url" "$envelope_next" >"$tmp/expected"
diff -u "$tmp/expected" "$tmp/requests" || fail 'clipped terminal catalog request URLs or count'
grep -Fq 'invalid model refresh response or pagination metadata on page 2' "$tmp/output" || fail 'clipped terminal page reported the wrong diagnostic'
! grep -Fq -e 'SYNTHETIC-PAGE-HEADER' -e 'after=' -e 'catalog.test.invalid' "$tmp/output" || fail 'clipped terminal request details leaked'
cmp -s "$tmp/envelope-before" "$models" || fail 'clipped terminal page changed stored models or settings'
# A collection envelope with malformed nonempty members is not evidence of
# absence, even when the membership extractor would silently drop those rows.
for invalid_row in null '[]' '{}' false 42 '""' '{"id":""}' '{"id":{}}' '{"id":[]}' '{"id":true}'; do
  printf '{"data":[%s],"has_more":false}\n' "$invalid_row" >"$tmp/page2"
  rm -f "$tmp/requests"
  if LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh envelope >"$tmp/output" 2>&1; then
    fail "malformed catalog member $invalid_row was accepted"
  fi
  printf '%s\n' "$envelope_url" "$envelope_next" >"$tmp/expected"
  diff -u "$tmp/expected" "$tmp/requests" || fail "malformed catalog member $invalid_row request URLs or count"
  grep -Fq 'invalid model refresh response or pagination metadata on page 2' "$tmp/output" || fail "malformed catalog member $invalid_row reported the wrong diagnostic"
  cmp -s "$tmp/envelope-before" "$models" || fail "malformed catalog member $invalid_row changed stored models or settings"
done
# Numeric object IDs have historically been stringified and remain supported.
"$cli" model add envelope 123 --temperature 0.3 --api-format chat >/dev/null
printf '%s\n' '{"data":[{"id":"keep-a"}],"has_more":true,"last_id":"next"}' >"$tmp/page1"
printf '%s\n' '{"data":[{"id":123}],"has_more":false}' >"$tmp/page2"
rm -f "$tmp/requests"
LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh envelope >"$tmp/output" 2>&1 || fail "numeric object ID: $(cat "$tmp/output")"
grep -q $'^envelope\t123\t0.3\t' "$models" || fail 'numeric object ID did not retain its existing string form'
grep -q $'^envelope\tkeep-a\t0.5\t' "$models" || fail 'numeric object ID page removed a valid prior-page row'
printf '%s\n' '{"data":[],"has_more":false}' >"$tmp/page2"
rm -f "$tmp/requests"
LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh envelope >"$tmp/output" 2>&1 || fail "explicit empty data page refresh: $(cat "$tmp/output")"
printf '%s\n' "$envelope_url" "$envelope_next" >"$tmp/expected"
diff -u "$tmp/expected" "$tmp/requests" || fail 'explicit empty page catalog request URLs or count'
grep -q $'^envelope\tkeep-a\t0.5\t' "$models" || fail 'explicit empty page lost surviving model settings'
! grep -q $'^envelope\tstale\t' "$models" || fail 'explicit empty page did not reconcile removals'
grep -Fq '1 removed' "$tmp/output" || fail 'explicit empty page did not report the removed model'
"$cli" model add envelope empty-object-stale --temperature 0.6 --api-format chat >/dev/null
printf '%s\n' '{"data":{},"has_more":false}' >"$tmp/page2"
rm -f "$tmp/requests"
LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh envelope >"$tmp/output" 2>&1 || fail "explicit empty object page: $(cat "$tmp/output")"
grep -q $'^envelope\tkeep-a\t0.5\t' "$models" || fail 'explicit empty object lost surviving model settings'
! grep -q $'^envelope\tempty-object-stale\t' "$models" || fail 'explicit empty object did not reconcile removals'

# The default selector also supports object-valued collections.
"$cli" model add envelope map-model --temperature 0.7 --api-format chat >/dev/null
"$cli" model add envelope old-map --api-format chat >/dev/null
printf '%s\n' '{"data":{"entry":{"id":"map-model"}},"has_more":false}' >"$tmp/page1"
rm -f "$tmp/requests"
LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh envelope >"$tmp/output" 2>&1 || fail "object-valued default collection: $(cat "$tmp/output")"
printf '%s\n' "$envelope_url" >"$tmp/expected"
diff -u "$tmp/expected" "$tmp/requests" || fail 'object-valued catalog request URL or count'
grep -q $'^envelope\tmap-model\t0.7\t' "$models" || fail 'object-valued collection lost surviving model settings'
! grep -q $'^envelope\tkeep-a\t' "$models" || fail 'object-valued collection did not reconcile stale model'

# Nested result.models and result.data collections remain recognized and each
# membership row is validated before a cursor page can merge.
"$cli" model add envelope nested-model --temperature 0.8 --api-format chat >/dev/null
"$cli" model add envelope nested-data-model --temperature 0.9 --api-format chat >/dev/null
"$cli" model add envelope old-result --api-format chat >/dev/null
printf '%s\n' '{"result":{"models":[{"id":"nested-model"}],"data":[{"id":"nested-data-model"}]},"has_more":false}' >"$tmp/page1"
rm -f "$tmp/requests"
LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh envelope >"$tmp/output" 2>&1 || fail "nested result collections: $(cat "$tmp/output")"
grep -q $'^envelope\tnested-model\t0.8\t' "$models" || fail 'nested result.models lost surviving settings'
grep -q $'^envelope\tnested-data-model\t0.9\t' "$models" || fail 'nested result.data lost surviving settings'
! grep -q $'^envelope\told-result\t' "$models" || fail 'nested result collections did not reconcile stale model'
"$cli" model add envelope nested-stale --temperature 0.4 --api-format chat >/dev/null
cp "$models" "$tmp/nested-malformed-before"
printf '%s\n' '{"result":{"models":[{"id":"nested-model"}]},"has_more":true,"last_id":"next"}' >"$tmp/page1"
printf '%s\n' '{"result":{"models":[{"id":"nested-model"}],"data":[null]},"has_more":false}' >"$tmp/page2"
rm -f "$tmp/requests"
if LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh envelope >"$tmp/output" 2>&1; then
  fail 'malformed nested result member was accepted'
fi
cmp -s "$tmp/nested-malformed-before" "$models" || fail 'malformed nested result member changed stored models or settings'

# A custom optional selector with no result cannot prove that old models disappeared.
custom_empty_url="$base/models?tag=custom-empty"
custom_empty_next="$base/models?tag=custom-empty&after=next"
"$cli" endpoint add custom-empty "$base" --models-url "$custom_empty_url" --models-jq '.entries[]?' --models-pagination cursor >/dev/null
printf 'SYNTHETIC-PAGE-HEADER\n' | "$cli" endpoint set-secret custom-empty >/dev/null 2>/dev/null
"$cli" model add custom-empty old-model --temperature 0.4 --api-format chat >/dev/null
printf '%s\n' '{"entries":["new-model"],"has_more":true,"last_id":"next"}' >"$tmp/page1"
printf '%s\n' '{"has_more":false,"status":"catalog unavailable"}' >"$tmp/page2"
rm -f "$tmp/requests"
LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh custom-empty >"$tmp/output" 2>&1 || fail "empty custom-selector page: $(cat "$tmp/output")"
printf '%s\n' "$custom_empty_url" "$custom_empty_next" >"$tmp/expected"
diff -u "$tmp/expected" "$tmp/requests" || fail 'custom-selector catalog request URLs or count'
grep -q $'^custom-empty\tnew-model\t' "$models" || fail 'custom selector did not import discovered model'
grep -q $'^custom-empty\told-model\t0.4\t' "$models" || fail 'empty custom-selector page pruned an unproven model'
grep -Fq '0 removed' "$tmp/output" || fail 'empty custom-selector page reported removals'

# A custom selector must prove every emitted row is interpretable before it
# can prune: a terminal null alongside a valid ID is not evidence of absence.
custom_mixed_url="$base/models?tag=custom-mixed"
custom_mixed_next="$base/models?tag=custom-mixed&after=next"
"$cli" endpoint add custom-mixed "$base" --models-url "$custom_mixed_url" --models-jq '.entries[]?' --models-pagination cursor >/dev/null
printf 'SYNTHETIC-PAGE-HEADER\n' | "$cli" endpoint set-secret custom-mixed >/dev/null 2>/dev/null
"$cli" model add custom-mixed keep-last --temperature 0.5 --api-format chat >/dev/null
"$cli" model add custom-mixed old-model --temperature 0.4 --api-format chat >/dev/null
cp "$models" "$tmp/custom-mixed-before"
printf '%s\n' '{"entries":["keep-last"],"has_more":true,"last_id":"next"}' >"$tmp/page1"
printf '%s\n' '{"entries":["keep-last",null],"has_more":false}' >"$tmp/page2"
rm -f "$tmp/requests"
if LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh custom-mixed >"$tmp/output" 2>&1; then
  fail 'mixed custom-selector page with null was accepted'
fi
printf '%s\n' "$custom_mixed_url" "$custom_mixed_next" >"$tmp/expected"
diff -u "$tmp/expected" "$tmp/requests" || fail 'mixed custom-selector catalog request URLs or count'
grep -Fq 'invalid model refresh response or pagination metadata on page 2' "$tmp/output" || fail 'mixed custom-selector page reported the wrong diagnostic'
! grep -Fq -e 'SYNTHETIC-PAGE-HEADER' -e 'after=' -e 'catalog.test.invalid' "$tmp/output" || fail 'mixed custom-selector request details leaked'
cmp -s "$tmp/custom-mixed-before" "$models" || fail 'mixed custom-selector page changed stored models or settings'
grep -q $'^custom-mixed\tkeep-last\t0.5\t' "$models" || fail 'mixed custom-selector page lost surviving model settings'
grep -q $'^custom-mixed\told-model\t0.4\t' "$models" || fail 'mixed custom-selector page pruned an unproven model'
# Other uninterpretable custom rows also fail before state changes.
for invalid_row in '42' '""' '{}' '{"id":""}' '{"id":{}}' '{"id":[]}' '{"id":true}' '{"foo":"bar"}' 'false' '[1,2]'; do
  printf '{"entries":["keep-last",%s],"has_more":false}\n' "$invalid_row" >"$tmp/page2"
  rm -f "$tmp/requests"
  if LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh custom-mixed >"$tmp/output" 2>&1; then
    fail "malformed custom-selector member $invalid_row was accepted"
  fi
  printf '%s\n' "$custom_mixed_url" "$custom_mixed_next" >"$tmp/expected"
  diff -u "$tmp/expected" "$tmp/requests" || fail "malformed custom-selector member $invalid_row request URLs or count"
  grep -Fq 'invalid model refresh response or pagination metadata on page 2' "$tmp/output" || fail "malformed custom-selector member $invalid_row reported the wrong diagnostic"
  cmp -s "$tmp/custom-mixed-before" "$models" || fail "malformed custom-selector member $invalid_row changed stored models or settings"
done
# Numeric object IDs remain supported and fully valid custom pages still prune.
"$cli" model add custom-mixed 123 --temperature 0.3 --api-format chat >/dev/null
printf '%s\n' '{"entries":[{"id":123}],"has_more":true,"last_id":"next"}' >"$tmp/page1"
printf '%s\n' '{"entries":["keep-last"],"has_more":false}' >"$tmp/page2"
rm -f "$tmp/requests"
LMLINE_MODELS_MAX_PAGES=3 "$cli" model refresh custom-mixed >"$tmp/output" 2>&1 || fail "numeric custom-selector refresh: $(cat "$tmp/output")"
printf '%s\n' "$custom_mixed_url" "$custom_mixed_next" >"$tmp/expected"
diff -u "$tmp/expected" "$tmp/requests" || fail 'numeric custom-selector catalog request URLs or count'
grep -q $'^custom-mixed\t123\t0.3\t' "$models" || fail 'numeric custom-selector ID did not retain its existing string form'
grep -q $'^custom-mixed\tkeep-last\t0.5\t' "$models" || fail 'valid custom-selector page lost surviving model settings'
! grep -q $'^custom-mixed\told-model\t' "$models" || fail 'valid custom-selector page did not reconcile removals'
grep -Fq '1 removed' "$tmp/output" || fail 'valid custom-selector page did not report the removed model'

# A custom selector over a top-level array remains valid for model refresh.
array_url="$base/array"
"$cli" endpoint add array "$base" --models-url "$array_url" --models-jq '.[]' --models-pagination cursor >/dev/null
printf 'SYNTHETIC-PAGE-HEADER\n' | "$cli" endpoint set-secret array >/dev/null 2>/dev/null
"$cli" model add array array-old --temperature 0.4 --api-format chat >/dev/null
printf '%s\n' '[{"id":"array-new"}]' >"$tmp/page1"
rm -f "$tmp/requests"
"$cli" model refresh array >"$tmp/output" 2>&1 || fail "top-level array refresh: $(cat "$tmp/output")"
expect_urls "$array_url"
grep -q $'^array\tarray-new\t' "$models" || fail 'top-level array refresh did not import its model'
! grep -q $'^array\tarray-old\t' "$models" || fail 'top-level array refresh did not reconcile removals'

ok 'model refresh supports cursor and offset pagination and commits only complete catalogs'
