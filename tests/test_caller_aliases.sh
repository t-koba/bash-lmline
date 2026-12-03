#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: alias values must stay in the editing shell, and alias names must not
# authorize commands in a clean child. Both transports below are local stubs.
work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-alias-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/home"
printf '%s\n' lmline-demo-alias lmline-missing-alias lmline-global-alias lmline-suffix-alias >"$work/suggested"
cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ ! -v LMLINE_SHELL_ALIASES && ! -v __LMLINE_CALLER_ALIASES ]] || exit 1
payload= out= prev=
for arg; do
  case "$prev" in
    --data-binary) payload=${arg#@} ;;
    -o) out=$arg ;;
  esac
  prev=$arg
done
cat "$payload" >>"$ALIAS_FIXTURE_ROOT/payload"
printf 'call\n' >>"$ALIAS_FIXTURE_ROOT/calls"
jq -n --arg result "$(cat "$ALIAS_FIXTURE_ROOT/candidates")" \
  '{choices:[{message:{role:"assistant",content:$result}}]}' >"$out"
printf '200\tapplication/json'
STUB
cat >"$work/bin/node" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ ${2-} == edit-json && ! -v LMLINE_SHELL_ALIASES && ! -v __LMLINE_CALLER_ALIASES ]] || exit 1
cat >"$ALIAS_FIXTURE_ROOT/copilot-payload"
while IFS= read -r candidate; do printf 'synthetic\t%s\n' "$candidate"; done <"$ALIAS_FIXTURE_ROOT/candidates"
STUB
chmod +x "$work/bin/"{curl,node}
cat >"$work/candidates" <<'CANDIDATES'
lmline-demo-alias
lmline-missing-alias
lmline-global-alias
lmline-suffix-alias
bash -c 'lmline-demo-alias'
zsh -f -c 'lmline-demo-alias'
CANDIDATES

sandbox=(env -i HOME="$work/home" ZDOTDIR="$work/home" PATH="$work/bin:$PATH" TERM=dumb LC_ALL=C
  ALIAS_FIXTURE_ROOT="$work" LMLINE_BASE_URL=https://mock.invalid/v1 LMLINE_MODEL=test-model
  LMLINE_SUGGESTED_COMMANDS_FILE="$work/suggested" LMLINE_TOOL_MODE=none LMLINE_STREAM=0
  LMLINE_CACHE_TTL=60 LMLINE_EXEC_BACKEND=local LMLINE_INCLUDE_GIT_CONTEXT=0)
cat >"$work/bash-client" <<'BASH'
source "$1/lmline/init.bash"
shopt -s expand_aliases
alias lmline-demo-alias='printf SYNTHETIC_ALIAS_VALUE >"$ALIAS_FIXTURE_ROOT/executed"'
[[ $(__lmline_candidate_rejection_reason 'lmline-demo-alias') == ok ]]
while IFS= read -r candidate; do
  [[ $(__lmline_candidate_rejection_reason "$candidate") == command-not-found ]]
done <<'REJECT'
lmline-missing-alias
lmline-demo-alia
LMLINE-demo-alias
"lmline-demo-alias"
command lmline-demo-alias
env lmline-demo-alias
builtin lmline-demo-alias
PATH=/bin lmline-demo-alias
bash -c 'lmline-demo-alias'
eval '"lmline-demo-alias"'
trap 'lmline-demo-alias' EXIT
REJECT
# Test shadowed wrappers without ever running a candidate or an alias body.
(
  for name in command env builtin if time; do
    alias "$name=printf SYNTHETIC_ALIAS_VALUE >\"\$ALIAS_FIXTURE_ROOT/executed\""
  done
  check_wrapper_alias() {
    local expected=$1 candidate=$2 target=${3:-bash} actual
    actual=$(__lmline_candidate_rejection_reason "$candidate" rewrite "$target")
    [[ $actual == "$expected" ]] || {
      printf '%s: expected %s, got %s: %s\n' "$target" "$expected" "$actual" "$candidate" >&2
      return 1
    }
  }
  for name in command env builtin; do
    check_wrapper_alias ok "$name lmline_synthetic_argument" || exit 1
    check_wrapper_alias command-not-found "\"$name\" lmline_synthetic_argument" || exit 1
  done
  check_wrapper_alias command-not-found 'exec command lmline_synthetic_argument' || exit 1
  check_wrapper_alias command-not-found 'env lmline_synthetic_argument; lmline_synthetic_argument' || exit 1
  check_wrapper_alias command-not-found 'if lmline_synthetic_argument; then :; fi' || exit 1
  check_wrapper_alias shell-syntax 'command |' || exit 1
  check_wrapper_alias command-not-found "trap 'env lmline_synthetic_argument' EXIT" || exit 1
  check_wrapper_alias command-not-found "bash -c 'command lmline_synthetic_argument'" || exit 1
  if type -P zsh >/dev/null; then
    check_wrapper_alias command-not-found "zsh -f -c 'env lmline_synthetic_argument'" || exit 1
    check_wrapper_alias command-not-found 'time lmline_synthetic_argument' zsh || exit 1
  fi
)
[[ $(__lmline_command_run_local_rejection_reason 'lmline-demo-alias') == candidate_rejected:command-not-found ]]
# The suggested list and discovery tools may carry the name, not its value.
__lmline_tool_commands lmline-demo-alias
__lmline_tool_command_exists lmline-demo-alias
__lmline_tool_command_info lmline-demo-alias
__lmline_call_engine_raw generate '# synthetic bash request' 24
alias lmline-demo-alias='printf SYNTHETIC_ALIAS_VALUE_CHANGED >"$ALIAS_FIXTURE_ROOT/executed"'
__lmline_call_engine_raw generate '# synthetic bash request' 24
[[ $(wc -l <"$ALIAS_FIXTURE_ROOT/calls") -eq 1 ]] # Same name, same response cache key.
alias lmline-unlisted-alias=true
__lmline_call_engine_raw generate '# synthetic bash request' 24
[[ $(wc -l <"$ALIAS_FIXTURE_ROOT/calls") -eq 2 ]] # Same prompt, different tool namespace.
__lmline_fix_run false bash 5 "$LMLINE_ENGINE" 3
LMLINE_GENERATE_BACKEND=copilot __lmline_call_engine_raw generate '# synthetic copilot request' 0
BASH
"${sandbox[@]}" LMLINE_CONFIG_DIR="$work/config-bash" bash --noprofile --norc -ie "$work/bash-client" "$repo_dir" >"$work/bash.out" 2>"$work/bash.err" || { cat "$work/bash.err" >&2; fail "Bash alias integration"; }
assert_candidates() {
  local output=$1 count=$2
  awk -F '\t' -v count="$count" '
    /^lmline-candidate: / {
      if ($1 != "lmline-candidate: high" || $2 !~ /^caller alias invocation/ || $NF != "lmline-demo-alias") exit 1
      seen++
    }
    END { if (seen != count) exit 1 }
  ' "$output" || fail "unexpected alias candidates in ${output##*/}"
}
assert_candidates "$work/bash.out" 5
grep -q $'^lmline-demo-alias\tfound\talias$' "$work/bash.out" || fail "alias existence lookup"
grep -qx 'kind=alias' "$work/bash.out" || fail "alias info lookup"
grep -q 'lmline-demo-alias' "$work/payload" || fail "Bash suggested alias was not sent by name"
! grep -q 'lmline-demo-alias' "$work/copilot-payload" || fail "Copilot client received alias inventory"
! grep -q 'SYNTHETIC_ALIAS_VALUE' "$work/"{bash.out,bash.err,payload,copilot-payload} || fail "Bash alias value escaped"
[[ ! -e "$work/executed" ]] || fail "Bash alias executed"
ok "Bash protected validation, context tools, response cache, fix and Copilot use alias names only"

if command -v zsh >/dev/null; then
  cat >"$work/zsh-client" <<'ZSH'
source "$1/lmline/init.zsh"
alias lmline-demo-alias='printf SYNTHETIC_ALIAS_VALUE >"$ALIAS_FIXTURE_ROOT/executed"'
alias -g lmline-global-alias='printf SYNTHETIC_ALIAS_VALUE'
alias -s lmline-suffix-alias='printf SYNTHETIC_ALIAS_VALUE'
__lmline_zsh_bridge generate generate '# synthetic zsh request' 23
key=$(__lmline_zsh_request_key generate '# synthetic zsh request' 23)
alias lmline-demo-alias='printf SYNTHETIC_ALIAS_VALUE_CHANGED >"$ALIAS_FIXTURE_ROOT/executed"'
[[ "$key" == "$(__lmline_zsh_request_key generate '# synthetic zsh request' 23)" ]]
alias lmline-unlisted-alias=true
[[ "$key" != "$(__lmline_zsh_request_key generate '# synthetic zsh request' 23)" ]]
trap __lmline_zsh_async_cleanup EXIT
__lmline_zsh_async_start generate '# synthetic zsh request' 23 "$ALIAS_FIXTURE_ROOT/result"
wait "$__LMLINE_ZSH_ASYNC_PID"
__lmline_zsh_async_read_key
[[ "$__LMLINE_ZSH_ASYNC_KEY" == "$(__lmline_zsh_request_key generate '# synthetic zsh request' 23)" ]]
cat "$ALIAS_FIXTURE_ROOT/result"
__lmline_zsh_bridge fix fix false 5
LMLINE_GENERATE_BACKEND=copilot
__lmline_zsh_bridge generate generate '# synthetic copilot request' 0
ZSH
  rm -f "$work/payload"
  "${sandbox[@]}" LMLINE_CONFIG_DIR="$work/config-zsh" zsh -fie "$work/zsh-client" "$repo_dir" >"$work/zsh.out" 2>"$work/zsh.err" || { cat "$work/zsh.err" >&2; fail "Zsh alias integration"; }
  assert_candidates "$work/zsh.out" 4
  grep -q 'lmline-demo-alias' "$work/payload" || fail "Zsh suggested alias was not sent by name"
  ! grep -Eq 'lmline-(global|suffix)-alias|SYNTHETIC_ALIAS_VALUE' "$work/"{zsh.out,zsh.err,payload,copilot-payload} || fail "Zsh alias data escaped"
  ! grep -q 'lmline-demo-alias' "$work/copilot-payload" || fail "Zsh Copilot client received alias inventory"
  [[ ! -e "$work/executed" ]] || fail "Zsh alias executed"
  ok "Zsh synchronous and asynchronous bridges, fix and Copilot use ordinary alias names only"
fi

# Synthetic expansion gating: alias names are available only when the editing
# shell would expand them. Isolated fixtures, never executed.
printf '%s\n' lmline_alias_disabled_probe lmline-missing-expansion >"$work/suggested-expansion"
cat >"$work/bash-client-expansion" <<'BASH'
source "$1/lmline/init.bash"
export LMLINE_SUGGESTED_COMMANDS_FILE="$ALIAS_FIXTURE_ROOT/suggested-expansion"
shopt -s expand_aliases
alias lmline_alias_disabled_probe='printf SYNTHETIC_DISABLED_MARKER >"$ALIAS_FIXTURE_ROOT/executed-expansion"'
[[ $(__lmline_collect_shell_aliases) == *lmline_alias_disabled_probe* ]] || exit 1
[[ $(__lmline_caller_alias_names) == *lmline_alias_disabled_probe* ]] || exit 1
[[ $(__lmline_candidate_rejection_reason 'lmline_alias_disabled_probe' rewrite bash) == ok ]] || exit 1
[[ $(__lmline_candidate_rejection_reason 'lmline_alias_disabled_probe' rewrite zsh) == ok ]] || exit 1
# A real fallback keeps the candidate valid even with alias expansion off.
alias true='printf SYNTHETIC_DISABLED_MARKER'
annotate_true() { __lmline_validation_run copilot bash rewrite <<< $'fixture\ttrue'; }
[[ $(annotate_true) == 'lmline-candidate: high'* ]] || exit 1
__lmline_tool_command_exists lmline_alias_disabled_probe | grep -q $'^lmline_alias_disabled_probe\tfound\talias$' || exit 1
__lmline_collect_suggested_commands | grep -qx lmline_alias_disabled_probe || exit 1
on_names=$(__lmline_async_caller_names_key) || exit 1
on_suggested=$(__lmline_suggested_commands_key) || exit 1
[[ -n $on_names && -n $on_suggested ]] || exit 1
shopt -q expand_aliases || exit 1
__LMLINE_CALLER_ALIASES=$(__lmline_caller_alias_names) || exit 1
export -n __LMLINE_CALLER_ALIASES || exit 1
shopt -u expand_aliases
[[ $(__lmline_collect_shell_aliases) != *lmline_alias_disabled_probe* ]] || exit 1
[[ $(__lmline_caller_alias_names) == *lmline_alias_disabled_probe* ]] || exit 1
unset __LMLINE_CALLER_ALIASES
export -n __LMLINE_CALLER_ALIASES 2>/dev/null || true
[[ $(__lmline_caller_alias_names) != *lmline_alias_disabled_probe* ]] || exit 1
[[ $(annotate_true) == 'lmline-candidate: low'* ]] || exit 1
[[ $(__lmline_candidate_rejection_reason 'lmline_alias_disabled_probe' rewrite bash) == command-not-found ]] || exit 1
[[ $(__lmline_candidate_rejection_reason 'lmline_alias_disabled_probe' rewrite zsh) == command-not-found ]] || exit 1
__lmline_tool_command_exists lmline_alias_disabled_probe | grep -q $'^lmline_alias_disabled_probe\tmissing$' || exit 1
! __lmline_collect_suggested_commands | grep -qx lmline_alias_disabled_probe || exit 1
off_names=$(__lmline_async_caller_names_key) || exit 1
off_suggested=$(__lmline_suggested_commands_key) || exit 1
[[ $on_names != $off_names ]] || exit 1
[[ $on_suggested != $off_suggested ]] || exit 1
shopt -q expand_aliases && exit 1
shopt -s expand_aliases
[[ $(__lmline_candidate_rejection_reason 'lmline_alias_disabled_probe' rewrite bash) == ok ]] || exit 1
[[ $(__lmline_async_caller_names_key) == "$on_names" ]] || exit 1
[[ $(__lmline_suggested_commands_key) == "$on_suggested" ]] || exit 1
[[ ! -e "$ALIAS_FIXTURE_ROOT/executed-expansion" ]] || exit 1
BASH
"${sandbox[@]}" LMLINE_CONFIG_DIR="$work/config-bash-expansion" bash --noprofile --norc -ie "$work/bash-client-expansion" "$repo_dir" >"$work/bash-expansion.out" 2>"$work/bash-expansion.err" || { cat "$work/bash-expansion.err" >&2; fail "Bash alias expansion gating"; }
[[ ! -e "$work/executed-expansion" ]] || fail "Bash disabled alias executed"
ok "Bash gates alias availability, risk and request identity on expand_aliases"

if command -v zsh >/dev/null; then
  printf '%s\n' lmline_zsh_disabled_probe lmline-missing-expansion-zsh >"$work/suggested-expansion-zsh"
  cat >"$work/zsh-client-expansion" <<'ZSH'
source "$1/lmline/init.zsh"
export LMLINE_SUGGESTED_COMMANDS_FILE="$ALIAS_FIXTURE_ROOT/suggested-expansion-zsh"
alias lmline_zsh_disabled_probe='printf SYNTHETIC_ZSH_DISABLED >"$ALIAS_FIXTURE_ROOT/executed-expansion-zsh"'
alias -g lmline_zsh_global_probe='printf SYNTHETIC_ZSH_GLOBAL'
alias true='printf SYNTHETIC_ZSH_DISABLED'
annotate_true() {
  LMLINE_SHELL_ALIASES="$(__lmline_zsh_alias_names)" bash -p "$1/lmline/validate" copilot zsh rewrite <<< $'fixture\ttrue'
}
setopt aliases
[[ $(annotate_true "$1") == 'lmline-candidate: high'* ]] || exit 1
[[ $(__lmline_zsh_alias_names) == *lmline_zsh_disabled_probe* ]] || exit 1
[[ $(__lmline_zsh_alias_names) != *lmline_zsh_global_probe* ]] || exit 1
on_key=$(__lmline_zsh_request_key generate '# synthetic expansion' 9) || exit 1
[[ -n $on_key ]] || exit 1
on_sug=$(__lmline_zsh_suggested_commands_key) || exit 1
[[ -n $on_sug ]] || exit 1
setopt noaliases
[[ $(annotate_true "$1") == 'lmline-candidate: low'* ]] || exit 1
[[ $(__lmline_zsh_alias_names) != *lmline_zsh_disabled_probe* ]] || exit 1
[[ -z $(__lmline_zsh_alias_names) || $(__lmline_zsh_alias_names) != *lmline_zsh_disabled_probe* ]] || exit 1
off_key=$(__lmline_zsh_request_key generate '# synthetic expansion' 9) || exit 1
off_sug=$(__lmline_zsh_suggested_commands_key) || exit 1
[[ $on_key != $off_key ]] || exit 1
[[ $on_sug != $off_sug ]] || exit 1
setopt aliases
[[ $(__lmline_zsh_request_key generate '# synthetic expansion' 9) == "$on_key" ]] || exit 1
[[ $(__lmline_zsh_suggested_commands_key) == "$on_sug" ]] || exit 1
[[ ! -e "$ALIAS_FIXTURE_ROOT/executed-expansion-zsh" ]] || exit 1
ZSH
  "${sandbox[@]}" LMLINE_CONFIG_DIR="$work/config-zsh-expansion" zsh -fie "$work/zsh-client-expansion" "$repo_dir" >"$work/zsh-expansion.out" 2>"$work/zsh-expansion.err" || { cat "$work/zsh-expansion.err" >&2; fail "Zsh alias expansion gating"; }
  [[ ! -e "$work/executed-expansion-zsh" ]] || fail "Zsh disabled alias executed"
  ok "Zsh gates alias availability, risk and request identity on the aliases option"
fi
