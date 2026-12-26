#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib.sh"
# Risk: Ctrl-x Ctrl-f clipboard mode must use the clipboard without executing.

clip_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-fix-clipboard.XXXXXX")
export clip_tmp
mkdir -p "$clip_tmp/bin"
cat >"$clip_tmp/bin/fakeclip" <<'EOF'
#!/usr/bin/env bash
printf '%s' "$FAKE_CLIP_CONTENT"
EOF
chmod +x "$clip_tmp/bin/fakeclip"
printf 'fake\tfakeclip\n' >"$clip_tmp/providers.tsv"
export PATH="$clip_tmp/bin:$PATH"

# Clipboard mode reaches the engine with untrusted clipboard context and never
# selects or invokes an execution backend, even with EXEC_BACKEND=off.
export LMLINE_TEST_MARKER="$clip_tmp/marker"
export LMLINE_TEST_LINE_COPY="$clip_tmp/line-copy"
export LMLINE_TEST_CONTEXT_COPY="$clip_tmp/copilot-context"
engine="$clip_tmp/engine"
cat >"$engine" <<'EOF'
#!/usr/bin/env bash
line_file= context_file=
while (($#)); do
  case "$1" in
    --line-file) line_file=$2; shift 2;;
    --context-file) context_file=$2; shift 2;;
    *) shift;;
  esac
done
[[ ! -e ${line_file%/*}/clipboard ]] || exit 11
cp "$line_file" "$LMLINE_TEST_LINE_COPY"
printf 'lmline-candidate: low\tno matching risk rule\t-\techo fixed-from-clipboard\n'
EOF
chmod +x "$engine"
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off LMLINE_ENGINE="$engine" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  __lmline_select_exec_backend() { printf selected >>"$LMLINE_TEST_MARKER"; printf local; }
  __lmline_run_command_capture_with_backend() { printf executed >>"$LMLINE_TEST_MARKER"; __LMLINE_EXEC_STATUS=0; }
  export LMLINE_TEST_MARKER LMLINE_TEST_LINE_COPY
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_EXEC_BACKEND=off
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  export FAKE_CLIP_CONTENT="clipboard failure evidence here"
  rm -f "$LMLINE_TEST_MARKER"
  __lmline_fix_run "false" bash 5 "$3" 1 >"$2/out" 2>"$2/err" || exit 10
  [[ ! -e "$LMLINE_TEST_MARKER" ]] || exit 11
  grep -q "execution_backend=clipboard" "$LMLINE_TEST_LINE_COPY" || exit 12
  grep -q "exit_status=unknown" "$LMLINE_TEST_LINE_COPY" || exit 13
  grep -q "^BEGIN_UNTRUSTED_CLIPBOARD$" "$LMLINE_TEST_LINE_COPY" || exit 14
  grep -q "^END_UNTRUSTED_CLIPBOARD$" "$LMLINE_TEST_LINE_COPY" || exit 15
  grep -q "clipboard failure evidence here" "$LMLINE_TEST_LINE_COPY" || exit 16
  grep -q "^lmline-candidate: " "$2/out" || exit 17
' _ "$repo_dir" "$clip_tmp" "$engine" || fail "clipboard fix uses untrusted clipboard without execution backend"
ok "clipboard mode sends untrusted clipboard with unknown exit status and no execution"

# The widget inserts the clipboard-derived candidate inertly: the current line
# is never executed even when it would have side effects.
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off LMLINE_ENGINE="$engine" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  __lmline_select_exec_backend() { printf selected >>"$LMLINE_TEST_MARKER"; printf local; }
  __lmline_run_command_capture_with_backend() { printf executed >>"$LMLINE_TEST_MARKER"; __LMLINE_EXEC_STATUS=0; }
  export LMLINE_TEST_MARKER LMLINE_TEST_LINE_COPY
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_EXEC_BACKEND=off
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  export FAKE_CLIP_CONTENT="widget clipboard evidence"
  rm -f "$LMLINE_TEST_MARKER" "$2/should-not-exist"
  READLINE_LINE="touch \"$2/should-not-exist\""
  READLINE_POINT=${#READLINE_LINE}
  __lmline_fix_widget >"$2/widget.out" 2>"$2/widget.err"
  [[ "$READLINE_LINE" == "echo fixed-from-clipboard" ]] || exit 10
  [[ ! -e "$LMLINE_TEST_MARKER" ]] || exit 11
  [[ ! -e "$2/should-not-exist" ]] || exit 12
' _ "$repo_dir" "$clip_tmp" || fail "clipboard fix widget inserts candidate without executing the line"
ok "clipboard fix widget inserts candidates inertly without executing"

# Clipboard content is redacted with the existing clip rules before it reaches
# the engine.
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off LMLINE_ENGINE="$engine" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  export LMLINE_TEST_LINE_COPY
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_EXEC_BACKEND=off
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  secret="SYNTHSECRETVALUE1234567890"
  export FAKE_CLIP_CONTENT="MY_SECRET=$secret"
  __lmline_fix_run "false" bash 5 "$3" 1 >"$2/out" 2>"$2/err" || exit 10
  grep -q "REDACTED" "$LMLINE_TEST_LINE_COPY" || exit 11
  ! grep -q "$secret" "$LMLINE_TEST_LINE_COPY" || exit 12
' _ "$repo_dir" "$clip_tmp" "$engine" || fail "clipboard fix redacts credentials"
ok "clipboard fix reuses credential redaction"

# Framed clipboard URLs mask only the userinfo password: the engine never
# sees the secret while scheme, host, port, path, command names and ordinary
# operands stay intact and the scheme prefix is not corrupted.
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off LMLINE_ENGINE="$engine" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  export LMLINE_TEST_LINE_COPY
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_EXEC_BACKEND=off
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  url_pass="ZZSECRETZZ"
  url="redis://alice:${url_pass}@host:6379/0"
  export FAKE_CLIP_CONTENT="redis-cli -u ${url} ping"
  __lmline_fix_run "false" bash 5 "$3" 1 >"$2/out" 2>"$2/err" || exit 10
  grep -q "REDACTED" "$LMLINE_TEST_LINE_COPY" || exit 11
  ! grep -q "$url_pass" "$LMLINE_TEST_LINE_COPY" || exit 12
  grep -q "redis-cli" "$LMLINE_TEST_LINE_COPY" || exit 13
  grep -q "redis://alice:" "$LMLINE_TEST_LINE_COPY" || exit 14
  grep -q "@host:6379/0" "$LMLINE_TEST_LINE_COPY" || exit 15
  grep -q "ping" "$LMLINE_TEST_LINE_COPY" || exit 16
  ! grep -Fq "redis:***REDACTED***" "$LMLINE_TEST_LINE_COPY" || exit 17
' _ "$repo_dir" "$clip_tmp" "$engine" || fail "clipboard fix redacts framed URL passwords without corrupting structure"
ok "clipboard fix redacts framed URL passwords without corrupting structure"


# Oversized clipboard input is condensed to LMLINE_FIX_MAX_OUTPUT.
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off LMLINE_ENGINE="$engine" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  export LMLINE_TEST_LINE_COPY
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_EXEC_BACKEND=off LMLINE_FIX_MAX_OUTPUT=200
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  export FAKE_CLIP_CONTENT
  FAKE_CLIP_CONTENT=$(printf "trace line %s\n" $(seq 1 200))
  export FAKE_CLIP_CONTENT
  __lmline_fix_run "false" bash 5 "$3" 1 >"$2/out" 2>"$2/err" || exit 10
  grep -q "omitted" "$LMLINE_TEST_LINE_COPY" || exit 11
' _ "$repo_dir" "$clip_tmp" "$engine" || fail "clipboard fix condenses to LMLINE_FIX_MAX_OUTPUT"
ok "clipboard fix applies bounded condensation"

# Oversized clipboard input is bounded before redaction: the tail past
# the bound is dropped whole-line instead of being redacted at length
# (condensation alone would have kept that tail line).
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off LMLINE_ENGINE="$engine" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  export LMLINE_TEST_LINE_COPY
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_EXEC_BACKEND=off LMLINE_FIX_MAX_OUTPUT=200
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  FAKE_CLIP_CONTENT=$(printf "Authorization: Bearer SYNTHFIXBOUND\n"; printf "echo filler line %s\n" $(seq 1 6000); printf "echo SYNTHFIXBEYONDMARKER\n")
  export FAKE_CLIP_CONTENT
  __lmline_fix_run "false" bash 5 "$3" 1 >"$2/out" 2>"$2/err" || exit 10
  grep -q "REDACTED" "$LMLINE_TEST_LINE_COPY" || exit 11
  ! grep -q "SYNTHFIXBOUND" "$LMLINE_TEST_LINE_COPY" || exit 12
  ! grep -q "SYNTHFIXBEYONDMARKER" "$LMLINE_TEST_LINE_COPY" || exit 13
' _ "$repo_dir" "$clip_tmp" "$engine" || fail "clipboard fix bounds oversized input before redaction"
ok "clipboard fix bounds oversized input before redaction"

# A leading-zero decimal cap is normalized before clipboard capture; 08 is
# eight bytes in decimal, not an invalid Bash octal literal.
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off LMLINE_ENGINE="$engine" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  export LMLINE_TEST_LINE_COPY
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_EXEC_BACKEND=off LMLINE_FIX_MAX_OUTPUT=08
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  FAKE_CLIP_CONTENT=$(printf "LEADING_ZERO_CLIPBOARD_SENTINEL\ntrace line %s\n" $(seq 1 200))
  export FAKE_CLIP_CONTENT
  __lmline_fix_run "false" bash 5 "$3" 1 >"$2/out" 2>"$2/err" || exit 10
  ! grep -q "LEADING_ZERO_CLIPBOARD_SENTINEL" "$LMLINE_TEST_LINE_COPY" || exit 11
' _ "$repo_dir" "$clip_tmp" "$engine" || fail "clipboard fix normalizes leading-zero decimal output caps"
ok "clipboard fix normalizes leading-zero decimal output caps"

# An invalid output cap fails before the clipboard provider is read.
cat >"$clip_tmp/bin/fakeclip-marker" <<'EOF'
#!/usr/bin/env bash
printf invoked >>"$LMLINE_TEST_PROVIDER_MARKER"
printf '%s' "$FAKE_CLIP_CONTENT"
EOF
chmod +x "$clip_tmp/bin/fakeclip-marker"
printf 'fakemarker\tfakeclip-marker\n' >"$clip_tmp/providers-marker.tsv"
LMLINE_CONFIG_DIR="$clip_tmp/config" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  export LMLINE_TEST_LINE_COPY LMLINE_TEST_PROVIDER_MARKER="$2/invoked"
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_FIX_MAX_OUTPUT=bad
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers-marker.tsv" LMLINE_CLIPBOARD_PROVIDER=fakemarker
  export FAKE_CLIP_CONTENT="should never be read"
  rm -f "$2/invoked"
  if __lmline_fix_run "false" bash 5 /bin/false 1 >"$2/out" 2>"$2/err"; then
    exit 10
  else
    [[ $? == 3 ]] || exit 11
  fi
  grep -q "invalid LMLINE_FIX_MAX_OUTPUT" "$2/err" || exit 12
  [[ ! -e "$2/invoked" ]] || exit 13
' _ "$repo_dir" "$clip_tmp" || fail "clipboard fix validates output cap before reading clipboard"
ok "clipboard fix validates limits before reading the clipboard"

# Malformed clipboard input fails without contacting the engine.
cat >"$clip_tmp/bin/fakeclip-nul" <<'EOF'
#!/usr/bin/env bash
printf "a\0b"
EOF
chmod +x "$clip_tmp/bin/fakeclip-nul"
printf 'fakenul\tfakeclip-nul\n' >"$clip_tmp/providers-nul.tsv"
cat >"$clip_tmp/engine-marker" <<'EOF'
#!/usr/bin/env bash
printf invoked >>"$LMLINE_TEST_ENGINE_MARKER"
printf "lmline-candidate: low\t-\t-\techo should-not-run\n"
EOF
chmod +x "$clip_tmp/engine-marker"
LMLINE_CONFIG_DIR="$clip_tmp/config" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  export LMLINE_TEST_ENGINE_MARKER="$2/engine-invoked"
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers-nul.tsv" LMLINE_CLIPBOARD_PROVIDER=fakenul
  rm -f "$2/engine-invoked"
  if __lmline_fix_run "false" bash 5 "$3" 1 >"$2/out" 2>"$2/err"; then
    exit 10
  else
    [[ $? == 3 ]] || exit 11
  fi
  grep -q "clipboard rejected: expected NUL-free input" "$2/err" || exit 12
  [[ ! -e "$2/engine-invoked" ]] || exit 13
' _ "$repo_dir" "$clip_tmp" "$clip_tmp/engine-marker" || fail "clipboard fix rejects NUL input without engine contact"
cat >"$clip_tmp/bin/fakeclip-empty" <<'EOF'
#!/usr/bin/env bash
printf ""
EOF
chmod +x "$clip_tmp/bin/fakeclip-empty"
printf 'fakeempty\tfakeclip-empty\n' >"$clip_tmp/providers-empty.tsv"
LMLINE_CONFIG_DIR="$clip_tmp/config" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  export LMLINE_TEST_ENGINE_MARKER="$2/engine-invoked"
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers-empty.tsv" LMLINE_CLIPBOARD_PROVIDER=fakeempty
  rm -f "$2/engine-invoked"
  if __lmline_fix_run "false" bash 5 "$3" 1 >"$2/out" 2>"$2/err"; then
    exit 10
  else
    [[ $? == 3 ]] || exit 11
  fi
  grep -q "clipboard is empty" "$2/err" || exit 12
  [[ ! -e "$2/engine-invoked" ]] || exit 13
' _ "$repo_dir" "$clip_tmp" "$clip_tmp/engine-marker" || fail "clipboard fix rejects empty input without engine contact"
ok "clipboard fix rejects malformed clipboard without engine contact"

# Copilot fix keeps working with clipboard context and still runs nothing.
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  __lmline_select_exec_backend() { printf selected >>"$LMLINE_TEST_MARKER"; printf local; }
  __lmline_run_command_capture_with_backend() { printf executed >>"$LMLINE_TEST_MARKER"; __LMLINE_EXEC_STATUS=0; }
  __lmline_copilot_candidates() {
    printf "%s" "$5" >"$LMLINE_TEST_CONTEXT_COPY"
    printf "lmline-candidate: low\tno matching risk rule\tcopilot:tok123\techo copilot-clipboard-fix\n"
  }
  export LMLINE_TEST_MARKER="$2/marker" LMLINE_TEST_CONTEXT_COPY="$2/copilot-context"
  export LMLINE_FIX_CONTEXT_SOURCE=clipboard LMLINE_EXEC_BACKEND=off LMLINE_FIX_BACKEND=copilot
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  export FAKE_CLIP_CONTENT="copilot clipboard evidence"
  rm -f "$2/marker"
  __lmline_fix_run "false" bash 5 /bin/false 1 >"$2/out" 2>"$2/err" || exit 10
  [[ ! -e "$2/marker" ]] || exit 11
  grep -q "execution_backend=clipboard" "$2/copilot-context" || exit 12
  grep -q "exit_status=unknown" "$2/copilot-context" || exit 13
  grep -q "BEGIN_UNTRUSTED_CLIPBOARD" "$2/copilot-context" || exit 14
  grep -q "copilot-clipboard-fix" "$2/out" || exit 15
' _ "$repo_dir" "$clip_tmp" || fail "clipboard fix supports the Copilot backend without execution"
ok "clipboard fix keeps the Copilot backend without execution"

# Unknown context sources fail closed before any backend or provider runs.
LMLINE_CONFIG_DIR="$clip_tmp/config" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  __lmline_select_exec_backend() { printf selected >>"$2/marker"; printf local; }
  export LMLINE_FIX_CONTEXT_SOURCE=bogus
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers-marker.tsv" LMLINE_CLIPBOARD_PROVIDER=fakemarker
  export LMLINE_TEST_PROVIDER_MARKER="$2/invoked"
  export FAKE_CLIP_CONTENT="should never be read"
  rm -f "$2/marker" "$2/invoked"
  if __lmline_fix_run "false" bash 5 /bin/false 1 >"$2/out" 2>"$2/err"; then
    exit 10
  else
    [[ $? == 3 ]] || exit 11
  fi
  grep -q "invalid LMLINE_FIX_CONTEXT_SOURCE; expected rerun or clipboard" "$2/err" || exit 12
  [[ ! -e "$2/marker" && ! -e "$2/invoked" ]] || exit 13
' _ "$repo_dir" "$clip_tmp" || fail "invalid fix context source fails without backend or clipboard"
ok "invalid fix context source fails closed"

# The default stays rerun: EXEC_BACKEND=off still disables fix execution.
LMLINE_CONFIG_DIR="$clip_tmp/config" bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  unset LMLINE_FIX_CONTEXT_SOURCE
  export LMLINE_EXEC_BACKEND=off
  if __lmline_fix_run "false" bash 5 /bin/false 1 >"$2/out" 2>"$2/err"; then
    exit 10
  else
    [[ $? == 3 ]] || exit 11
  fi
  grep -q "fix execution disabled by LMLINE_EXEC_BACKEND=off" "$2/err" || exit 12
' _ "$repo_dir" "$clip_tmp" || fail "default fix context source preserves rerun behavior"
ok "default fix context source preserves rerun behavior"

# Clipboard fix disables local tools at the engine boundary while rerun
# keeps opt-ins. Both previews are offline (--dry-run-payload contacts no
# provider) with synthetic line/context/clipboard data and no dispatch.
LMLINE_CONFIG_DIR="$clip_tmp/config" "$repo_dir/lmline/lmline" config set LMLINE_BASE_URL https://api.test.invalid/v1 >/dev/null
LMLINE_CONFIG_DIR="$clip_tmp/config" "$repo_dir/lmline/lmline" config set LMLINE_MODEL test-model >/dev/null
cat >"$clip_tmp/payload-capture-engine" <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$@" >>"$LMLINE_TEST_ENGINE_ARGS"
"$LMLINE_TEST_REAL_ENGINE" "$@" --dry-run-payload | tee "$LMLINE_TEST_PAYLOAD_LAST"
EOF
chmod +x "$clip_tmp/payload-capture-engine"
LMLINE_CONFIG_DIR="$clip_tmp/config" LMLINE_EXEC_BACKEND=off bash --norc -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  __lmline_reload_settings_if_changed() { :; }
  __lmline_select_exec_backend() { printf selected >>"$LMLINE_TEST_MARKER"; printf local; }
  __lmline_run_command_capture_with_backend() { printf executed >>"$LMLINE_TEST_MARKER"; __LMLINE_EXEC_STATUS=0; }
  export LMLINE_TEST_MARKER="$2/marker" LMLINE_TEST_REAL_ENGINE="$1/lmline/engine"
  export LMLINE_FIX_BACKEND=engine LMLINE_EXEC_BACKEND=off
  export LMLINE_TOOL_MODE=auto LMLINE_TOOL_COMMAND_INFO=1
  export LMLINE_API_FORMAT=chat LMLINE_AUTH_MODE=api-key LMLINE_CACHE_TTL=0 LMLINE_CONFIG_DIR="$2/config"
  export LMLINE_BASE_URL=https://api.test.invalid/v1 LMLINE_MODEL=test-model LMLINE_API_KEY_FILE=""
  export LMLINE_CLIPBOARD_PROVIDERS_FILE="$2/providers.tsv" LMLINE_CLIPBOARD_PROVIDER=fake
  export FAKE_CLIP_CONTENT="synthetic clipboard failure evidence"
  rm -f "$2/marker"
  export LMLINE_TEST_ENGINE_ARGS="$2/clip-args" LMLINE_TEST_PAYLOAD_LAST="$2/clip-payload.json"
  : >"$2/clip-args"
  __lmline_fix_run_clipboard "false" bash 5 "$2/payload-capture-engine" 1 >"$2/clip-out" 2>"$2/clip-err" || exit 10
  [[ ! -e "$2/marker" ]] || exit 11
  normal_tmp=$(mktemp -d "$2/normal.XXXXXX") || exit 20
  printf "%s\n" "false" >"$normal_tmp/line"
  export LMLINE_TEST_ENGINE_ARGS="$2/normal-args" LMLINE_TEST_PAYLOAD_LAST="$2/normal-payload.json"
  : >"$2/normal-args"
  __lmline_fix_generate_candidates "false" bash 5 "$2/payload-capture-engine" 1 "$normal_tmp" "synthetic normal context" >"$2/normal-out" 2>"$2/normal-err" || exit 21
  rm -rf "$normal_tmp"
  [[ ! -e "$2/marker" ]] || exit 22
' _ "$repo_dir" "$clip_tmp" || fail "clipboard and rerun engine payloads diverge on local tools"
grep -q -- --no-local-tools "$clip_tmp/clip-args" || fail "clipboard fix omits --no-local-tools"
! grep -q -- --no-local-tools "$clip_tmp/normal-args" || fail "rerun fix must retain configured local tools"
! jq -e 'has("tools")' "$clip_tmp/clip-payload.json" >/dev/null || fail "clipboard payload advertises local tools"
! jq -e '[.tools[]?.function.name] | index("command_info")' "$clip_tmp/clip-payload.json" >/dev/null || fail "clipboard payload advertises command_info"
! jq -e '[.tools[]?.function.name] | index("command_run")' "$clip_tmp/clip-payload.json" >/dev/null || fail "clipboard payload advertises command_run"
jq -e '.tools | map(.function.name) | index("command_info")' "$clip_tmp/normal-payload.json" >/dev/null || fail "rerun payload omits command_info"
! jq -e '.tools | map(.function.name) | index("command_run")' "$clip_tmp/normal-payload.json" >/dev/null || fail "rerun payload advertises command_run"
ok "clipboard and normal fix requests never advertise command execution"

rm -rf "$clip_tmp"
ok "fix clipboard mode"
