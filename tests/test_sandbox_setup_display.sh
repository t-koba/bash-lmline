#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-sandbox-setup-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
umask 077
mkdir "$work/bin" "$work/config" "$work/home" "$work/project"
real_jq=$(command -v jq) || fail 'sandbox setup display test requires jq'
jq_dir=${real_jq%/*}
: >"$work/empty"
cat >"$work/bin/msb" <<'STUB'
#!/usr/bin/env bash
if [[ ${1-} == --version ]]; then printf 'synthetic 0.7.12\n'; exit 0; fi
if [[ ${1-} == --error ]]; then
  case ${2-} in
    inspect) exit 1 ;;
    create|copy|start) exit 0 ;;
    exec)
      printf 'check-output \033[31mred\302\23331m\342\200\256done\n'
      printf 'check-stderr \033[32mgreen\302\23332m\342\200\256done\n' >&2
      exit 0
      ;;
  esac
fi
exit 2
STUB
chmod 700 "$work/bin/msb"
export PATH="$repo_dir/lmline:$work/bin:$jq_dir:/usr/bin:/bin"
esc=$'\033'
c1=$'\302\233'
bidi=$'\342\200\256'
sgr="${esc}[31m"
c1_csi="${c1}31m"
name="synthetic-name${sgr}bold"
image="synthetic-image${c1_csi}plain"
workdir="/workspace${bidi}guest"
check_out="check-output ${sgr}red${c1_csi}${bidi}done"
check_err="check-stderr ${esc}[32mgreen${c1}32m${bidi}done"

sandbox_cli() (
  cd "$work/project"
  LMLINE_CONFIG_DIR="$work/config" HOME="$work/home" \
    LMLINE_MICROSANDBOX_COMMAND="$work/bin/msb" \
    LMLINE_MICROSANDBOX_REQUIRED_COMMANDS=synthetic-check \
    LMLINE_SUGGESTED_COMMANDS_FILE="$work/empty" \
    LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 \
    "$repo_dir/lmline/lmline" sandbox setup "$@"
)
assert_safe() {
  local file=$1 label=$2 control
  for control in "$esc" "$c1" "$bidi"; do
    if LC_ALL=C grep -Fq -- "$control" "$file"; then
      fail "$label contains terminal controls"
    fi
  done
}

sandbox_cli --name "$name" --image "$image" --workspace none --root "$work/project" --workdir "$workdir" >"$work/safe" 2>"$work/safe-err"
assert_safe "$work/safe" 'sandbox setup stdout'
assert_safe "$work/safe-err" 'sandbox setup stderr'
grep -Fq 'sandbox_name=synthetic-namebold' "$work/safe" || fail 'safe sandbox name display'
grep -Fq 'image=synthetic-imageplain' "$work/safe" || fail 'safe sandbox image display'
grep -Fq "workdir=/workspaceguest" "$work/safe" || fail 'safe sandbox workdir display'
grep -Fq 'check-output reddone' "$work/safe" || fail 'safe sandbox command-check output'
grep -Fq 'check-stderr greendone' "$work/safe-err" || fail 'safe sandbox command-check error output'

# --raw may follow ordinary setup arguments; it preserves exact report bytes.
sandbox_cli --name "$name" --image "$image" --workspace none --root "$work/project" --workdir "$workdir" --raw >"$work/raw" 2>"$work/raw-err"
grep -Fq -- "sandbox_name=$name" "$work/raw" || fail 'raw sandbox name changed'
grep -Fq -- "image=$image" "$work/raw" || fail 'raw sandbox image changed'
grep -Fq -- "workdir=$workdir" "$work/raw" || fail 'raw sandbox workdir changed'
grep -Fq -- "$check_out" "$work/raw" || fail 'raw command-check output changed'
grep -Fq -- "$check_err" "$work/raw-err" || fail 'raw command-check stderr changed'
grep -Fq "LMLINE_MICROSANDBOX_NAME 'synthetic-namebold'" "$work/safe" || fail 'safe next-config name display'
grep -Fq "LMLINE_MICROSANDBOX_WORKDIR '/workspaceguest'" "$work/safe" || fail 'safe next-config workdir display'
grep -Fq -- "LMLINE_MICROSANDBOX_NAME '$name'" "$work/raw" || fail 'raw next-config name changed'
grep -Fq -- "LMLINE_MICROSANDBOX_WORKDIR '$workdir'" "$work/raw" || fail 'raw next-config workdir changed'

missing_root="$work/missing${sgr}root"
safe_missing_root=${missing_root//"$sgr"/}
status=0
if sandbox_cli --name safe --workspace none --root "$missing_root" >"$work/fail-safe" 2>"$work/fail-safe-err"; then
  fail 'missing sandbox root unexpectedly succeeded'
else
  status=$?
fi
[[ $status == 2 ]] || fail 'safe sandbox setup changed missing-root status'
assert_safe "$work/fail-safe-err" 'safe sandbox setup error'
grep -Fq "root not found: $safe_missing_root" "$work/fail-safe-err" || fail 'safe missing-root error display'
status=0
if sandbox_cli --raw --name safe --workspace none --root "$missing_root" >"$work/fail-raw" 2>"$work/fail-raw-err"; then
  fail 'raw missing sandbox root unexpectedly succeeded'
else
  status=$?
fi
[[ $status == 2 ]] || fail 'raw sandbox setup changed missing-root status'
grep -Fq -- "$missing_root" "$work/fail-raw-err" || fail 'raw missing-root error changed'

# A value equal to --raw is not mistaken for the display option.
status=0
if sandbox_cli --name --raw --workspace none --root "$missing_root" >"$work/value-safe" 2>"$work/value-safe-err"; then
  fail 'missing root with --raw name unexpectedly succeeded'
else
  status=$?
fi
[[ $status == 2 ]] || fail 'sandbox setup lost option value status'
assert_safe "$work/value-safe-err" 'sandbox setup with --raw as a value'

help=$("$repo_dir/lmline/lmline" sandbox setup --help)
grep -Fq 'sandbox setup [--raw]' <<<"$help" || fail 'sandbox setup help omits --raw'

# The raw option is discoverable in both shell completion implementations.
# shellcheck source=lmline/completions/lmline.bash
source "$repo_dir/lmline/completions/lmline.bash"
COMP_WORDS=(lmline sandbox setup --r)
COMP_CWORD=3
COMP_LINE='lmline sandbox setup --r'
COMP_POINT=${#COMP_LINE}
__lmline_cli_complete
[[ ${COMPREPLY[0]-} == --raw ]] || fail 'Bash sandbox setup completion omits --raw'
if command -v zsh >/dev/null 2>&1; then
  LMLINE_TEST_ZSH_CANDIDATE="$work/zsh-candidates" zsh -f -c '
    typeset -A compstate
    compadd() { printf "%s\n" "$@" > "$LMLINE_TEST_ZSH_CANDIDATE"; }
    source "$1/completions/_lmline"
    CURRENT=4
    words=(lmline sandbox setup --r)
    PREFIX="--r"
    LBUFFER="lmline sandbox setup --r"
    _lmline
    grep -Fxq -- --raw "$LMLINE_TEST_ZSH_CANDIDATE"
  ' zsh-sandbox-setup-completion "$repo_dir/lmline" || fail 'Zsh sandbox setup completion omits --raw'
fi

ok 'sandbox setup renders terminal-safe output with exact raw transport and status preservation'
