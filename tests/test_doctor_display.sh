#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-doctor-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
umask 077
mkdir "$work/config" "$work/home"
real_jq=$(command -v jq) || fail 'doctor display test requires jq'
real_awk=$(command -v awk) || fail 'doctor display test requires awk'
# Preserve this supported interpreter when the fixture narrows PATH below.
test_bash=$BASH
: >"$work/optional"
printf 'curl\njq\nnode\n' >"$work/required"
: >"$work/curl-denied"
esc=$'\033'
c1=$'\302\233'
bidi=$'\342\200\256'
sgr="${esc}[31m"
c1_csi="${c1}31m"
bin="$work/bin${esc}[36m"
mkdir "$bin"
cat >"$bin/curl" <<'STUB'
#!/usr/bin/env bash
if [[ ${1-} == --version ]]; then printf 'curl 8.10.0 \033[31mred\302\23331m\342\200\256done\n'; exit 0; fi
printf 'unexpected curl request\n' >>"$LMLINE_TEST_CURL_DENIED"
exit 2
STUB
cat >"$bin/jq" <<'STUB'
#!/usr/bin/env bash
if [[ ${1-} == --version ]]; then printf 'jq-1.7 \033[32mgreen\302\23332m\342\200\256done\n'; exit 0; fi
exec "$LMLINE_TEST_REAL_JQ" "$@"
STUB
cat >"$bin/node" <<'STUB'
#!/usr/bin/env bash
if [[ ${1-} == --version ]]; then printf 'v22.10.0 \033[34mblue\302\23334m\342\200\256done\n'; exit 0; fi
exit 2
STUB
chmod 700 "$bin/curl" "$bin/jq" "$bin/node"
export PATH="$bin:/usr/bin:/bin"
base_url="https://example.invalid/${esc}[35m${c1}35m${bidi}done"
safe_base_url="https://example.invalid/done"
model_id="sample-${esc}[31m-id"
safe_model_id=sample--id
curl_version="curl 8.10.0 ${sgr}red${c1_csi}${bidi}done"
jq_version="jq-1.7 ${esc}[32mgreen${c1}32m${bidi}done"
node_version="v22.10.0 ${esc}[34mblue${c1}34m${bidi}done"

doctor_cli() {
  PATH="${LMLINE_TEST_PATH:-$bin:/usr/bin:/bin}" HOME="$work/home" LMLINE_CONFIG_DIR="$work/config" \
    LMLINE_PROJECT_CONFIG=0 LMLINE_BASE_URL="$base_url" LMLINE_MODEL="$model_id" \
    LMLINE_DOCTOR_REQUIRED_COMMANDS_FILE="${LMLINE_TEST_REQUIRED_FILE:-$work/required}" \
    LMLINE_DOCTOR_OPTIONAL_COMMANDS_FILE="$work/optional" \
    LMLINE_TEST_CURL_DENIED="$work/curl-denied" LMLINE_TEST_REAL_JQ="$real_jq" LMLINE_TEST_REAL_AWK="$real_awk" \
    "$test_bash" -p "$repo_dir/lmline/lmline" doctor "$@"
}
assert_safe() {
  local file=$1 label=$2 control
  for control in "$esc" "$c1" "$bidi"; do
    if LC_ALL=C grep -Fq -- "$control" "$file"; then
      fail "$label contains terminal controls"
    fi
  done
}

base_url="" model_id="" LMLINE_API_KEY_FILE="" doctor_cli >"$work/first-run"
for step in 'endpoint add NAME BASE_URL' 'model add NAME MODEL' 'use NAME MODEL'; do
  grep -Fq "lmline $step" "$work/first-run" || fail "missing first-run step: $step"
done
if grep -Fq 'endpoint set-secret' "$work/first-run"; then
  fail 'doctor suggested a secret before registering an endpoint'
fi

printf 'inactive-provider\thttps://example.invalid\n' >"$work/config/endpoints.tsv"
key_file=
for stage in endpoint model; do
  base_url="" model_id="" LMLINE_API_KEY_FILE="$key_file" doctor_cli >"$work/inactive"
  for step in 'endpoint list' 'model list NAME' 'use NAME MODEL'; do
    grep -Fq "lmline $step" "$work/inactive" || fail "missing inactive profile step: $step"
  done
  if grep -Eq 'endpoint (add|set-secret)|inactive-provider|inactive-model' "$work/inactive"; then
    fail 'unexpected inactive profile guidance'
  fi
  grep -Fq 'If MODEL is not listed for NAME: lmline model add NAME MODEL' "$work/inactive" ||
    fail 'registration must depend on the selected endpoint list'
  if [[ $stage == endpoint ]]; then
    printf 'empty-provider\thttps://empty.invalid\n' >>"$work/config/endpoints.tsv"
    key_file=$work/missing
    printf 'inactive-provider\tinactive-model\n' >"$work/config/models.tsv"
  elif ! grep -Fq "API key file is missing" "$work/inactive"; then
    fail "missing file diagnostic lost during setup"
  elif grep -Fq '  -> lmline model add' "$work/inactive"; then
    fail 'doctor suggested registering an existing model'
  fi
done
rm "$work/config/"{endpoints,models}.tsv

doctor_cli >"$work/safe" 2>"$work/safe-err"
assert_safe "$work/safe" 'doctor stdout'
assert_safe "$work/safe-err" 'doctor stderr'
grep -Fq "base_url=$safe_base_url" "$work/safe" || fail 'safe endpoint display'
grep -Fq "model=$safe_model_id" "$work/safe" || fail 'safe model display'
grep -Fq "active_model=$safe_model_id" "$work/safe" || fail 'safe active-model display'
grep -Fq "ok command=curl path=$work/bin/curl" "$work/safe" || fail 'safe command path display'
grep -Fq 'curl: curl 8.10.0 reddone' "$work/safe" || fail 'safe curl version display'
grep -Fq 'jq: jq-1.7 greendone' "$work/safe" || fail 'safe jq version display'
grep -Fq 'node: v22.10.0 bluedone' "$work/safe" || fail 'safe node version display'
grep -Fq 'clipboard' "$work/safe" || fail 'doctor output was truncated before clipboard diagnostics'
[[ ! -s "$work/curl-denied" ]] || fail 'doctor unexpectedly attempted an API request'

history_doctor() {
  LMLINE_HISTORY_SEARCH=$1 LMLINE_HISTORY_SEARCH_ENTRIES=$2 LMLINE_HISTORY_SEARCH_BYTES=$3 \
    doctor_cli "${@:4}"
}
LMLINE_GENERATE_BACKEND=copilot history_doctor 1 000 12000 >"$work/entries"
grep -Fq 'set LMLINE_HISTORY_SEARCH_ENTRIES to a positive integer' "$work/entries" || fail 'missing entry limit remedy'
grep -Fq "history search requires LMLINE_GENERATE_BACKEND=engine" "$work/entries" || fail "missing history backend remedy"
history_doctor 1 50 bad-bound >"$work/bytes" 2>&1
grep -Fq 'set LMLINE_HISTORY_SEARCH_BYTES to a positive integer' "$work/bytes" || fail 'missing byte limit remedy'
if grep -Fq bad-bound "$work/bytes"; then fail 'doctor displayed invalid history setting'; fi
history_doctor invalid-opt-in bad-bound 0 >"$work/invalid" 2>&1
grep -Fq 'LMLINE_HISTORY_SEARCH must be 0 or 1; history search is disabled' "$work/invalid" || fail 'missing history opt-in remedy'
if grep -Eq 'invalid-opt-in|LMLINE_HISTORY_SEARCH_' "$work/invalid"; then fail 'invalid opt-in leaked or checked bounds'; fi
history_doctor invalid-opt-in bad-bound 0 --raw >"$work/invalid-raw" 2>&1
LMLINE_GENERATE_BACKEND=copilot history_doctor 0 bad-bound 0 >"$work/disabled" 2>&1
printf -v huge '%0100d' 1
huge=${huge//0/9}
LMLINE_GENERATE_BACKEND=engine history_doctor 1 "$huge" "$huge" >"$work/huge" 2>&1
LMLINE_GENERATE_BACKEND=copilot history_doctor 1 bad-bound 0 --raw >"$work/raw" 2>"$work/raw-err"
if grep -Eq 'LMLINE_HISTORY_SEARCH|history search requires|bad-bound|invalid-opt-in' "$work/invalid-raw" "$work/disabled" "$work/huge" "$work/raw" "$work/raw-err"; then
  fail 'unexpected history diagnostics for disabled search, capped decimals or raw output'
fi
grep -Fq -- "base_url=$base_url" "$work/raw" || fail 'raw endpoint changed'
grep -Fq -- "model=$model_id" "$work/raw" || fail 'raw model ID changed'
grep -Fq -- "active_model=$model_id" "$work/raw" || fail 'raw active-model ID changed'
grep -Fq -- "ok command=curl path=$bin/curl" "$work/raw" || fail 'raw command path changed'
grep -Fq -- "$curl_version" "$work/raw" || fail 'raw curl version changed'
grep -Fq -- "$jq_version" "$work/raw" || fail 'raw jq version changed'
grep -Fq -- "$node_version" "$work/raw" || fail 'raw node version changed'
grep -Fq 'clipboard' "$work/raw" || fail 'raw doctor output was truncated before clipboard diagnostics'
[[ ! -s "$work/curl-denied" ]] || fail 'raw doctor unexpectedly attempted an API request'

# Detect a broken safe-output filter before diagnostics disappear into process substitutions.
mkdir "$work/failing-awk"
cat >"$work/failing-awk/awk" <<'STUB'
#!/bin/sh
exit 127
STUB
chmod 700 "$work/failing-awk/awk"
status=0
if LMLINE_TEST_PATH="$work/failing-awk:$bin:/usr/bin:/bin" doctor_cli >"$work/filter-failure" 2>"$work/filter-failure-err"; then
  fail 'doctor accepted a failed terminal filter'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'doctor did not report safe-output filter failure'
[[ ! -s "$work/filter-failure" ]] || fail 'doctor emitted diagnostics through a failed filter'
assert_safe "$work/filter-failure-err" 'safe-output filter failure'
grep -Fq 'terminal filtering failed; use --raw' "$work/filter-failure-err" || fail 'doctor hides the safe-output filter failure'
[[ ! -s "$work/curl-denied" ]] || fail 'filter-failure doctor unexpectedly attempted an API request'

status=0
if TMPDIR="$work/missing${sgr}tmp" doctor_cli >"$work/filter-setup-failure" 2>"$work/filter-setup-failure-err"; then
  fail 'doctor accepted a missing temporary root'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'doctor did not report temporary-root setup failure'
assert_safe "$work/filter-setup-failure" 'filter setup failure stdout'
assert_safe "$work/filter-setup-failure-err" 'filter setup failure stderr'
grep -Fq 'terminal filter setup failed; use --raw' "$work/filter-setup-failure-err" || fail 'doctor hides the safe-output setup failure'
[[ ! -s "$work/curl-denied" ]] || fail 'filter-setup doctor unexpectedly attempted an API request'

# A filter that passes the empty-input preflight but fails after rendering real
# doctor output must still make the command fail after both streams are drained.
mkdir "$work/late-failing-awk"
cat >"$work/late-failing-awk/awk" <<'STUB'
#!/usr/bin/env bash
if [[ ${1-} == -W && ${2-} == version ]]; then
  exec "$LMLINE_TEST_REAL_AWK" "$@"
fi
case "$*" in
  *'BEGIN {'*)
    tmp=$(mktemp "${TMPDIR:-/tmp}/lmline-doctor-late-awk.XXXXXX") || exit 1
    cat >"$tmp" || { rm -f "$tmp"; exit 1; }
    fail_after_render=0
    if grep -Fq 'config_dir=' "$tmp"; then fail_after_render=1; fi
    "$LMLINE_TEST_REAL_AWK" "$@" <"$tmp"
    status=$?
    rm -f "$tmp"
    (( status == 0 )) || exit "$status"
    (( fail_after_render )) && exit 1
    exit 0
    ;;
  *) exec "$LMLINE_TEST_REAL_AWK" "$@" ;;
esac
STUB
chmod 700 "$work/late-failing-awk/awk"
status=0
if LMLINE_TEST_PATH="$work/late-failing-awk:$bin:/usr/bin:/bin" doctor_cli >"$work/filter-late-failure" 2>"$work/filter-late-failure-err"; then
  fail 'doctor accepted a renderer failure after successful preflight'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'doctor did not report a late renderer failure'
assert_safe "$work/filter-late-failure" 'late renderer failure stdout'
assert_safe "$work/filter-late-failure-err" 'late renderer failure stderr'
grep -Fq "config_dir=$work/config" "$work/filter-late-failure" || fail 'late renderer failure lost sanitized stdout'
grep -Fxq 'lmline: doctor safe output unavailable because terminal filtering failed; use --raw to inspect unfiltered diagnostics' "$work/filter-late-failure-err" || fail 'late renderer failure lacks a safe recovery diagnostic'
[[ ! -s "$work/curl-denied" ]] || fail 'late-filter doctor unexpectedly attempted an API request'
status=0
if LMLINE_TEST_PATH="$work/late-failing-awk:$bin:/usr/bin:/bin" doctor_cli --raw >"$work/filter-late-raw" 2>"$work/filter-late-raw-err"; then
  status=0
else
  status=$?
fi
[[ $status == 0 ]] || fail 'raw doctor was affected by a safe-output filter failure'
grep -Fq -- "base_url=$base_url" "$work/filter-late-raw" || fail 'raw doctor output changed when the safe-output filter fails'
! grep -Fq 'terminal filtering failed' "$work/filter-late-raw-err" || fail 'raw doctor reported a safe-output filter failure'

missing_file="$work/missing${sgr}commands"
safe_missing_file=${missing_file//"$sgr"/}
status=0
if LMLINE_TEST_REQUIRED_FILE="$missing_file" doctor_cli >"$work/error-safe" 2>"$work/error-safe-err"; then
  fail 'doctor unexpectedly accepted a missing command list'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'safe doctor changed missing-file status'
assert_safe "$work/error-safe-err" 'safe doctor error'
grep -Fq "file is not readable: $safe_missing_file" "$work/error-safe-err" || fail 'safe doctor error text changed'

# A delayed sanitizer must finish both process-substitution streams before the
# CLI returns, so callers can read the complete diagnostic immediately.
mkdir "$work/delayed-awk"
cat >"$work/delayed-awk/awk" <<'STUB'
#!/usr/bin/env bash
if [[ ${1-} == -W && ${2-} == version ]]; then
  exec "$LMLINE_TEST_REAL_AWK" "$@"
fi
case "$*" in
  *'BEGIN {'*)
    tmp=$(mktemp "${TMPDIR:-/tmp}/lmline-doctor-awk.XXXXXX") || exit 1
    cat >"$tmp" || { rm -f "$tmp"; exit 1; }
    if [[ -s "$tmp" ]]; then sleep 0.35; fi
    "$LMLINE_TEST_REAL_AWK" "$@" <"$tmp"
    status=$?
    rm -f "$tmp"
    exit "$status"
    ;;
  *) exec "$LMLINE_TEST_REAL_AWK" "$@" ;;
esac
STUB
chmod 700 "$work/delayed-awk/awk"
status=0
if LMLINE_TEST_PATH="$work/delayed-awk:$bin:/usr/bin:/bin" LMLINE_TEST_REQUIRED_FILE="$missing_file" doctor_cli >"$work/error-delayed" 2>"$work/error-delayed-err"; then
  fail 'doctor unexpectedly accepted a missing command list with delayed renderers'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'delayed-renderer doctor changed missing-file status'
assert_safe "$work/error-delayed" 'delayed doctor stdout'
assert_safe "$work/error-delayed-err" 'delayed doctor stderr'
grep -Fq "config_dir=$work/config" "$work/error-delayed" || fail 'doctor returned before delayed stdout rendering completed'
grep -Fq "file is not readable: $safe_missing_file" "$work/error-delayed-err" || fail 'doctor returned before delayed stderr rendering completed'
status=0
if LMLINE_TEST_REQUIRED_FILE="$missing_file" doctor_cli --raw >"$work/error-raw" 2>"$work/error-raw-err"; then
  fail 'raw doctor unexpectedly accepted a missing command list'
else
  status=$?
fi
[[ $status == 1 ]] || fail 'raw doctor changed missing-file status'
grep -Fq -- "$missing_file" "$work/error-raw-err" || fail 'raw doctor error text changed'

help=$(LMLINE_CONFIG_DIR="$work/config" HOME="$work/home" LMLINE_PROJECT_CONFIG=0 "$test_bash" -p "$repo_dir/lmline/lmline" doctor --raw --help)
grep -Fq 'doctor [--raw] [--check-api]' <<<"$help" || fail 'doctor help omits raw mode'

# The raw flag is discoverable in both shell completion implementations.
# shellcheck source=lmline/completions/lmline.bash
source "$repo_dir/lmline/completions/lmline.bash"
COMP_WORDS=(lmline doctor --r)
COMP_CWORD=2
COMP_LINE='lmline doctor --r'
COMP_POINT=${#COMP_LINE}
__lmline_cli_complete
[[ ${COMPREPLY[0]-} == --raw ]] || fail 'Bash doctor completion omits --raw'
if command -v zsh >/dev/null 2>&1; then
  LMLINE_TEST_ZSH_CANDIDATES="$work/zsh-candidates" zsh -f -c '
    typeset -A compstate
    compadd() { printf "%s\n" "$@" > "$LMLINE_TEST_ZSH_CANDIDATES"; }
    source "$1/completions/_lmline"
    CURRENT=3
    words=(lmline doctor --r)
    PREFIX="--r"
    LBUFFER="lmline doctor --r"
    _lmline
    grep -Fxq -- --raw "$LMLINE_TEST_ZSH_CANDIDATES"
  ' zsh-doctor-completion "$repo_dir/lmline" || fail 'Zsh doctor completion omits --raw'
fi

# Raw orphan-model warnings preserve model bytes; safe doctor output sanitizes them.
: >"$work/config/endpoints.tsv"
printf 'sample-endpoint\t%s\t\t\t\tchat\n' "$model_id" >"$work/config/models.tsv"
doctor_cli >"$work/model-warning-safe" 2>"$work/model-warning-safe-err"
assert_safe "$work/model-warning-safe" 'safe model warning'
grep -Fq 'model references unknown endpoint: sample-endpoint/sample--id' "$work/model-warning-safe" || fail 'safe model warning is readable'
doctor_cli --raw >"$work/model-warning-raw" 2>"$work/model-warning-raw-err"
grep -Fq -- "model references unknown endpoint: sample-endpoint/$model_id" "$work/model-warning-raw" || fail 'raw model warning changed the exact ID'

ok 'doctor renders terminal-safe identifiers by default and preserves exact identifiers in raw output'
