#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-chatgpt-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/config/chatgpt"
credentials="$work/config/chatgpt/credentials.json"
cat >"$credentials" <<'JSON'
{"access_token":"synthetic","refresh_token":"synthetic","expires_at":4102444800,"plan_usage":true,"account":"fake-user\u001b[2J\nforged=1","scopes":["scope-one\u001b[2J\nforged=2"],"client_id":"fake-client\u001b[2J\nforged=3"}
JSON
chmod 600 "$credentials"

status_out=$(LMLINE_CONFIG_DIR="$work/config" node "$repo_dir/lmline/chatgpt-client.js" status) || fail 'synthetic ChatGPT status failed'
grep -Fq 'status=signed-in' <<<"$status_out" || fail 'ChatGPT status changed'
grep -Fq 'account=fake-user[2J forged=1' <<<"$status_out" || fail 'safe ChatGPT account text was not preserved'
grep -Fq 'scopes=scope-one[2J forged=2' <<<"$status_out" || fail 'safe ChatGPT scope text was not preserved'
grep -Fq 'client_id=fake-client[2J forged=3' <<<"$status_out" || fail 'safe ChatGPT client ID text was not preserved'
! grep -Fq $'\033' <<<"$status_out" || fail 'ChatGPT status leaked a terminal escape'
for field in forged=1 forged=2 forged=3; do
  ! grep -Fxq "$field" <<<"$status_out" || fail 'ChatGPT status allowed a forged line'
done

printf 'not a directory\n' >"$work/notdir"
unsafe_path="$work/notdir/credential$(printf '\033')[2J"
error_status=0
LMLINE_CHATGPT_CREDENTIALS_FILE="$unsafe_path" node "$repo_dir/lmline/chatgpt-client.js" status \
  >"$work/error.out" 2>"$work/error.err" || error_status=$?
[[ $error_status == 1 ]] || fail 'credential read failure status changed'
grep -Fq 'cannot read the credential file' "$work/error.err" || fail 'credential read diagnostic was lost'
! grep -Fq $'\033' "$work/error.err" || fail 'ChatGPT diagnostic leaked a terminal escape'

ok 'ChatGPT status and diagnostics sanitize terminal controls while preserving ordinary text'
