#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: Go client headers leak onto other requests or change during a tool exchange.

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-opencode-go-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir -p "$tmp/bin"
export PATH="$tmp/bin:$PATH" LMLINE_CONFIG_DIR="$tmp/config"
export LMLINE_FAKE_GO_LOG="$tmp/requests" LMLINE_FAKE_GO_RETRY="$tmp/retried"
export LMLINE_BASE_URL=https://opencode.ai/inference/go/openai/v1
export LMLINE_API_FORMAT=responses LMLINE_MODEL=fixture LMLINE_MODELS_URL='' LMLINE_MODELS_JQ=''
export LMLINE_AUTH_MODE=api-key LMLINE_API_KEY_FILE='' LMLINE_PROJECT_CONFIG=0 LMLINE_WEB_SEARCH=0
export LMLINE_TOOL_MODE=openai LMLINE_TOOL_COMMAND_EXISTS=1 LMLINE_HTTP_RETRIES=1 LMLINE_RETRY_DELAY=0
unset LMLINE_OPENCODE_GO LMLINE_FAKE_GO_ROUNDS
printf '# list files\n' >"$tmp/line"
printf '## available_tools\n' >"$tmp/context"
engine=("$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$tmp" --point 0 --line-file "$tmp/line" --context-file "$tmp/context" --n 1)
cli="$repo_dir/lmline/lmline"

cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
out= url= payload= ua=- session=-
while (($#)); do
  case "$1" in
    -H)
      case "$2" in
        'User-Agent: '*) [[ $ua == - ]]; ua=${2#*: } ;;
        'x-opencode-session: '*) [[ $session == - ]]; session=${2#*: } ;;
      esac
      shift 2 ;;
    -o) out=$2; shift 2 ;;
    -w|--max-time|-X) shift 2 ;;
    --data-binary) payload=${2#@}; shift 2 ;;
    https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf '%s\t%s\t%s\n' "$url" "$ua" "$session" >>"$LMLINE_FAKE_GO_LOG"
case "$url" in
  */models) printf '%s\n' '{"data":[{"id":"fixture","api_format":"responses"}]}' ;;
  */responses)
    status=200
    if [[ ${LMLINE_FAKE_GO_ROUNDS:-0} == 1 && ! -e "$LMLINE_FAKE_GO_RETRY" ]]; then
      touch "$LMLINE_FAKE_GO_RETRY"
      status=503
      printf '%s\n' '{"error":{"message":"try again"}}' >"$out"
    elif [[ ${LMLINE_FAKE_GO_ROUNDS:-0} == 1 ]] &&
      ! jq -e 'any(.input[]; .type == "function_call_output" and .call_id == "call_go")' "$payload" >/dev/null; then
      printf '%s\n' '{"output":[{"type":"function_call","call_id":"call_go","name":"command_exists","arguments":"{\"commands\":\"echo\"}"}]}' >"$out"
    else
      printf '%s\n' '{"output_text":"echo fixture"}' >"$out"
    fi
    printf '%s\tapplication/json' "$status" ;;
  *) exit 1 ;;
esac
CURL
chmod +x "$tmp/bin/curl"

run_engine() {
  : >"$LMLINE_FAKE_GO_LOG"
  "${engine[@]}" >"$tmp/output" 2>"$tmp/stderr" || { cat "$tmp/stderr" >&2; fail 'Go fixture inference failed'; }
  [[ $(candidates_of <"$tmp/output") == 'echo fixture' ]] || fail 'fixture candidate missing'
}

expect_no_headers() {
  [[ $(cat "$LMLINE_FAKE_GO_LOG") == "$LMLINE_BASE_URL/responses"$'\t-\t-' ]] || fail "$1: expected one request without Go headers"
}

run_engine
expect_no_headers 'unset (default)'
LMLINE_OPENCODE_GO=0 run_engine
expect_no_headers 'disabled'
ok 'Go headers are disabled by default and with 0'

"$cli" config set LMLINE_OPENCODE_GO 1
LMLINE_MODEL='' LMLINE_FAKE_GO_ROUNDS=1 run_engine
mapfile -t requests <"$LMLINE_FAKE_GO_LOG"
[[ ${#requests[@]} == 4 ]] || fail 'expected catalog, inference, retry, and tool follow-up'
[[ ${requests[0]} == "$LMLINE_BASE_URL/models"$'\t-\t-' ]] || fail 'catalog received Go headers'
IFS=$'\t' read -r url ua session <<<"${requests[1]}"
[[ $url == "$LMLINE_BASE_URL/responses" && $ua == lmline && -n $session && $session != - ]] || fail 'Go inference headers missing'
[[ ${requests[2]} == "${requests[1]}" && ${requests[3]} == "${requests[1]}" ]] || fail 'Go headers changed for retry or tool follow-up'
run_engine
IFS=$'\t' read -r url ua next_session <"$LMLINE_FAKE_GO_LOG"
[[ $url == "$LMLINE_BASE_URL/responses" && $ua == lmline && -n $next_session && $next_session != - &&
   $next_session != "$session" ]] || fail 'new invocation must receive its own session'
ok 'only inference gets Go headers, with one session per invocation including retries and tool rounds'

for LMLINE_BASE_URL in https://opencode.ai/inference/openai/v1 https://opencode.ai.example.invalid/inference/go/openai/v1 \
                       https://opencode.ai:444/{inference,zen}/go/openai/v1; do
  run_engine
  expect_no_headers "$LMLINE_BASE_URL is not a Go endpoint"
done
ok 'Go opt-in does not change Console, other hosts, or non-default ports'

"$cli" config unset LMLINE_OPENCODE_GO

for LMLINE_BASE_URL in https://opencode.ai:443/{inference,zen}/go/openai/v1; do
  LMLINE_OPENCODE_GO=0 run_engine
  expect_no_headers "$LMLINE_BASE_URL disabled"
  LMLINE_OPENCODE_GO=1 run_engine
  IFS=$'\t' read -r url ua session <"$LMLINE_FAKE_GO_LOG"
  [[ $url == "$LMLINE_BASE_URL/responses" && $ua == lmline && -n $session && $session != - ]] ||
    fail "$LMLINE_BASE_URL: Go inference headers missing"
done
ok 'explicit HTTPS default port receives Go headers only when enabled'

reject_invalid() {
  local status=0
  "$@" >"$tmp/output" 2>"$tmp/stderr" || status=$?
  if [[ $status != 2 ]] || ! grep -q 'invalid LMLINE_OPENCODE_GO (expected 0 or 1)' "$tmp/stderr"; then
    fail 'invalid Go setting not rejected'
  fi
}
: >"$LMLINE_FAKE_GO_LOG"
for invalid in '' 2 01 true; do
  LMLINE_OPENCODE_GO="$invalid" reject_invalid "${engine[@]}"
  reject_invalid "$cli" config set LMLINE_OPENCODE_GO "$invalid"
  reject_invalid "$cli" config project-set LMLINE_OPENCODE_GO "$invalid"
done
[[ ! -s "$LMLINE_FAKE_GO_LOG" ]] || fail 'invalid setting reached curl'
"$cli" complete settings | grep -Fx LMLINE_OPENCODE_GO >/dev/null || fail 'Go setting missing from key completion'
[[ $("$cli" complete setting-values LMLINE_OPENCODE_GO) == $'0\n1' ]] || fail 'Go setting value completion'
describe=$("$cli" config describe LMLINE_OPENCODE_GO)
grep -Fx 'default=0' <<<"$describe" >/dev/null || fail 'Go setting default missing'
grep -Fx 'value=0' <<<"$describe" >/dev/null || fail 'Go effective default missing'
ok 'Go config exposes default and completion and rejects values other than 0 or 1'
