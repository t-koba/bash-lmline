#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-config-readout-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
repo=$repo_dir
lmline=$repo/lmline/lmline
config_dir=$work/config
mkdir -p "$config_dir" "$work/home" "$work/project"
esc=$'\033'
c1=$'\302\233'
bidi=$'\342\200\256'
tab=$'\t'
base="https://example.invalid/${esc}[31mred${c1}31m${bidi}done"
model="model-${esc}[32mgreen${c1}32m${bidi}done${tab}extra-column"
secret_file="$work/key-file"
printf "export LMLINE_BASE_URL='%s'\nexport LMLINE_MODEL='%s'\nexport LMLINE_API_KEY_FILE='%s'\nexport LMLINE_TEST_SECRET='synthetic-secret'\n" \
  "$base" "$model" "$secret_file" >"$config_dir/settings.bash"
cp "$config_dir/settings.bash" "$work/settings.before"

cli() (
  unset LMLINE_BASE_URL LMLINE_MODEL LMLINE_API_KEY_FILE
  LMLINE_CONFIG_DIR="$config_dir" HOME="$work/home" LMLINE_PROJECT_CONFIG=0 \
    "$lmline" "$@"
)
assert_safe() {
  local file=$1 control
  for control in "$esc" "$c1" "$bidi"; do
    if grep -Fq -- "$control" "$file"; then
      fail "${file##*/} exposes terminal controls"
    fi
  done
}
assert_has() {
  grep -Fq -- "$2" "$1" || fail "${1##*/} omits expected data"
}

cli config get >"$work/get.safe"
cli config get --raw >"$work/get.raw"
cli config effective >"$work/effective.safe"
cli config effective --raw >"$work/effective.raw"
cli config describe LMLINE_MODEL >"$work/describe.safe"
cli config describe --raw LMLINE_MODEL >"$work/describe.raw"
assert_safe "$work/get.safe"
assert_safe "$work/effective.safe"
assert_safe "$work/describe.safe"
for file in "$work/get.safe" "$work/describe.safe"; do
  if grep -Fq -- "$tab" "$file"; then fail "${file##*/} retains a setting tab"; fi
done
awk -F '\t' '$1 == "LMLINE_MODEL" && NF == 4 { found = 1 } END { exit !found }' "$work/effective.safe" || fail 'effective output preserves its four-column structure'
assert_has "$work/get.raw" "$base"
assert_has "$work/get.raw" "$model"
assert_has "$work/get.safe" 'export LMLINE_TEST_SECRET=***REDACTED***'
assert_has "$work/get.raw" 'export LMLINE_TEST_SECRET=***REDACTED***'
if grep -Fq -- 'synthetic-secret' "$work/get.raw"; then fail 'raw config get exposes a secret-like value'; fi
sed -E 's/^(export LMLINE_[A-Z0-9_]*(TOKEN|SECRET|PASSWORD|PASS|KEY)=).*/\1***REDACTED***/' \
  "$config_dir/settings.bash" >"$work/get.expected"
cmp -s "$work/get.expected" "$work/get.raw" || fail 'raw config get changes bytes beyond redaction'
assert_has "$work/effective.raw" "$base"
assert_has "$work/effective.raw" "$model"
assert_has "$work/describe.raw" "$model"
assert_has "$work/effective.safe" $'LMLINE_API_KEY_FILE\t***REDACTED***\t'
assert_has "$work/effective.raw" $'LMLINE_API_KEY_FILE\t***REDACTED***\t'
cli config describe LMLINE_API_KEY_FILE >"$work/secret.safe"
assert_has "$work/secret.safe" 'value=***REDACTED***'
cli config describe --raw LMLINE_API_KEY_FILE >"$work/secret.raw"
assert_has "$work/secret.raw" 'value=***REDACTED***'
cmp -s "$work/settings.before" "$config_dir/settings.bash" || fail 'readout changes stored user settings'

cat >"$work/project/.lmline.bash" <<EOF_PROJECT
export LMLINE_BASE_URL='$base'
export LMLINE_MODEL='$model'
export LMLINE_TEST_SECRET='synthetic-secret'
EOF_PROJECT
cp "$work/project/.lmline.bash" "$work/project.before"
(
  cd "$work/project" || exit
  cli config project-get >"$work/project.safe"
  cli config project-get --raw >"$work/project.raw"
)
assert_safe "$work/project.safe"
if grep -Fq -- "$tab" "$work/project.safe"; then fail 'project.safe retains a setting tab'; fi
if grep -Fq -- 'synthetic-secret' "$work/project.safe"; then fail 'project-get exposes a secret-like value'; fi
assert_has "$work/project.raw" "$base"
assert_has "$work/project.raw" "$model"
assert_has "$work/project.raw" 'export LMLINE_TEST_SECRET=***REDACTED***'
if grep -Fq -- 'synthetic-secret' "$work/project.raw"; then fail 'raw project-get exposes a secret-like value'; fi
sed -E 's/^(export LMLINE_[A-Z0-9_]*(TOKEN|SECRET|PASSWORD|PASS|KEY)=).*/\1***REDACTED***/' \
  "$work/project.before" >"$work/project.expected"
cmp -s "$work/project.expected" "$work/project.raw" || fail 'raw project-get changes bytes beyond redaction'
cmp -s "$work/project.before" "$work/project/.lmline.bash" || fail 'readout changes stored project settings'

for mode in safe raw; do
  if [[ $mode == raw ]]; then
    if cli config describe --raw LMLINE_UNKNOWN >"$work/unknown.out" 2>"$work/unknown.err"; then
      fail 'raw describe accepts an unknown setting'
    else
      status=$?
    fi
  else
    if cli config describe LMLINE_UNKNOWN >"$work/unknown.out" 2>"$work/unknown.err"; then
      fail 'describe accepts an unknown setting'
    else
      status=$?
    fi
  fi
  [[ $status == 2 ]] || fail "$mode describe changes unknown-setting exit status"
done

# The CLI completion offers the lossless mode before positional setting names.
source "$repo/lmline/completions/lmline.bash"
lmline() { "$repo/lmline/lmline" "$@"; }
COMP_WORDS=(lmline config effective --r)
COMP_CWORD=3
COMP_LINE='lmline config effective --r'
COMP_POINT=${#COMP_LINE}
__lmline_cli_complete
[[ " ${COMPREPLY[*]} " == *' --raw '* ]] || fail 'Bash completion omits config --raw'
if command -v zsh >/dev/null 2>&1; then
  zsh -c '
    source "$1"
    output_file=$2
    disable compadd
    compadd() { print -rl -- "$@" >> "$output_file"; }
    words=(lmline config effective --r)
    CURRENT=4
    PREFIX=--r
    LBUFFER="lmline config effective --r"
    _lmline
  ' config-completion "$repo/lmline/completions/_lmline" "$work/zsh-completions"
  grep -Fxq -- --raw "$work/zsh-completions" || fail 'Zsh completion omits config --raw'
fi

ok 'configuration readouts sanitize terminal controls by default and retain an explicit redacted raw mode'
