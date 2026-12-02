#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: a changed effective request identity must miss cache while an identical request hits it.

cfg_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-cache-invalidation-test.XXXXXX")
lock_pid=
trap '[[ -z "$lock_pid" ]] || kill -KILL "$lock_pid" 2>/dev/null || true; rm -rf "$cfg_tmp"' EXIT
LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/lmline" config set LMLINE_BASE_URL https://mock.invalid/v1
LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/lmline" config set LMLINE_MODEL test-model
printf 'echo hi\n' >"$cfg_tmp/line"
printf '## available_tools\n' >"$cfg_tmp/context"
fake_bin="$cfg_tmp/fake-bin"
mkdir -p "$fake_bin"

# Mock transport: answers from the request's own Response language directive
# and counts invocations, so cache hits are observable without a network.
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
printf 'called\n' >>"${LMLINE_FAKE_CURL_CALLS:?}"
payload=
prev=
for arg in "$@"; do
  if [[ "$prev" == "--data-binary" ]]; then payload=${arg#@}; fi
  prev=$arg
done
if grep -q "Japanese" "$payload" 2>/dev/null; then marker="mock explanation in Japanese"; else marker="mock explanation in English"; fi
if [[ -n "${LMLINE_FAKE_CURL_CONTENT:-}" ]]; then marker=$LMLINE_FAKE_CURL_CONTENT; fi
out=
prev=
for arg in "$@"; do
  if [[ "$prev" == "-o" ]]; then out=$arg; fi
  prev=$arg
done
printf '{"choices":[{"message":{"role":"assistant","content":"%s"}}]}\n' "$marker" >"$out"
printf '200\tapplication/json'
EOF
chmod +x "$fake_bin/curl"

run_explain() {
  local locale=$1 ttl=$2
  shift 2
  env LMLINE_RESPONSE_LOCALE="$locale" LMLINE_CACHE_TTL="$ttl" PATH="$fake_bin:$PATH" \
    LMLINE_FAKE_CURL_CALLS="$cfg_tmp/calls.log" LMLINE_CONFIG_DIR="$cfg_tmp/config" \
    LMLINE_BASE_URL=https://mock.invalid/v1 LMLINE_MODEL=test-model "$@" \
    "$repo_dir/lmline/engine" --mode explain --format plain \
    --shell "${cache_shell:-bash}" --cwd "$repo_dir" --point 0 --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 1 \
    >"$cfg_tmp/out.txt" 2>"$cfg_tmp/err.txt" || return
  cat "$cfg_tmp/out.txt"
}

: >"$cfg_tmp/calls.log"
[[ $(run_explain en 60) == "mock explanation in English" ]] || fail "initial english answer"
[[ $(grep -c called "$cfg_tmp/calls.log") == 1 ]] || fail "initial transport call"
# Unchanged repeat still hits the cache.
[[ $(run_explain en 60) == "mock explanation in English" ]] || fail "repeated english answer"
grep -q "tokens=cached" "$cfg_tmp/err.txt" || fail "repeat cache hit"
[[ $(grep -c called "$cfg_tmp/calls.log") == 1 ]] || fail "repeat transport call"
# A changed response language must not be served the stale cached answer.
[[ $(run_explain ja 60) == "mock explanation in Japanese" ]] || fail "japanese answer after locale change"
[[ $(grep -c called "$cfg_tmp/calls.log") == 2 ]] || fail "locale change transport call"
# The new answer is cached under its own key.
[[ $(run_explain ja 60) == "mock explanation in Japanese" ]] || fail "repeated japanese answer"
grep -q "tokens=cached" "$cfg_tmp/err.txt" || fail "japanese repeat cache hit"
[[ $(grep -c called "$cfg_tmp/calls.log") == 2 ]] || fail "japanese repeat transport call"

# A cached candidate the engine would now refuse is served by neither
# format: the plain format re-applies the same validation the annotated
# one does, so the entry is dropped and the request refetched.
cache_dir="$cfg_tmp/config/cache"
mkdir -p "$cache_dir"
# The cache key covers the mode, so the entry is written by a first generate
# request and then replaced with a candidate the engine would refuse.
: >"$cfg_tmp/calls.log"
LMLINE_FAKE_CURL_CONTENT="echo cached" LMLINE_RESPONSE_LOCALE=en LMLINE_CACHE_TTL=60 PATH="$fake_bin:$PATH" LMLINE_FAKE_CURL_CALLS="$cfg_tmp/calls.log" \
  LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/engine" --mode generate --format plain \
  --shell bash --cwd "$repo_dir" --point 0 --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 1 \
  >"$cfg_tmp/first.out" 2>"$cfg_tmp/first.err" || fail "the first generate request failed"
grep -q 'echo cached' "$cfg_tmp/first.out" || fail "the first generate request served no candidate"
for entry in "$cache_dir"/*; do
  [[ -f "$entry" ]] || continue
  printf 'lmline-nonexistent-command-xyz --flag\n' >"$entry"
done
: >"$cfg_tmp/calls.log"
LMLINE_FAKE_CURL_CONTENT="echo cached" LMLINE_RESPONSE_LOCALE=en LMLINE_CACHE_TTL=60 PATH="$fake_bin:$PATH" LMLINE_FAKE_CURL_CALLS="$cfg_tmp/calls.log" \
  LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/engine" --mode generate --format plain \
  --shell bash --cwd "$repo_dir" --point 0 --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 1 \
  >"$cfg_tmp/plain.out" 2>"$cfg_tmp/plain.err"
! grep -q 'lmline-nonexistent-command-xyz' "$cfg_tmp/plain.out" || fail "the plain format served a refused cached candidate"
[[ $(grep -c called "$cfg_tmp/calls.log") -ge 1 ]] || fail "the plain format did not refetch a refused cached candidate"
grep -q 'echo cached' "$cfg_tmp/plain.out" || fail "the plain format did not serve the refetched candidate"
: >"$cfg_tmp/calls.log"
LMLINE_FAKE_CURL_CONTENT="echo cached" LMLINE_RESPONSE_LOCALE=en LMLINE_CACHE_TTL=60 PATH="$fake_bin:$PATH" LMLINE_FAKE_CURL_CALLS="$cfg_tmp/calls.log" \
  LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/engine" --mode generate --format annotated \
  --shell bash --cwd "$repo_dir" --point 0 --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 1 \
  >"$cfg_tmp/annotated.out" 2>"$cfg_tmp/annotated.err"
! grep -q 'lmline-nonexistent-command-xyz' "$cfg_tmp/annotated.out" || fail "the annotated format served a refused cached candidate"

# The terminal-status policy revision must move with the accepted-status set
# and must apply to every cache-eligible mode, so old command and prose
# entries miss instead of being served without a request.
cache_key_body=$(sed -n '/__lmline_cache_key()/,/^}/p' "$repo_dir/lmline/chat.bash")
grep -Fq 'terminal_status_policy=terminal-status-v2' <<<"$cache_key_body" \
  || fail "the cache terminal-status policy revision is not current"
! grep -Fq 'command_cache_policy' <<<"$cache_key_body" \
  || fail "a command-only cache policy field is still present"
! grep -Fq 'case "$mode" in' <<<"$cache_key_body" \
  || fail "the cache policy revision is still limited to some modes"
# Recreate the English entry after the candidate tests poisoned the cache.
rm -f "$cache_dir"/*
[[ $(run_explain en 60) == "mock explanation in English" ]] || fail "english cache setup"
entries=("$cache_dir/"*)
[[ ${#entries[@]} == 1 && -f ${entries[0]} ]] || fail "english cache entry missing"
for timestamp in 202001010000 209901010000; do
  touch -t "$timestamp" "${entries[0]}"
  : >"$cfg_tmp/calls.log"
  [[ $(run_explain en 60) == "mock explanation in English" ]] || fail "expired or future-dated english answer"
  ! grep -q "tokens=cached" "$cfg_tmp/err.txt" || fail "expired or future-dated cache hit"
  [[ $(grep -c called "$cfg_tmp/calls.log") == 1 ]] || fail "expired or future-dated entry did not refetch"
done
ok "cache invalidates on request changes, policy revision, and TTL expiry"

expect_explain() {
  local expected=$1 status=$2 result
  result=$(run_explain en 600 "${budget_env[@]}" LMLINE_FAKE_CURL_CONTENT="$expected") || fail "$expected request failed"
  [[ "$result" == "$expected" ]] || fail "unexpected answer for $expected"
  if [[ "$status" == hit ]]; then
    grep -q 'tokens=cached' "$cfg_tmp/err.txt" || fail "$expected should hit the cache"
  else
    ! grep -q 'tokens=cached' "$cfg_tmp/err.txt" || fail "$expected should miss the cache"
  fi
}

# Each response is four bytes, including the newline. Exercise exact capacity
# and overflow separately for bytes and count, with only one limit binding.
for budget in bytes count; do
  bounded="$cfg_tmp/$budget"
  budget_env=(LMLINE_CONFIG_DIR="$bounded")
  if [[ "$budget" == bytes ]]; then
    budget_env+=(LMLINE_CACHE_MAX_BYTES=8 LMLINE_CACHE_MAX_ENTRIES=256)
  else
    budget_env+=(LMLINE_CACHE_MAX_BYTES=4194304 LMLINE_CACHE_MAX_ENTRIES=2)
  fi
  : >"$cfg_tmp/calls.log"
  printf 'echo a\n' >"$cfg_tmp/line"
  expect_explain 'aé' miss
  oldest=("$bounded/cache/"*)
  [[ ${#oldest[@]} == 1 && -f ${oldest[0]} ]] || fail "first $budget entry missing"
  perl -e 'utime(time - 10, time - 10, $ARGV[0]) == 1 or die $!' "${oldest[0]}"
  printf 'echo b\n' >"$cfg_tmp/line"
  expect_explain 'bé' miss
  [[ -f ${oldest[0]} ]] || fail "$budget evicted at exact capacity"
  printf 'echo c\n' >"$cfg_tmp/line"
  expect_explain 'cé' miss
  [[ ! -e ${oldest[0]} ]] || fail "$budget did not evict the oldest entry"
  expect_explain 'cé' hit
  printf 'echo b\n' >"$cfg_tmp/line"
  expect_explain 'bé' hit
  [[ $(grep -c called "$cfg_tmp/calls.log") == 3 ]] || fail "$budget retained entries contacted provider"
done
ok "cache evicts oldest entries by byte and count limits"

# Force an mtime tie between the entries competing for the last slot. A
# crashed writer's marker for key 1 names its staging inode, not the entry.
ordered="$cfg_tmp/order"
mkdir -m 700 "$ordered"
cache_helper=(perl -- "$repo_dir/lmline/cache.pl")
store_ordered() {
  local key=$1
  printf '%s\000\377\n\n' "$key" >"$cfg_tmp/payload.$key"
  "${cache_helper[@]}" store "$ordered" "$key" 600 100 2 <"$cfg_tmp/payload.$key" || fail "cache store for key $key"
}
store_ordered 1
store_ordered 9
perl -e '
  my $dir = $ARGV[0];
  my $stamp = time - 10;
  utime($stamp, $stamp, "$dir/1", "$dir/9") == 2 or die $!;
  umask 077;
  open my $stage, ">", "$dir/.stage" or die $!;
  my ($dev, $ino) = stat($stage) or die $!;
  open my $marker, ">", "$dir/.order.999.$dev.$ino.1" or die $!;
' "$ordered"
store_ordered 2
[[ ! -e "$ordered/1" && -f "$ordered/9" && -f "$ordered/2" ]] || fail "same-mtime entries were not evicted in write order"
markers=("$ordered"/.order.*)
[[ ! -e "$ordered/.stage" && ${#markers[@]} == 2 ]] || fail "cache retained abandoned or evicted metadata"
for key in 9 2; do
  "${cache_helper[@]}" lookup "$ordered" "$key" 600 100 2 >"$cfg_tmp/lookup" || fail "ordered cache lookup for key $key"
  cmp -s "$cfg_tmp/payload.$key" "$cfg_tmp/lookup" || fail "ordered cache changed payload for key $key"
done
ok "cache breaks mtime ties by write order without changing payloads"

bounded="$cfg_tmp/oversize"
budget_env=(LMLINE_CONFIG_DIR="$bounded" LMLINE_CACHE_MAX_BYTES=3 LMLINE_CACHE_MAX_ENTRIES=256)
: >"$cfg_tmp/calls.log"
expect_explain 'aé' miss
expect_explain 'aé' miss
entries=("$bounded/cache/"*)
[[ ! -e ${entries[0]} && ! -e "$bounded/cache/.stage" ]] || fail "oversized response left cached data"
[[ $(grep -c called "$cfg_tmp/calls.log") == 2 ]] || fail "oversized response did not refetch"
ok "oversized responses miss the cache without losing live output"

# Simulate another writer stopped mid-copy with the real cache lock held.
# The live request cannot delete its staging file or publish around it, and
# SIGKILL must not prevent later requests from storing and hitting the cache.
bounded="$cfg_tmp/count"
budget_env=(LMLINE_CONFIG_DIR="$bounded" LMLINE_CACHE_MAX_BYTES=4194304 LMLINE_CACHE_MAX_ENTRIES=2)
coproc HELD_CACHE_LOCK {
  exec perl -MFcntl=:flock -e '
    umask 077;
    open my $lock, "+<", "$ARGV[0]/.lock" or die $!;
    flock($lock, LOCK_EX) or die $!;
    open my $stage, ">", "$ARGV[0]/.stage" or die $!;
    print {$stage} "partial";
    close $stage or die $!;
    $| = 1;
    print "ready\n";
    sleep 30;
  ' "$bounded/cache"
}
lock_pid=$HELD_CACHE_LOCK_PID
read -r -t 5 ready <&"${HELD_CACHE_LOCK[0]}" && [[ "$ready" == ready ]] || fail "cache lock fixture did not start"
printf 'echo d\n' >"$cfg_tmp/line"
cache_shell=zsh
expect_explain 'dé' miss
[[ $(cat "$bounded/cache/.stage") == partial ]] || fail "contending request modified in-flight staging"
kill -KILL "$lock_pid"
wait "$lock_pid" 2>/dev/null || true
lock_pid=
expect_explain 'dé' miss
[[ ! -e "$bounded/cache/.stage" ]] || fail "next writer did not clear abandoned staging"
expect_explain 'dé' hit
ok "cache skips a concurrent write and recovers after its writer dies"

effective=$(LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_CACHE_MAX_BYTES=8 LMLINE_CACHE_MAX_ENTRIES=0 \
  "$repo_dir/lmline/lmline" config effective) || fail "config effective failed"
grep -q $'^LMLINE_CACHE_MAX_BYTES\t8\t4194304\t' <<<"$effective" || fail "effective cache byte limit"
grep -q $'^LMLINE_CACHE_MAX_ENTRIES\t256\t256\t' <<<"$effective" || fail "invalid cache entry limit default"
ok "cache limit settings appear in effective configuration"
