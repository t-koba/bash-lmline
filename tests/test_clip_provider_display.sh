#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-clip-provider-display.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/config" "$work/home"
lmline=$repo_dir/lmline/lmline
raw_provider=$'clip\033[31mprovider\342\200\256'
shown_provider=clipprovider
raw_command=$'fake\033[32m'
shown_command=fake
raw_arg=$'--fixture\033[33m'
shown_arg=--fixture
raw_missing_provider=$'missing\033[34mprovider'
raw_missing_command=$'absent\033[35m'
control=$'\033'
bidi=$'\342\200\256'

safe_output() {
  [[ "$1" != *"$control"* && "$1" != *"$bidi"* ]] || fail "$2 contains terminal controls"
}

cat >"$work/bin/$raw_command" <<'PROVIDER'
#!/usr/bin/env bash
printf '%s\0' "$@" >"${LMLINE_TEST_PROVIDER_ARGS:?}"
if [[ ${LMLINE_TEST_PROVIDER_FAIL:-0} == 1 ]]; then
  printf 'partial synthetic clipboard\n'
  exit 7
fi
printf 'synthetic clipboard\n'
PROVIDER
chmod +x "$work/bin/$raw_command"
printf '%s\t%s\t%s\nplain\t%s\t%s\n%s\t%s\n' \
  "$raw_provider" "$raw_command" "$raw_arg" \
  "$raw_command" "$raw_arg" "$raw_missing_provider" "$raw_missing_command" \
  >"$work/providers.tsv"
cat >"$work/engine" <<'ENGINE'
#!/usr/bin/env bash
line_file=
while (($#)); do
  case "$1" in
    --line-file) line_file=$2; shift 2 ;;
    *) shift ;;
  esac
done
[[ -n "$line_file" && -r "$line_file" ]]
: >"${LMLINE_TEST_ENGINE_CALLED:?}"
cat "$line_file" >"${LMLINE_TEST_ENGINE_INPUT:?}"
printf 'synthetic safe answer\n'
ENGINE
chmod +x "$work/engine"
export HOME="$work/home" LMLINE_CONFIG_DIR="$work/config" LMLINE_PROJECT_CONFIG=0
export LMLINE_CLIPBOARD_PROVIDERS_FILE="$work/providers.tsv" LMLINE_ENGINE="$work/engine"
export LMLINE_TEST_PROVIDER_ARGS="$work/provider-args"
export LMLINE_TEST_ENGINE_CALLED="$work/engine-called" LMLINE_TEST_ENGINE_INPUT="$work/engine-input"
export PATH="$repo_dir/lmline:$work/bin:$PATH"

providers=$("$lmline" clip --providers)
safe_output "$providers" 'provider listing'
expected_provider_row=$(printf '%s\tavailable\t%s\t%s' "$shown_provider" "$shown_command" "$shown_arg")
grep -Fxq "$expected_provider_row" <<<"$providers" || fail 'provider listing sanitizes display fields'

status=$(LMLINE_CLIPBOARD_PROVIDER="$raw_provider" "$lmline" clip --status)
safe_output "$status" 'provider status'
grep -Fxq 'clipboard_provider=clipprovider' <<<"$status" || fail 'provider status sanitizes exact provider name'
grep -Fxq 'clipboard_command=fake' <<<"$status" || fail 'provider status sanitizes command'
grep -Fxq 'clipboard_args=--fixture ' <<<"$status" || fail 'provider status sanitizes arguments'

safe_candidates=$("$lmline" complete clipboard-providers)
safe_output "$safe_candidates" 'provider completion labels'
[[ "$safe_candidates" == $'auto\nclipprovider\nplain\nmissingprovider' ]] || fail 'provider completion is safe by default'
raw_candidates=$("$lmline" complete clipboard-providers --raw)
[[ "$raw_candidates" == "$(printf 'auto\n%s\nplain\n%s' "$raw_provider" "$raw_missing_provider")" ]] || fail 'raw provider completion preserves exact names'
safe_setting_candidates=$("$lmline" complete setting-values LMLINE_CLIPBOARD_PROVIDER)
safe_output "$safe_setting_candidates" 'setting-value completion labels'
[[ "$safe_setting_candidates" == $'auto\nclipprovider\nplain\nmissingprovider' ]] || fail 'setting-value completion defaults to safe labels'
raw_setting_candidates=$("$lmline" complete setting-values LMLINE_CLIPBOARD_PROVIDER --raw)
[[ "$raw_setting_candidates" == "$raw_candidates" ]] || fail 'raw setting-value completion preserves exact names'
if "$lmline" complete setting-values LMLINE_CLIPBOARD_PROVIDER --raw extra >/dev/null 2>&1; then
  fail 'setting-value completion rejects extra raw arguments'
fi
setting_completion_help=$("$lmline" complete setting-values --help)
grep -Fq 'setting-values KEY [--raw]' <<<"$setting_completion_help" || fail 'setting-value completion documents raw mode'
completion_help=$("$lmline" complete clipboard-providers --help)
grep -Fq 'clipboard-providers [--raw]' <<<"$completion_help" || fail 'provider completion documents raw mode'

# Shell completion consumes the raw transport but inserts reversible shell words.
source "$repo_dir/lmline/completions/lmline.bash"
COMP_LINE='lmline clip --provider clip'
COMP_POINT=${#COMP_LINE}
__lmline_complete_names_bash clipboard-providers '' clip
[[ ${#COMPREPLY[@]} == 1 ]] || fail 'Bash provider completion candidate count'
bash_candidate=${COMPREPLY[0]}
safe_output "$bash_candidate" 'Bash provider completion candidate'
bash_decoded=$(bash -c 'eval "printf %s $1"' _ "$bash_candidate")
[[ $bash_decoded == "$raw_provider" ]] || fail 'Bash provider completion preserves exact selection'
COMP_WORDS=(lmline config set LMLINE_CLIPBOARD_PROVIDER clip)
COMP_CWORD=4
COMP_LINE='lmline config set LMLINE_CLIPBOARD_PROVIDER clip'
COMP_POINT=${#COMP_LINE}
__lmline_cli_complete
[[ ${#COMPREPLY[@]} == 1 ]] || fail 'Bash clipboard setting completion candidate count'
safe_output "${COMPREPLY[0]}" 'Bash clipboard setting completion candidate'
bash_decoded=$(bash -c 'eval "printf %s $1"' _ "${COMPREPLY[0]}")
[[ $bash_decoded == "$raw_provider" ]] || fail 'Bash clipboard setting completion preserves exact selection'
if command -v zsh >/dev/null 2>&1; then
  export LMLINE_TEST_ZSH_CANDIDATE="$work/zsh-candidate" LMLINE_TEST_RAW_PROVIDER="$raw_provider"
  zsh -f -c '
    source "$1/completions/_lmline"
    typeset -A compstate
    PREFIX=clip
    LBUFFER="lmline clip --provider clip"
    compadd() { print -rn -- "${argv[-1]}" > "$LMLINE_TEST_ZSH_CANDIDATE" }
    _lmline_complete_profile_names_zsh "$1/lmline" clipboard-providers ""
    candidate=$(<"$LMLINE_TEST_ZSH_CANDIDATE")
    eval "decoded=$candidate"
    [[ $decoded == "$LMLINE_TEST_RAW_PROVIDER" ]]
    CURRENT=5
    words=(lmline config set LMLINE_CLIPBOARD_PROVIDER clip)
    LBUFFER="lmline config set LMLINE_CLIPBOARD_PROVIDER clip"
    _lmline
    setting_candidate=$(<"$LMLINE_TEST_ZSH_CANDIDATE")
    eval "decoded=$setting_candidate"
    [[ $decoded == "$LMLINE_TEST_RAW_PROVIDER" ]]
  ' zsh-provider-completion "$repo_dir/lmline" || fail 'Zsh provider completion preserves exact selection'
  zsh_candidate=$(cat "$work/zsh-candidate")
  safe_output "$zsh_candidate" 'Zsh provider completion candidate'
fi

selected=$("$lmline" clip --use plain)
safe_output "$selected" 'clip --use status'
grep -Fxq 'clipboard_provider=plain' <<<"$selected" || fail 'clip --use keeps provider selection'
grep -Fxq 'clipboard_command=fake' <<<"$selected" || fail 'clip --use sanitizes command display'
rm -f "$work/config/settings.bash"

# The raw provider name, executable name, and argv remain exact for lookup and execution.
clip_output=$(LMLINE_CLIPBOARD_PROVIDER="$raw_provider" "$lmline" clip analyze)
safe_output "$clip_output" 'clip output'
grep -Fq 'clipboard provider=clipprovider' <<<"$clip_output" || fail 'clip status uses safe provider label'
grep -Fq 'synthetic safe answer' <<<"$clip_output" || fail 'local engine stub receives clip request'
[[ -e $work/engine-called ]] || fail 'local engine stub invoked'
printf '%s\0' "$raw_arg" >"$work/expected-provider-args"
cmp -s "$work/expected-provider-args" "$work/provider-args" || fail 'provider argv remains exact'

# Failure diagnostics also display a safe provider label and stop before the engine.
rm -f "$work/engine-called" "$work/provider-args"
status=0
LMLINE_CLIPBOARD_PROVIDER="$raw_provider" LMLINE_TEST_PROVIDER_FAIL=1 \
  "$lmline" clip analyze >"$work/failure.out" 2>"$work/failure.err" || status=$?
(( status == 1 )) || fail 'failed provider status'
[[ ! -s $work/failure.out ]] || fail 'failed provider emitted stdout'
failure=$(cat "$work/failure.err")
safe_output "$failure" 'provider failure diagnostic'
grep -Fq 'clipboard provider failed: clipprovider' <<<"$failure" || fail 'provider failure uses safe label'
[[ ! -e $work/engine-called ]] || fail 'engine invoked after provider failure'

# Missing-command errors must not echo terminal controls from the provider file.
status=0
"$lmline" clip --use "$raw_missing_provider" >"$work/missing.out" 2>"$work/missing.err" || status=$?
(( status == 1 )) || fail 'missing provider command status'
missing=$(cat "$work/missing.err")
safe_output "$missing" 'missing provider diagnostic'
grep -Fq 'clipboard provider command not found: absent' <<<"$missing" || fail 'missing command diagnostic is sanitized'

# Config views render both the selected value and dynamic candidates safely.
printf "export LMLINE_CLIPBOARD_PROVIDER='%s'\\n" "$raw_provider" >"$work/config/settings.bash"
config_get=$("$lmline" config get)
safe_output "$config_get" 'config get'
grep -Fq "export LMLINE_CLIPBOARD_PROVIDER='clipprovider'" <<<"$config_get" || fail 'config get sanitizes provider setting'
config_get_raw=$("$lmline" config get --raw)
grep -Fq -- "$raw_provider" <<<"$config_get_raw" || fail 'raw config get preserves provider setting'
config_effective=$("$lmline" config effective)
safe_output "$config_effective" 'config effective'
grep -Fq $'LMLINE_CLIPBOARD_PROVIDER\tclipprovider\t' <<<"$config_effective" || fail 'config effective sanitizes provider setting'
config_effective_raw=$("$lmline" config effective --raw)
grep -Fq -- $'LMLINE_CLIPBOARD_PROVIDER\t'"$raw_provider"$'\t' <<<"$config_effective_raw" || fail 'raw config effective preserves provider setting'
config_description=$("$lmline" config describe LMLINE_CLIPBOARD_PROVIDER)
safe_output "$config_description" 'config description'
grep -Fxq 'value=clipprovider' <<<"$config_description" || fail 'config description sanitizes provider value'
grep -Fxq 'values=auto clipprovider plain missingprovider' <<<"$config_description" || fail 'config description sanitizes provider candidates'
config_description_raw=$("$lmline" config describe --raw LMLINE_CLIPBOARD_PROVIDER)
grep -Fq -- "value=$raw_provider" <<<"$config_description_raw" || fail 'raw config description preserves provider setting'
grep -Fq -- "values=auto $raw_provider plain $raw_missing_provider" <<<"$config_description_raw" || fail 'raw config description preserves provider candidates'

printf 'ok - clipboard provider terminal displays are safe and raw selection stays exact\n'
