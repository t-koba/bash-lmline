#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-copilot-display.XXXXXX")
runtime_root=$(mktemp -d /tmp/lmcd.XXXXXX)
runtime=$runtime_root/r
mkdir -p "$work/config"
cleanup() {
  env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" restart >/dev/null 2>&1 || true
  rm -rf -- "$work" "$runtime_root"
}
trap cleanup EXIT
copilot_env=(
  "LMLINE_CONFIG_DIR=$work/config"
  "LMLINE_COPILOT_RUNTIME_DIR=$runtime"
  "LMLINE_COPILOT_COMMAND=$repo_dir/tests/fake_copilot_ls.js"
  "LMLINE_COPILOT_OPEN_LOG=$work/open.log"
  LMLINE_FAKE_COPILOT_UNSAFE_DISPLAY=1
  LMLINE_COPILOT_TIMEOUT=3000
)

login_out=$(env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" login 2>"$work/login.err") || fail 'synthetic Copilot login failed'
grep -Fq 'user_code=TEST-CODE[2J forged=1' <<<"$login_out" || fail 'safe device code text was not preserved'
grep -Fq 'lmline-copilot: fake-notice[2J forged=1' "$work/login.err" || fail 'safe LSP notice text was not preserved'
grep -Fq 'visit: https://github.com/login/device?user_code=TEST-CODE[2J forged=1' "$work/login.err" || fail 'safe device URL text was not preserved'
! grep -Fq $'\033' <<<"$login_out" || fail 'Copilot login stdout leaked terminal escape'
! grep -Fq $'\033' "$work/login.err" || fail 'Copilot login stderr leaked terminal escape'
! grep -q '^forged=1$' <<<"$login_out" || fail 'Copilot login stdout allowed a forged line'
! grep -q '^forged=1$' "$work/login.err" || fail 'Copilot login stderr allowed a forged line'

status_out=$(env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" status 2>"$work/status.err") || fail 'synthetic Copilot status failed'
grep -Fq 'status=OK' <<<"$status_out" || fail 'Copilot status text changed'
grep -Fq 'user=fake-user[2J forged=1' <<<"$status_out" || fail 'safe Copilot user text was not preserved'
grep -Fq 'message=fake-status-message[2J forged=1' <<<"$status_out" || fail 'safe Copilot status message was not preserved'
! grep -Fq $'\033' <<<"$status_out" || fail 'Copilot status stdout leaked terminal escape'
! grep -q '^forged=1$' <<<"$status_out" || fail 'Copilot status allowed a forged line'
[[ -s "$work/open.log" ]] || fail 'synthetic browser target was not recorded locally'

ok 'Copilot CLI output sanitizes synthetic LSP values without changing ordinary text'
