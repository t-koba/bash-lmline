#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-sandbox-check.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
umask 077
mkdir "$work/bin" "$work/config" "$work/home"
esc=$'\033'
sgr="${esc}[31m"
c1=$'\302\233'
bidi=$'\342\200\256'
msb_path="$work/bin/msb$sgr"
cat >"$msb_path" <<'STUB'
#!/usr/bin/env bash
[[ ${1-} == --version ]] || exit 2
printf 'synthetic-msb 0.7.12 \033[32mcolored\302\23331m\342\200\256\n'
STUB
chmod 700 "$msb_path"
# Keep the CLI shebang on the supported Bash that runs this test while PATH is narrowed.
ln -s "$BASH" "$work/bin/bash"
export PATH="$repo_dir/lmline:$work/bin:/usr/bin:/bin"

sandbox_cli() {
  LMLINE_CONFIG_DIR="$work/config" HOME="$work/home" \
    LMLINE_MICROSANDBOX_COMMAND="$msb_path" "$repo_dir/lmline/lmline" sandbox check "$@"
}
assert_safe() {
  local file=$1 label=$2 control
  for control in "$esc" "$c1" "$bidi"; do
    if LC_ALL=C grep -Fq -- "$control" "$file"; then
      fail "$label contains terminal controls"
    fi
  done
}

sandbox_cli >"$work/safe"
assert_safe "$work/safe" 'sandbox check'
printf 'available=1\ncommand=%s\npath=%s\nversion=synthetic-msb 0.7.12 colored\n' \
  "${msb_path%"$sgr"}" "${msb_path%"$sgr"}" >"$work/expected-safe"
cmp -s "$work/expected-safe" "$work/safe" || fail 'sandbox check safe display fields'
sandbox_cli --raw >"$work/raw"
printf 'available=1\ncommand=%s\npath=%s\nversion=synthetic-msb 0.7.12 \033[32mcolored\302\23331m\342\200\256\n' \
  "$msb_path" "$msb_path" >"$work/expected-raw"
cmp -s "$work/expected-raw" "$work/raw" || fail 'sandbox check raw transport changed exact values'
if sandbox_cli --raw extra >/dev/null 2>&1; then
  fail 'sandbox check accepts extra raw arguments'
fi
help=$(LMLINE_CONFIG_DIR="$work/config" HOME="$work/home" "$repo_dir/lmline/lmline" sandbox check --help)
grep -Fq 'sandbox check [--raw]' <<<"$help" || fail 'sandbox check help documents raw mode'

missing=$'synthetic-missing\033[31m'
status=0
if LMLINE_CONFIG_DIR="$work/config" HOME="$work/home" LMLINE_MICROSANDBOX_COMMAND="$missing" \
  PATH="$work/bin:/usr/bin:/bin" "$repo_dir/lmline/lmline" sandbox check >"$work/missing-safe" 2>/dev/null; then
  fail 'missing sandbox command unexpectedly succeeded'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'sandbox check changed missing-command exit status'
assert_safe "$work/missing-safe" 'missing sandbox check'
printf 'available=0\ncommand=synthetic-missing\nreason=command_not_found\n' >"$work/missing-expected"
cmp -s "$work/missing-expected" "$work/missing-safe" || fail 'missing command safe display'

# The raw flag is discoverable in both shell completion implementations.
# shellcheck source=lmline/completions/lmline.bash
source "$repo_dir/lmline/completions/lmline.bash"
COMP_WORDS=(lmline sandbox check '')
COMP_CWORD=3
COMP_LINE='lmline sandbox check '
COMP_POINT=${#COMP_LINE}
__lmline_cli_complete
[[ ${COMPREPLY[0]-} == --raw ]] || fail 'Bash sandbox check completion omits --raw'
if command -v zsh >/dev/null 2>&1; then
  LMLINE_TEST_ZSH_CANDIDATE="$work/zsh-candidate" zsh -f -c '
    typeset -A compstate
    compadd() { print -rn -- "${argv[-1]}" > "$LMLINE_TEST_ZSH_CANDIDATE"; }
    source "$1/completions/_lmline"
    CURRENT=4
    words=(lmline sandbox check "")
    PREFIX=""
    LBUFFER="lmline sandbox check "
    _lmline
    [[ "$(<"$LMLINE_TEST_ZSH_CANDIDATE")" == --raw ]]
  ' zsh-sandbox-check-completion "$repo_dir/lmline" || fail 'Zsh sandbox check completion omits --raw'
fi

ok 'sandbox check preserves behavior while rendering safe defaults and exact raw output'
