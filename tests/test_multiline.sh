#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: safe multi-line generated candidates for Bash/Zsh buffers.
# Explicit fenced blocks are each one candidate; single-line lists keep
# working. Framing engine->frontends is lossless/bounded with no eval or
# execution; whole scripts are syntax-validated; control defense, dedup,
# truncation/size limits, and highest-risk-across-lines are retained.
# Inserted candidates stay inert until Enter.

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-multiline.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
export LMLINE_TEST_EXEC_MARKER="$tmp/executed"
export LMLINE_RECORD_SUGGESTIONS=0

# --- Unit: fenced parsing, framing, validation, risk (no network) ---
cat > "$tmp/unit.bash" <<'UNIT'
set -euo pipefail
source "$1/lmline/policy.bash"
# Fenced block is one candidate (multi-line preserved verbatim).
out=$(printf '%s\n' '```sh' 'echo one' 'echo two' '```' | __lmline_extract_response_candidates)
[[ $(printf '%s\n' "$out" | wc -l | tr -d ' ') == 1 ]] || exit 10
decoded=$(__lmline_decode_candidate_from_protocol "$out") || exit 11
[[ "$decoded" == $'echo one\necho two' ]] || exit 12
validated=$(printf '%s\n' '```sh' 'echo one' 'echo two' '```' | __LMLINE_VALIDATION_ISOLATED=1 __lmline_valid_candidates)
[[ "$validated" == "$decoded" ]] || exit 45
# Single-line lists keep working.
out=$(printf '%s\n' 'echo one' 'echo two' | __lmline_extract_response_candidates)
[[ $(printf '%s\n' "$out" | wc -l | tr -d ' ') == 2 ]] || exit 13
# Mixed fenced + single.
out=$(printf '%s\n' 'echo single' '```sh' 'echo a' 'echo b' '```' 'echo last' | __lmline_extract_response_candidates)
[[ $(printf '%s\n' "$out" | wc -l | tr -d ' ') == 3 ]] || exit 14
# Unclosed fence falls back to single lines (existing behavior preserved).
out=$(printf '%s\n' '```sh' 'echo u1' 'echo u2' | __lmline_extract_response_candidates)
[[ "$out" == *'echo u1'* && "$out" == *'echo u2'* ]] || exit 15
[[ "$out" != *'```'* ]] || exit 16
# Empty block yields nothing.
out=$(printf '%s\n' '```sh' '```' | __lmline_extract_response_candidates)
[[ -z "$out" ]] || exit 17
# A NUL-bearing line invalidates the whole fenced response, not just that line.
nul_status=0
nul_out=$(printf '```sh\necho before\nprintf payload\0tail\necho after\n```\n' | __lmline_extract_response_candidates) || nul_status=$?
[[ $nul_status != 0 && -z $nul_out ]] || exit 43
[[ -z $(printf '```sh\necho before\nprintf payload\0tail\necho after\n```\n' | __lmline_valid_candidates) ]] || exit 44
# Fence-only + blank lines trimmed.
out=$(printf '%s\n' '```sh' '' 'echo kept' '' '```' | __lmline_extract_response_candidates)
decoded=$(__lmline_decode_candidate_from_protocol "$out") || exit 18
[[ "$decoded" == 'echo kept' ]] || exit 19
# Inner indentation, trailing spaces, and blank lines are payload, not framing.
out=$(printf '%s\n' '```sh' '  printf "%s\n" "  keep"' '' '  second  ' '```' | __lmline_extract_response_candidates)
decoded=$(__lmline_decode_candidate_from_protocol "$out") || exit 36
expected='  printf "%s\n" "  keep"'
expected+=$'\n\n  second  '
[[ "$decoded" == "$expected" ]] || exit 37
# Malformed framing rejected.
! __lmline_decode_candidate_from_protocol 'abc\' >/dev/null || exit 20
! __lmline_decode_candidate_from_protocol 'a\x' >/dev/null || exit 21
! __lmline_decode_candidate_from_protocol $'a\nb' >/dev/null || exit 22
# Round-trip lossless incl. backslashes/tabs/UTF-8.
raw=$'echo a\\b\tcafé-日本\nline2 "q"'
enc=$(__lmline_encode_candidate_for_protocol "$raw") || exit 23
[[ "$enc" != *$'\n'* ]] || exit 24
__lmline_decode_candidate_from_protocol "$enc" dec || exit 25
[[ "$dec" == "$raw" ]] || exit 26
__lmline_decode_candidate_from_protocol '' dec || exit 41
[[ -z "$dec" ]] || exit 42
raw=''
for ((i = 0; i < 400; i++)); do raw+=$'x\\\ny'; done
enc=$(__lmline_encode_candidate_for_protocol "$raw") || exit 38
__lmline_decode_candidate_from_protocol "$enc" dec || exit 39
[[ "$dec" == "$raw" ]] || exit 40
# Caller-variable decoding preserves trailing newlines (command substitution
# would otherwise strip them from a candidate).
raw=$'echo final\n'
enc=$(__lmline_encode_candidate_for_protocol "$raw") || exit 27
__lmline_decode_candidate_from_protocol "$enc" dec || exit 28
[[ "$dec" == "$raw" ]] || exit 29
# Validation: whole script syntax-checked.
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason $'echo one\necho two' generate bash) == ok ]] || exit 30
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason $'echo one\nif' generate bash) == shell-syntax ]] || exit 31
if command -v zsh >/dev/null 2>&1; then
  [[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason $'echo one\necho two' generate zsh) == ok ]] || exit 32
  [[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason $'echo one\nif' generate zsh) == shell-syntax ]] || exit 33
fi
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason $'echo hi\nrm -rf /tmp/x' generate bash) == ok ]] || exit 34
# Fence lines rejected even inside multi-line.
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason $'echo hi\n```' generate bash) == markdown-fence ]] || exit 35
# Carriage return rejected.
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason $'echo hi\r\necho bye' generate bash) == carriage-return ]] || exit 36
# Control characters rejected (C1/bidi/C0) in multi-line.
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason $'echo ok\n echo \x02bad' generate bash) == control-character ]] || exit 37
# Risk aggregates highest across lines.
risk=$(__LMLINE_VALIDATION_ISOLATED=1 __lmline_risk_match $'echo hi\nrm -rf /tmp/x' bash)
[[ "${risk%%$'\t'*}" == high ]] || exit 40
risk=$(__LMLINE_VALIDATION_ISOLATED=1 __lmline_risk_match $'echo hi\necho bye' bash)
[[ -z "$risk" || "${risk%%$'\t'*}" == low ]] || exit 41
# Cross-line pipe is still high (no split evasion).
risk=$(__LMLINE_VALIDATION_ISOLATED=1 __lmline_risk_match $'echo foo |\n  sh' bash)
[[ "${risk%%$'\t'*}" == high ]] || exit 42
# Heredoc body stays data (no false high), even when it contains shell-looking
# pipeline text. A real pipeline after the heredoc still raises risk.
risk=$(__LMLINE_VALIDATION_ISOLATED=1 __lmline_risk_match $'cat <<\'EOF\'\necho x | sh\nEOF' bash)
[[ -z "$risk" || "${risk%%$'\t'*}" != high ]] || exit 43
risk=$(__LMLINE_VALIDATION_ISOLATED=1 __lmline_risk_match $'cat <<\'EOF\'\ndata\nEOF\necho x |\nsh' bash)
[[ "${risk%%$'\t'*}" == high ]] || exit 44
# Here-document delimiters and data bodies are not command words, but real
# commands before or after the document and shell-fed scripts stay checked.
candidate=$'cat <<\'EOF\'\nlmline_missing_heredoc_data_for_test\nEOF'
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" generate bash) == ok ]] || exit 45
candidate=$'lmline_missing_before_heredoc_for_test <<\'EOF\'\ndata\nEOF'
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" generate bash) == command-not-found ]] || exit 46
candidate=$'cat <<\'EOF\'\ndata\nEOF\nlmline_missing_after_heredoc_for_test'
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" generate bash) == command-not-found ]] || exit 47
candidate=$'sh <<\'EOF\'\nlmline_missing_script_command_for_test\nEOF'
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" generate bash) == command-not-found ]] || exit 48
candidate=$'sh <<\'EOF\'\necho hello \\nworld\nEOF'
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" generate bash) == ok ]] || exit 54
candidate=$'sh <<\'EOF\'\necho hello \\nworld\nlmline_missing_script_command_after_continuation_for_test\nEOF'
[[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" generate bash) == command-not-found ]] || exit 55
if command -v zsh >/dev/null 2>&1; then
  candidate=$'cat <<\'EOF\'\nlmline_missing_heredoc_data_for_test\nEOF'
  [[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" generate zsh) == ok ]] || exit 49
  candidate=$'cat <<\'EOF\'\ndata\nEOF\nlmline_missing_after_heredoc_for_test'
  [[ $(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" generate zsh) == command-not-found ]] || exit 53
fi
# Truncation bounded.
long=$(printf 'echo a%.0s' {1..5000})
[[ ${#long} -gt 4096 ]] || exit 50
__lmline_candidate_truncated "$long" || exit 51
trunc=$(__lmline_truncated_comment_candidate "$long")
[[ ${#trunc} -le 4096 ]] || exit 52
# No execution during validation/risk/framing.
[[ ! -e "$LMLINE_TEST_EXEC_MARKER" ]] || exit 60
UNIT
bash "$tmp/unit.bash" "$repo_dir" || fail "multiline unit: fenced/framing/validation/risk"

# --- Engine: fake provider fenced block -> annotated framing (bash+zsh) ---
cfg_tmp="$tmp/cfg"
mkdir -p "$cfg_tmp/config" "$cfg_tmp/bin"
printf 'echo one\n' >"$cfg_tmp/line"
printf '## shell\n' >"$cfg_tmp/context"
cat >"$cfg_tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
out=
while (($#)); do case "$1" in -o) out=$2; shift 2 ;; *) shift ;; esac; done
content='echo one two
```sh
echo one
echo two
```'
jq -Rn --arg s "$content" '{"choices":[{"message":{"content":$s},"finish_reason":"stop"}]}' >"$out"
printf '200\tapplication/json'
CURL
chmod +x "$cfg_tmp/bin/curl"
for sh in bash zsh; do
  command -v "$sh" >/dev/null 2>&1 || continue
  if ! engine_out=$(PATH="$cfg_tmp/bin:$PATH" LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_BASE_URL=https://api.test.invalid/v1 LMLINE_MODEL=test-model LMLINE_TOOL_MODE=none \
    "$repo_dir/lmline/engine" --mode generate --shell "$sh" --cwd "$repo_dir" --point 9 \
    --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 1 2>"$tmp/engine-$sh.err"); then
    cat "$tmp/engine-$sh.err" >&2
    fail "multiline engine $sh failed"
  fi
  grep -q '^lmline-candidate: ' <<<"$engine_out" || fail "multiline engine $sh no candidate"
  grep -q ',multiline,' <<<"$engine_out" || grep -q $'\tmultiline\t' <<<"$engine_out" || fail "multiline engine $sh missing multiline flag ($engine_out)"
  cand=$(candidates_of <<<"$engine_out")
  # candidates_of returns escaped single line; decode to verify lossless.
  decoded=$(bash -p -c 'source "$1/lmline/policy.bash"; __lmline_decode_candidate_from_protocol "$2"' _ "$repo_dir" "$cand") || fail "multiline engine $sh decode failed"
  [[ "$decoded" == $'echo one\necho two' ]] || fail "multiline engine $sh roundtrip ($decoded)"
  [[ ! -e "$LMLINE_TEST_EXEC_MARKER" ]] || fail "multiline engine $sh executed"
done
printf '# test\n' >"$cfg_tmp/line"
ok "engine fenced block framing is lossless and bounded without execution"

# --- Engine: malformed/controls/dedup/truncation ---
# Malformed unclosed fence falls back to single lines (no multiline flag).
cat >"$cfg_tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
out=
while (($#)); do case "$1" in -o) out=$2; shift 2 ;; *) shift ;; esac; done
printf '%s' '{"choices":[{"message":{"content":"```sh\necho u1\necho u2"},"finish_reason":"stop"}]}' >"$out"
printf '200\tapplication/json'
CURL
engine_out=$(PATH="$cfg_tmp/bin:$PATH" LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_BASE_URL=https://api.test.invalid/v1 LMLINE_MODEL=test-model LMLINE_TOOL_MODE=none \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 2 2>/dev/null) || fail "unclosed fence engine run"
[[ "$engine_out" != *multiline* ]] || fail "unclosed fence should not emit multiline flag"
[[ "$(candidates_of <<<"$engine_out" | wc -l | tr -d ' ')" == 2 ]] || fail "unclosed fence fallback single lines"
[[ ! -e "$LMLINE_TEST_EXEC_MARKER" ]] || fail "malformed block executed"

# Control character in a fenced block is rejected before truncation; nothing is emitted or executed.
cat >"$cfg_tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
out=
while (($#)); do case "$1" in -o) out=$2; shift 2 ;; *) shift ;; esac; done
content=$(printf '```sh\necho safe-companion\necho bad\x01line\n```')
jq -Rn --arg s "$content" '{"choices":[{"message":{"content":$s},"finish_reason":"stop"}]}' >"$out"
printf '200\tapplication/json'
CURL
control_status=0
engine_out=$(PATH="$cfg_tmp/bin:$PATH" LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_BASE_URL=https://api.test.invalid/v1 LMLINE_MODEL=test-model LMLINE_TOOL_MODE=none LMLINE_MAX_CANDIDATE_BYTES=8 \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 2 2>"$tmp/control.err") || control_status=$?
[[ $control_status == 1 ]] || fail "control-char-only response did not fail closed (status=$control_status)"
grep -q 'no valid candidate: invalid:control-character' "$tmp/control.err" || fail "control-char rejection reason missing"
[[ -z "$(candidates_of <<<"$engine_out")" ]] || fail "control-char block should be rejected, got: $(candidates_of <<<"$engine_out")"
[[ ! -e "$LMLINE_TEST_EXEC_MARKER" ]] || fail "control-char block executed"
ok "engine rejects malformed blocks and controls without execution"

# Dedup: duplicate fenced blocks emitted once.
cat >"$cfg_tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
out=
while (($#)); do case "$1" in -o) out=$2; shift 2 ;; *) shift ;; esac; done
content='```sh
echo dup
```'
content2="$content
$content"
jq -Rn --arg s "$content2" '{"choices":[{"message":{"content":$s},"finish_reason":"stop"}]}' >"$out"
printf '200\tapplication/json'
CURL
engine_out=$(PATH="$cfg_tmp/bin:$PATH" LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_BASE_URL=https://api.test.invalid/v1 LMLINE_MODEL=test-model LMLINE_TOOL_MODE=none \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 2 2>/dev/null) || fail "dedup engine run"
[[ "$(grep -c '^lmline-candidate: ' <<<"$engine_out" | tr -d ' ')" == 1 ]] || fail "duplicate fenced blocks not deduped"
# Distinct oversized fenced candidates that truncate to the same commented prefix
# must also deduplicate on the emitted value.
cat >"$cfg_tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
out=
while (($#)); do case "$1" in -o) out=$2; shift 2 ;; *) shift ;; esac; done
content='```sh
echo hi
echo extra one and more trailing text
```
```sh
echo hi
echo extra two and more trailing text
```'
jq -Rn --arg s "$content" '{"choices":[{"message":{"content":$s},"finish_reason":"stop"}]}' >"$out"
printf '200\tapplication/json'
CURL
engine_out=$(PATH="$cfg_tmp/bin:$PATH" LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_BASE_URL=https://api.test.invalid/v1 LMLINE_MODEL=test-model LMLINE_TOOL_MODE=none LMLINE_MAX_CANDIDATE_BYTES=33 \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 2 2>/dev/null) || fail "truncated duplicate engine run"
[[ "$(grep -c '^lmline-candidate: ' <<<"$engine_out" | tr -d ' ')" == 1 ]] || fail "truncated candidates were not deduplicated"
[[ $engine_out == *'# TRUNCATED: echo hi\n# echo extra' ]] || fail "truncated script must remain fully commented: $engine_out"
ok "engine deduplicates fenced and truncation-collapsed candidates"

# Plain format emits fenced block for multi-line.
cat >"$cfg_tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
out=
while (($#)); do case "$1" in -o) out=$2; shift 2 ;; *) shift ;; esac; done
content='```sh
echo pone
echo ptwo
```'
jq -Rn --arg s "$content" '{"choices":[{"message":{"content":$s},"finish_reason":"stop"}]}' >"$out"
printf '200\tapplication/json'
CURL
plain_out=$(PATH="$cfg_tmp/bin:$PATH" LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_BASE_URL=https://api.test.invalid/v1 LMLINE_MODEL=test-model LMLINE_TOOL_MODE=none \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 1 --format plain 2>/dev/null) || fail "plain multiline run"
grep -q '^```sh$' <<<"$plain_out" || fail "plain multiline missing fence ($plain_out)"
grep -q '^echo pone$' <<<"$plain_out" || fail "plain multiline content"
ok "plain format frames multi-line as fenced block"

# --- Frontend Bash: parse + buffer insertion, no execution ---
cat > "$tmp/bash_front.bash" <<'BASHFRONT'
source "$1/lmline/policy.bash"
source "$1/lmline/init.bash" >/dev/null 2>&1
__lmline_load_runtime || exit 1
export LMLINE_RECORD_SUGGESTIONS=0
raw=$'echo fone\necho ftwo\n'
enc=$(__lmline_encode_candidate_for_protocol "$raw")
line=$'lmline-candidate: low\tno matching risk rule\tmultiline\t'"$enc"
__lmline_parse_candidates <<<"$line"
[[ ${#__LMLINE_CANDIDATES[@]} == 1 ]] || exit 70
[[ "${__LMLINE_CANDIDATES[0]}" == "$raw" ]] || exit 71
[[ "${__LMLINE_CANDIDATE_FLAGS[0]}" == *multiline* ]] || exit 72
__LMLINE_LAST_MODE=generate; __LMLINE_LAST_ORIGINAL=""; __LMLINE_SHOW_CANDIDATE_COUNT=0
__lmline_apply_candidate 0
[[ "$READLINE_LINE" == "$raw" ]] || exit 73
# A leading tab is candidate payload, not a protocol delimiter to trim.
tab_raw=$'\techo tabbed\necho after'
tab_enc=$(__lmline_encode_candidate_for_protocol "$tab_raw")
tab_line=$'lmline-candidate: low\tno matching risk rule\tmultiline\t'"$tab_enc"
__lmline_parse_candidates <<<"$tab_line"
[[ ${#__LMLINE_CANDIDATES[@]} == 1 ]] || exit 97
[[ "${__LMLINE_CANDIDATES[0]}" == "$tab_raw" ]] || exit 98
__LMLINE_LAST_MODE=generate; __LMLINE_LAST_ORIGINAL=""; __LMLINE_SHOW_CANDIDATE_COUNT=0
READLINE_LINE=""
__lmline_apply_candidate 0
[[ "$READLINE_LINE" == "$tab_raw" ]] || exit 99
shopt -s nocasematch
__lmline_parse_candidates <<<$'lmline-candidate: LOW\t-\tmultiline\techo hi\\necho after'
__lmline_apply_candidate 0
[[ "$READLINE_LINE" == $'# REVIEW REQUIRED: echo hi\n# echo after' ]] || exit 74
shopt -u interactive_comments
READLINE_LINE=keep; READLINE_POINT=2
__lmline_apply_candidate 0
[[ $READLINE_LINE == keep && $READLINE_POINT == 2 ]] || exit 75
__lmline_parse_candidates <<<$'lmline-candidate: low\t-\t-\techo ok # note; echo unintended'
__lmline_apply_candidate 0
[[ $READLINE_LINE == keep && $READLINE_POINT == 2 ]] || exit 101
__lmline_parse_candidates <<<$'lmline-candidate: low\t-\tmultiline\tabc\\'
[[ ${#__LMLINE_CANDIDATES[@]} == 0 ]] || exit 76
BASHFRONT
bash --noprofile --norc -i "$tmp/bash_front.bash" "$repo_dir" || fail "bash frontend multiline insertion"

[[ ! -e "$LMLINE_TEST_EXEC_MARKER" ]] || fail "bash frontend executed"
ok "bash frontend parses, inserts, and comments multi-line without execution"

# --- Frontend Zsh: parse + buffer insertion, no execution (no Zsh expansion eval) ---
if command -v zsh >/dev/null 2>&1; then
long_raw=''
for ((i = 0; i < 2048; i++)); do long_raw+=$'x\n'; done
long_enc=$(bash -p -c 'source "$1/lmline/policy.bash"; __lmline_encode_candidate_for_protocol "$2"' _ "$repo_dir" "$long_raw")
cat > "$tmp/zsh_front.zsh" <<'ZSHFRONT'
source "$1/lmline/init.zsh" >/dev/null 2>&1
export LMLINE_RECORD_SUGGESTIONS=0
raw=$'echo zone\necho café-日本\n'
raw+=$'literal \\n'
enc=$(bash -p -c 'source "$1/lmline/policy.bash"; __lmline_encode_candidate_for_protocol "$2"' _ "$1" "$raw")
line=$'lmline-candidate: low\tno matching risk rule\tmultiline\t'"$enc"
__lmline_zsh_set_candidates "$line"
(( ${#__LMLINE_ZSH_CANDIDATES[@]} == 1 )) || exit 80
[[ "${__LMLINE_ZSH_CANDIDATES[1]}" == "$raw" ]] || exit 81
MATCH=outside; MBEGIN=101; MEND=102
match=(outside); mbegin=(42); mend=(43)
__lmline_zsh_decode_candidate "$2" || exit 86
[[ "$REPLY" == "$3" ]] || exit 87
[[ "$MATCH" == outside && "$MBEGIN" == 101 && "$MEND" == 102 ]] || exit 91
[[ ${match[1]} == outside && ${mbegin[1]} == 42 && ${mend[1]} == 43 ]] || exit 95
__LMLINE_ZSH_LAST_MODE=generate; __LMLINE_ZSH_LAST_ORIGINAL=""; __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
__lmline_zsh_apply_index 1
[[ "$BUFFER" == "$raw" ]] || exit 82
high_raw=$'echo zone\necho ztwo'
__lmline_zsh_render_candidate "$high_raw" high
[[ "$REPLY" == $'# REVIEW REQUIRED: echo zone\n# echo ztwo' ]] || exit 83
__LMLINE_ZSH_CANDIDATES=("$high_raw")
__LMLINE_ZSH_RISKS=(high)
__LMLINE_ZSH_REASONS=("recursive remove")
__LMLINE_ZSH_FLAGS=(multiline)
__lmline_zsh_apply_index 1
[[ "$BUFFER" == $'# REVIEW REQUIRED: echo zone\n# echo ztwo' ]] || exit 84
histchars='!^%'
BUFFER=keep; CURSOR=2
__lmline_zsh_apply_index 1
[[ $BUFFER == keep && $CURSOR == 2 ]] || exit 100
__lmline_zsh_set_candidates $'lmline-candidate: low\t-\tmultiline\techo ok\\n  # note; echo unintended'
__lmline_zsh_apply_index 1
[[ $BUFFER == keep && $CURSOR == 2 ]] || exit 102
__lmline_zsh_set_candidates $'lmline-candidate: low\t-\tmultiline\tabc\\'
(( ${#__LMLINE_ZSH_CANDIDATES[@]} == 0 )) || exit 85
if __lmline_zsh_decode_candidate $'bad\\q'; then exit 88; fi
MATCH=outside; MBEGIN=101; MEND=102; match=(outside); mbegin=(42); mend=(43)
if __lmline_zsh_decode_candidate $'bad\\q'; then exit 94; fi
[[ "$MATCH" == outside && "$MBEGIN" == 101 && "$MEND" == 102 && ${match[1]} == outside && ${mbegin[1]} == 42 && ${mend[1]} == 43 ]] || exit 96
if __lmline_zsh_decode_candidate $'bad\\c'; then exit 92; fi
if __lmline_zsh_decode_candidate $'bad\\0'; then exit 93; fi
if __lmline_zsh_decode_candidate $'bad\nline'; then exit 89; fi
if __lmline_zsh_decode_candidate $'bad\rline'; then exit 90; fi
ZSHFRONT
zsh_status=0
zsh -f -i "$tmp/zsh_front.zsh" "$repo_dir" "$long_enc" "$long_raw" || zsh_status=$?
(( zsh_status == 0 )) || fail "zsh frontend multiline insertion (status=$zsh_status)"

cat > "$tmp/zsh_ksh_arrays.zsh" <<'ZSHKSH'
source "$1/lmline/init.zsh" >/dev/null 2>&1
export LMLINE_RECORD_SUGGESTIONS=0
setopt KSH_ARRAYS
__LMLINE_ZSH_LAST_MODE=generate; __LMLINE_ZSH_LAST_ORIGINAL=""
__lmline_zsh_set_candidates $'lmline-candidate: low\tno matching risk rule\t-\techo solo'
(( ${#__LMLINE_ZSH_CANDIDATES[@]} == 1 )) || exit 103
BUFFER=keep
__lmline_zsh_apply_index 1
[[ $BUFFER == 'echo solo' && -o KSH_ARRAYS ]] || exit 104
__lmline_zsh_set_candidates $'lmline-candidate: low\tno matching risk rule\t-\techo first\nlmline-candidate: low\tno matching risk rule\t-\techo first\nlmline-candidate: low\tno matching risk rule\t-\techo second'
(( ${#__LMLINE_ZSH_CANDIDATES[@]} == 2 )) || exit 105
__lmline_zsh_apply_index 1
[[ $BUFFER == 'echo first' && -o KSH_ARRAYS ]] || exit 106
__lmline_zsh_apply_index 2
[[ $BUFFER == 'echo second' && -o KSH_ARRAYS ]] || exit 107
ZSHKSH
zsh_status=0
zsh -f -i "$tmp/zsh_ksh_arrays.zsh" "$repo_dir" || zsh_status=$?
(( zsh_status == 0 )) || fail "zsh candidate selection with KSH_ARRAYS (status=$zsh_status)"
ok "zsh candidate parsing and indexing preserve KSH_ARRAYS state"

[[ ! -e "$LMLINE_TEST_EXEC_MARKER" ]] || fail "zsh frontend executed"
ok "zsh frontend parses, inserts, and comments multi-line without execution"
else
ok "zsh frontend skipped (zsh unavailable)"
fi

# --- No execution: substitution payloads never run ---
cat >"$cfg_tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
out=
while (($#)); do case "$1" in -o) out=$2; shift 2 ;; *) shift ;; esac; done
marker=${LMLINE_TEST_EXEC_MARKER:-/tmp/lmline-noexec}
content=$(printf '```sh\necho safe\ntouch "$marker"\n```')
jq -Rn --arg s "$content" '{"choices":[{"message":{"content":$s},"finish_reason":"stop"}]}' >"$out"
printf '200\tapplication/json'
CURL
# The payload names a touch of the marker; validation/framing must not run it.
# It is high-risk (recursive remove? no, touch is low? but still must not execute).
PATH="$cfg_tmp/bin:$PATH" LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_BASE_URL=https://api.test.invalid/v1 LMLINE_MODEL=test-model LMLINE_TOOL_MODE=none \
  LMLINE_TEST_EXEC_MARKER="$LMLINE_TEST_EXEC_MARKER" \
  "$repo_dir/lmline/engine" --mode generate --shell bash --cwd "$repo_dir" --point 0 \
  --line-file "$cfg_tmp/line" --context-file "$cfg_tmp/context" --n 1 >/dev/null 2>&1 || true
[[ ! -e "$LMLINE_TEST_EXEC_MARKER" ]] || fail "engine executed candidate payload"
ok "no candidate payload executed during framing or validation"
