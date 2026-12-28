#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: interrupted SSE is surfaced or safely falls back, and complete streams remain accepted.

cfg_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-stream-test.XXXXXX")
trap 'rm -rf "$cfg_tmp"' EXIT
LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/lmline" config set LMLINE_BASE_URL https://api.test.invalid/v1
LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/lmline" config set LMLINE_MODEL test-model
printf 'ls -la\n' >"$cfg_tmp/line"
printf '## available_tools\n' >"$cfg_tmp/context"
fake_bin="$cfg_tmp/fake-bin"
mkdir -p "$fake_bin"

run_stream_engine() {
  PATH="$fake_bin:$PATH" LMLINE_STREAM=1 LMLINE_TOOL_MODE="${LMLINE_TOOL_MODE:-none}" LMLINE_CONFIG_DIR="$cfg_tmp/config" \
    "$repo_dir/lmline/engine" --mode explain --shell bash --cwd "$repo_dir" --point 0 \
    --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 1
}

# A stream that dies mid-answer (no [DONE], curl exit 56) after emitting
# content must be flagged as interrupted instead of ending silently.
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
streaming=0
out=
while (($#)); do
  case "$1" in
    -N) streaming=1; shift ;;
    -o) out=$2; shift 2 ;;
    -w) shift 2 ;;
    --data-binary) shift 2 ;;
    *) shift ;;
  esac
done
if (( streaming )); then
  cat <<'SSE'
data: {"choices":[{"delta":{"content":"streamed explanation line\n"}}]}

data: {"choices":[{"delta":{"content":"cut off","tool_calls":[{"index":0,"function":{"name":"command_exists","arguments":"{\"commands\":\"ls\"}"}}]}}]}

SSE
  exit 56
fi
cat >"$out" <<'JSON'
{"model":"m","usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2},"choices":[{"message":{"role":"assistant","content":"buffered explanation"},"finish_reason":"stop"}]}
JSON
printf '200'
EOF
chmod +x "$fake_bin/curl"
interrupted_out=$(LMLINE_TOOL_MODE=openai run_stream_engine 2>"$cfg_tmp/interrupted.err")
! grep -q 'lmline-progress: tool ' "$cfg_tmp/interrupted.err" || fail "interrupted stream dispatched a tool"
grep -q 'streamed explanation line' <<<"$interrupted_out" || fail "interrupted stream content"
grep -q '^stream-interrupted emitted_bytes=' <<<"$interrupted_out" || fail "stream-interrupted marker"

# A stream that dies before any content reached the user must fall back to
# the buffered request instead of returning an empty answer.
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
streaming=0
out=
while (($#)); do
  case "$1" in
    -N) streaming=1; shift ;;
    -o) out=$2; shift 2 ;;
    -w) shift 2 ;;
    --data-binary) shift 2 ;;
    *) shift ;;
  esac
done
if (( streaming )); then
  cat <<'SSE'
data: {"choices":[{"delta":{"role":"assistant"}}]}

SSE
  exit 56
fi
cat >"$out" <<'JSON'
{"model":"m","usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2},"choices":[{"message":{"role":"assistant","content":"buffered explanation\nmore"},"finish_reason":"stop"}]}
JSON
printf '200'
EOF
chmod +x "$fake_bin/curl"
fallback_out=$(LMLINE_CACHE_TTL=60 LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=21 run_stream_engine)
[[ $fallback_out == $'buffered explanation\nexplanation-truncated original_bytes=26 max_bytes=21' ]] || fail "buffered fallback respects stream budget"
replay_out=$(LMLINE_CACHE_TTL=60 LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=10 run_stream_engine 2>"$cfg_tmp/replay.err")
grep -q 'tokens=cached' "$cfg_tmp/replay.err" || fail "default explanation format reuses cached prose"
[[ $replay_out == 'explanation-truncated original_bytes=26 max_bytes=10' ]] || fail "cache replay uses current stream budget"

# A transport failure before any SSE data may have reached the provider;
# fall back once without retrying the same streaming request.
CURL_LOG="$cfg_tmp/transport-calls.log"
export CURL_LOG
: >"$CURL_LOG"
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
streaming=0
out=
while (($#)); do
  case "$1" in
    -N) streaming=1; shift ;;
    -o) out=$2; shift 2 ;;
    -w) shift 2 ;;
    --data-binary) shift 2 ;;
    *) shift ;;
  esac
done
if (( streaming )); then
  printf 'stream\n' >>"$CURL_LOG"
  exit 56
fi
printf 'buffered\n' >>"$CURL_LOG"
cat >"$out" <<'JSON'
{"model":"m","choices":[{"message":{"role":"assistant","content":"transport fallback"},"finish_reason":"stop"}]}
JSON
printf '200'
EOF
chmod +x "$fake_bin/curl"
transport_out=$(run_stream_engine)
grep -q 'transport fallback' <<<"$transport_out" || fail "transport failure buffered fallback"
[[ $(cat "$CURL_LOG") == $'stream\nbuffered' ]] || fail "transport failure sends only one stream request before fallback"

# An explicit stream_options rejection retains the one-time no-usage
# compatibility retry; an arbitrary empty success does not authorize it.
CURL_LOG="$cfg_tmp/option-retry-calls.log"
export CURL_LOG
: >"$CURL_LOG"
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
streaming=0
payload=
out=
while (($#)); do
  case "$1" in
    -N) streaming=1; shift ;;
    -o) out=$2; shift 2 ;;
    -w) shift 2 ;;
    --data-binary) payload=${2#@}; shift 2 ;;
    *) shift ;;
  esac
done
if (( ! streaming )); then
  printf 'buffered\n' >>"$CURL_LOG"
  cat >"$out" <<'JSON'
{"model":"m","choices":[{"message":{"role":"assistant","content":"buffered fallback answer"},"finish_reason":"stop"}]}
JSON
  printf '200'
  exit 0
fi
if grep -q 'stream_options' "$payload"; then
  printf 'with-usage\n' >>"$CURL_LOG"
  printf '%s\n' '{"error":"unsupported stream_options"}'
  printf '\n__lmline_http__\t400\tapplication/json'
  exit 0
fi
printf 'plain\n' >>"$CURL_LOG"
cat <<'SSE'
data: {"choices":[{"delta":{"content":"compatibility stream"}}]}

data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

data: [DONE]

SSE
EOF
chmod +x "$fake_bin/curl"
option_retry_out=$(run_stream_engine)
grep -q 'compatibility stream' <<<"$option_retry_out" || fail "no-usage stream compatibility retry"
[[ $(cat "$CURL_LOG") == $'with-usage\nplain' ]] || fail "explicit stream_options rejection retries once without the option"

# A provider that ignores stream:true answers with ordinary JSON. Reuse that
# one response instead of discarding it and submitting the request again;
# only a real stream_options rejection earns the plain-stream retry.
NONSSE_LOG="$cfg_tmp/nonsse-calls.log"
export LMLINE_FAKE_NONSSE_LOG="$NONSSE_LOG"
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
streaming=0
out=
payload=
while (($#)); do
  case "$1" in
    -N) streaming=1; shift ;;
    -o) out=$2; shift 2 ;;
    -w) shift 2 ;;
    --data-binary) payload=${2#@}; shift 2 ;;
    *) shift ;;
  esac
done
printf 'call\n' >>"$LMLINE_FAKE_NONSSE_LOG"
if (( streaming )); then
  case "${LMLINE_FAKE_NONSSE_MODE:-success}" in
    ratelimit)
      printf '%s\n' '{"error":{"message":"slow down","type":"rate_limit_error"}}'
      printf '\n__lmline_http__\t429\tapplication/json'
      ;;
    options)
      if grep -q 'stream_options' "$payload"; then
        printf '%s\n' '{"error":{"message":"Unknown parameter: stream_options"}}'
        printf '\n__lmline_http__\t400\tapplication/json'
      else
        printf '%s\n\n' 'data: {"choices":[{"delta":{"content":"compatibility stream"}}]}'
        printf '%s\n\n' 'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}'
        printf '%s\n\n' 'data: [DONE]'
        printf '\n__lmline_http__\t200\ttext/event-stream'
      fi
      ;;
    empty429)
      printf '\n__lmline_http__\t429\ttext/plain'
      ;;
    empty200)
      printf '\n__lmline_http__\t200\tapplication/json'
      ;;
    ssecomment)
      printf '%s\n' ': OPENROUTER PROCESSING'
      printf '\n__lmline_http__\t200\ttext/event-stream'
      exit 56
      ;;
    ssepreamble)
      printf '%s\n' ': OPENROUTER PROCESSING'
      printf '\n__lmline_http__\t200\ttext/event-stream'
      ;;
    cutjson)
      printf '%s\n' '{"model":"m","choices":[{"message":{"role":"assistant","content":"partial json answer"},"finish_reason":"stop"}]}'
      printf '\n__lmline_http__\t000\tapplication/json'
      exit 56
      ;;
    *)
      printf '%s\n' '{"model":"m","usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2},"choices":[{"message":{"role":"assistant","content":"json stream answer"},"finish_reason":"stop"}]}'
      printf '\n__lmline_http__\t200\tapplication/json'
      ;;
  esac
  exit 0
fi
cat >"$out" <<'JSON'
{"model":"m","choices":[{"message":{"role":"assistant","content":"buffered fallback answer"},"finish_reason":"stop"}]}
JSON
printf '200\tapplication/json'
EOF
chmod +x "$fake_bin/curl"
: >"$NONSSE_LOG"
nonsse_out=$(LMLINE_FAKE_NONSSE_MODE=success run_stream_engine 2>"$cfg_tmp/nonsse-success.err") || fail "JSON answer to a stream request"
grep -q 'json stream answer' <<<"$nonsse_out" || fail "JSON stream answer content"
[[ $(cat "$NONSSE_LOG") == call ]] || fail "JSON stream answer was resubmitted"
: >"$NONSSE_LOG"
if LMLINE_FAKE_NONSSE_MODE=ratelimit LMLINE_HTTP_RETRIES=0 run_stream_engine >"$cfg_tmp/nonsse-429.out" 2>"$cfg_tmp/nonsse-429.err"; then
  fail "rate-limited JSON stream answer was accepted"
fi
grep -q 'HTTP 429' "$cfg_tmp/nonsse-429.err" || fail "rate-limited JSON stream answer status not reported"
[[ $(cat "$NONSSE_LOG") == call ]] || fail "rate-limited stream request was resubmitted with retries off"
: >"$NONSSE_LOG"
nonsse_options_out=$(LMLINE_FAKE_NONSSE_MODE=options run_stream_engine 2>"$cfg_tmp/nonsse-options.err") || fail "stream_options rejection retry"
grep -q 'compatibility stream' <<<"$nonsse_options_out" || fail "stream_options rejection did not retry plain stream"
[[ $(cat "$NONSSE_LOG") == $'call\ncall' ]] || fail "stream_options rejection should retry exactly once without usage"

# A transport cut can still leave write-out code 000 behind; that partial
# body is not a preserved response, so the buffered fallback runs once.
: >"$NONSSE_LOG"
nonsse_cut_out=$(LMLINE_FAKE_NONSSE_MODE=cutjson run_stream_engine 2>"$cfg_tmp/nonsse-cut.err") || fail "cut JSON stream fallback"
grep -q 'buffered fallback answer' <<<"$nonsse_cut_out" || fail "cut JSON stream did not fall back"
[[ $(cat "$NONSSE_LOG") == $'call\ncall' ]] || fail "cut JSON stream should post once streaming and once buffered"

# An empty-body rate limit is still a received response: report its status
# once instead of discarding it and resubmitting through both retries.
: >"$NONSSE_LOG"
if LMLINE_FAKE_NONSSE_MODE=empty429 LMLINE_HTTP_RETRIES=0 run_stream_engine >"$cfg_tmp/nonsse-empty429.out" 2>"$cfg_tmp/nonsse-empty429.err"; then
  fail "empty rate-limited stream answer was accepted"
fi
grep -q 'HTTP 429' "$cfg_tmp/nonsse-empty429.err" || fail "empty rate-limit status not reported"
[[ $(cat "$NONSSE_LOG") == call ]] || fail "empty rate-limited stream request was resubmitted"

# SSE pre-data comments are part of the stream, not a buffered body: a cut
# before the first data line keeps the interrupted-stream buffered fallback.
: >"$NONSSE_LOG"
nonsse_comment_out=$(LMLINE_FAKE_NONSSE_MODE=ssecomment run_stream_engine 2>"$cfg_tmp/nonsse-comment.err") || fail "SSE comment cut fallback"
grep -q 'buffered fallback answer' <<<"$nonsse_comment_out" || fail "SSE comment cut did not fall back"
[[ $(cat "$NONSSE_LOG") == $'call\ncall' ]] || fail "SSE comment cut should post once streaming and once buffered"

# An empty 2xx body is not a usable buffered answer either; it keeps the
# existing no-SSE-data path through the plain retry to the buffered post.
: >"$NONSSE_LOG"
nonsse_empty_out=$(LMLINE_FAKE_NONSSE_MODE=empty200 run_stream_engine 2>"$cfg_tmp/nonsse-empty200.err") || fail "empty 200 stream fallback"
grep -q 'buffered fallback answer' <<<"$nonsse_empty_out" || fail "empty 200 stream did not fall back"
[[ $(cat "$NONSSE_LOG") == $'call\ncall' ]] || fail "empty 200 stream must fall back without a plain-stream retry"

# A successful SSE response containing only a preamble has no answer data;
# it should fall back directly rather than infer an options incompatibility.
: >"$NONSSE_LOG"
nonsse_preamble_out=$(LMLINE_FAKE_NONSSE_MODE=ssepreamble run_stream_engine 2>"$cfg_tmp/nonsse-preamble.err") || fail "SSE preamble fallback"
grep -q 'buffered fallback answer' <<<"$nonsse_preamble_out" || fail "SSE preamble did not fall back"
[[ $(cat "$NONSSE_LOG") == $'call\ncall' ]] || fail "SSE preamble must fall back without a plain-stream retry"

# The output limit spans assistant text from every streamed tool round.
# Over-budget completions are not cached as visible prefixes; complete
# in-budget multi-round answers still replay identically from cache.
printf 'printf stream-round\n' >"$cfg_tmp/line"
printf '0\n' >"$cfg_tmp/round-state"
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
streaming=0
out=
for a in "$@"; do
  case "$a" in
    -N) streaming=1 ;;
    -o) out_next=1 ;;
    *) if [[ ${out_next:-0} == 1 ]]; then out=$a; out_next=0; fi ;;
  esac
done
state=${LMLINE_FAKE_CURL_STATE:?}
count=0; [[ -f "$state" ]] && read -r count <"$state"
count=$((count + 1)); printf '%s\n' "$count" >"$state"
if (( ! streaming )); then
  cat >"$out" <<'JSON'
{"choices":[{"message":{"role":"assistant","content":"Lists hidden files.\n"},"finish_reason":"stop"}]}
JSON
  printf '200'
elif [[ ${LMLINE_FAKE_CURL_EMPTY_FINAL:-0} == 1 ]] && (( count % 3 == 2 )); then
  printf '%s\n\n' 'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}'
  printf 'data: [DONE]\n\n'
elif [[ ${LMLINE_FAKE_CURL_EMPTY_FINAL:-0} != 1 ]] && (( count % 2 == 0 )); then
  printf '%s\n\n' 'data: {"choices":[{"delta":{"content":"Lists hidden files.\n"}}]}'
  printf 'data: [DONE]\n\n'
else
  cat <<'SSE'
data: {"choices":[{"delta":{"content":"Checking ls.\n","tool_calls":[{"index":0,"id":"round_call","function":{"name":"command_exists","arguments":"{\"commands\":\"ls\"}"}}]}}]}

data: [DONE]

SSE
fi
EOF
chmod +x "$fake_bin/curl"
round_state="$cfg_tmp/round-state"
round_live=$(LMLINE_TOOL_MODE=openai LMLINE_FAKE_CURL_STATE="$round_state" LMLINE_CACHE_TTL=60 \
  LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=25 run_stream_engine 2>"$cfg_tmp/round-live.err") || fail "multi-round limited stream"
round_second=$(LMLINE_TOOL_MODE=openai LMLINE_FAKE_CURL_STATE="$round_state" LMLINE_CACHE_TTL=60 \
  LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=25 run_stream_engine 2>"$cfg_tmp/round-second.err") || fail "multi-round second request"
round_expected=$'Checking ls.\nexplanation-truncated original_bytes=33 max_bytes=25'
[[ "$round_live" == "$round_expected" && "$round_second" == "$round_expected" ]] || fail "multi-round response shares the 25-byte live and fallback budget"
[[ $(cat "$round_state") == 4 ]] || fail "truncated multi-round stream was cached as a visible prefix"
! grep -q 'tokens=cached' "$cfg_tmp/round-second.err" || fail "truncated multi-round response reported a cache hit"

round_full=$(LMLINE_TOOL_MODE=openai LMLINE_FAKE_CURL_STATE="$round_state" LMLINE_CACHE_TTL=60 \
  LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=40 run_stream_engine 2>"$cfg_tmp/round-full.err") || fail "multi-round full stream"
round_full_replay=$(LMLINE_TOOL_MODE=openai LMLINE_FAKE_CURL_STATE="$round_state" LMLINE_CACHE_TTL=60 \
  LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=40 run_stream_engine 2>"$cfg_tmp/round-full-replay.err") || fail "multi-round full replay"
round_full_expected=$'Checking ls.\nLists hidden files.'
[[ "$round_full" == "$round_full_expected" && "$round_full_replay" == "$round_full_expected" ]] || fail "multi-round complete stream and cache replay differ"
[[ $(cat "$round_state") == 6 ]] || fail "complete multi-round response was not replayed from cache"
grep -q 'tokens=cached' "$cfg_tmp/round-full-replay.err" || fail "complete multi-round cache hit was not reported"

# A preamble from a streamed tool round cannot make an empty final stream
# count as an answer or become the only content stored in cache. The buffered
# answer still shares the response budget after the streamed prefix.
printf 'printf empty-final-round\n' >"$cfg_tmp/line"
printf '0\n' >"$cfg_tmp/empty-final-state"
empty_final_state="$cfg_tmp/empty-final-state"
empty_final_first=$(LMLINE_TOOL_MODE=openai LMLINE_FAKE_CURL_STATE="$empty_final_state" \
  LMLINE_FAKE_CURL_EMPTY_FINAL=1 LMLINE_MAX_TOOL_ROUNDS=1 LMLINE_CACHE_TTL=60 \
  LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=25 run_stream_engine 2>"$cfg_tmp/empty-final-first.err") || fail "empty final stream fallback"
empty_final_second=$(LMLINE_TOOL_MODE=openai LMLINE_FAKE_CURL_STATE="$empty_final_state" \
  LMLINE_FAKE_CURL_EMPTY_FINAL=1 LMLINE_MAX_TOOL_ROUNDS=1 LMLINE_CACHE_TTL=60 \
  LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=25 run_stream_engine 2>"$cfg_tmp/empty-final-second.err") || fail "empty final stream repeat"
[[ "$empty_final_first" == "$round_expected" && "$empty_final_second" == "$round_expected" ]] || fail "empty final round falls back within the shared budget"
[[ $(cat "$empty_final_state") == 6 ]] || fail "empty final stream cached a preamble-only response"
! grep -q 'tokens=cached' "$cfg_tmp/empty-final-second.err" || fail "empty final stream reported a preamble-only cache hit"

# A parsed finish reason also completes a successful stream without [DONE].
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
streaming=0
out=
while (($#)); do
  case "$1" in
    -N) streaming=1; shift ;;
    -o) out=$2; shift 2 ;;
    -w) shift 2 ;;
    --data-binary) shift 2 ;;
    *) shift ;;
  esac
done
if (( streaming )); then
  cat <<'SSE'
data: {"choices":[{"delta":{"content":"complete explanation"},"finish_reason":null}]}

data: {"choices":[{"delta":{},"finish_reason" :  "stop"}]}

SSE
  exit 0
fi
cat >"$out" <<'JSON'
{"model":"m","choices":[{"message":{"role":"assistant","content":"should not be used"},"finish_reason":"stop"}]}
JSON
printf '200'
EOF
chmod +x "$fake_bin/curl"
complete_out=$(run_stream_engine)
grep -q 'complete explanation' <<<"$complete_out" || fail "complete stream content"
! grep -q '^stream-interrupted' <<<"$complete_out" || fail "complete stream has no interrupted marker"

ok "stream interruption handling"
