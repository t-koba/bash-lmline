#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-endpoint-display.XXXXXX")
trap 'rm -rf "$work"' EXIT
raw_endpoint=$'endpoint_\302\23552;c;payload\302\234suffix'
safe_endpoint_label=endpoint_suffix
unicode_endpoint='unicode-端点'
config_dir=$work/config
lmline=$repo_dir/lmline/lmline
cli() { LMLINE_CONFIG_DIR="$config_dir" "$lmline" "$@"; }
rejected() {
  if cli "$@" >"$work/rejected.out" 2>"$work/rejected.err"; then
    fail 'invalid selection unexpectedly succeeded'
  fi
  rejected_error=$(cat "$work/rejected.err")
  assert_safe_text "$rejected_error" 'rejection diagnostic'
}
for endpoint in "$raw_endpoint" "$safe_endpoint_label" ordinary "$unicode_endpoint"; do
  cli endpoint add "$endpoint" https://endpoint.example/v1 --models-exclude "$raw_endpoint" >/dev/null
  cli model add "$endpoint" first >/dev/null
done
cp "$config_dir/endpoints.tsv" "$work/endpoints.before"
cp "$config_dir/models.tsv" "$work/models.before"
rejected_option() {
  local expected=$1 status=0 output
  shift
  if cli "$@" >"$work/option.out" 2>"$work/option.err"; then
    fail 'unknown profile option unexpectedly succeeded'
  else
    status=$?
  fi
  [[ $status == 2 ]] || fail 'unknown profile option changed its exit status'
  output=$(cat "$work/option.err")
  assert_safe_text "$output" 'unknown-option diagnostic'
  [[ "$output" == *"$expected"* ]] || fail 'unknown-option diagnostic lost its readable label'
}
rejected endpoint add '#hidden' https://example.invalid/v1
rejected_option 'unknown endpoint option: --bad' endpoint add uncommitted https://example.invalid/v1 $'--bad\033[31m'
rejected_option 'unknown model option: --bad' model add ordinary first $'--bad\302\23331m\342\200\256'
rejected_option 'unknown endpoint option: --bad' endpoint remove ordinary $'--bad\033[31m'
cmp -s "$work/endpoints.before" "$config_dir/endpoints.tsv" || fail 'invalid endpoint option changes profile storage'
cmp -s "$work/models.before" "$config_dir/models.tsv" || fail 'invalid model option changes profile storage'
cli model add "$raw_endpoint" second >/dev/null
stored_names=$(cut -f1 "$config_dir/endpoints.tsv")
grep -Fxq "$raw_endpoint" <<<"$stored_names" || fail 'storage preserves raw endpoint names'
# Terminal-facing endpoint candidates are safe by default; shell integrations
# explicitly request the lossless transport and quote before insertion.
safe_completion=$(cli complete endpoints)
assert_safe_text "$safe_completion" 'endpoint completion labels'
expected_completion=$(printf '%s\n' "$safe_endpoint_label" "$safe_endpoint_label" ordinary "$unicode_endpoint")
[[ "$safe_completion" == "$expected_completion" ]] || fail 'endpoint completion defaults to safe readable labels'
raw_completion=$(cli complete endpoints --raw)
[[ "$raw_completion" == "$stored_names" ]] || fail 'endpoint completion transport preserves exact raw names'
raw_rows=$(
  # shellcheck source=lmline/profiles.bash
  source "$repo_dir/lmline/profiles.bash"
  endpoints_file=$config_dir/endpoints.tsv
  models_file=$config_dir/models.tsv
  profile_endpoint_list
  profile_model_list "$raw_endpoint"
)
grep -Fq "$raw_endpoint" <<<"$raw_rows" || fail 'raw profile list adapters stay lossless'
list=$(cli endpoint list)
assert_safe_text "$list" 'endpoint list'
[[ $(cut -f1 <<<"$list") == $(printf '%s\n' "$safe_endpoint_label" "$safe_endpoint_label" ordinary "$unicode_endpoint") ]] || fail 'endpoint list preserves ordinary and Unicode labels'
raw_list=$(cli endpoint list --raw)
[[ $(cut -f1 <<<"$raw_list") == "$stored_names" ]] || fail 'raw endpoint list preserves exact stored names'
model_list=$(cli model list "$raw_endpoint")
assert_safe_text "$model_list" 'model list'
[[ $(cut -f1,2 <<<"$model_list") == $(printf '%s\tfirst\n%s\tsecond' "$safe_endpoint_label" "$safe_endpoint_label") ]] || fail 'model list filters by raw endpoint before rendering'
[[ $(cli complete models --raw "$raw_endpoint") == $'first\nsecond' ]] || fail 'model completion filters by the exact raw endpoint'

# Ambiguous and empty selections offer shell words that recover the raw name.
LC_ALL=C printf -v quoted_endpoint '%q' "$raw_endpoint"
rejected use "$raw_endpoint"
[[ "$rejected_error" == *"multiple models registered for $safe_endpoint_label"* ]] || fail 'ambiguous selection uses a safe endpoint label'
[[ "$rejected_error" == *"lmline use $quoted_endpoint first"* ]] || fail 'choice hint quotes the endpoint reversibly'
# Execute only the generated hint with an external argument-checking stub, not lmline.
hint=$(sed -n '/^  lmline use /{s/^  //;p;q;}' "$work/rejected.err")
mkdir -p "$work/hint-bin"
cat >"$work/hint-bin/lmline" <<'LM_LINE'
#!/usr/bin/env bash
[[ $# == 3 && $1 == use && $2 == "${LMLINE_TEST_EXPECT_ENDPOINT-}" && $3 == first ]]
LM_LINE
chmod +x "$work/hint-bin/lmline"
env PATH="$work/hint-bin:$PATH" LMLINE_TEST_EXPECT_ENDPOINT="$raw_endpoint" \
  bash -c 'eval "$1"' lmline-hint "$hint" || fail 'choice hint recovers the exact raw endpoint'
cli endpoint add "empty-$raw_endpoint" https://empty.example/v1 >/dev/null
rejected use "empty-$raw_endpoint"
LC_ALL=C printf -v quoted_empty '%q' "empty-$raw_endpoint"
[[ "$rejected_error" == *"lmline model refresh $quoted_empty (or lmline model add $quoted_empty MODEL)"* ]] || fail 'empty selection quotes both command hints'

# Explicit lookup/selection and both current matching paths retain raw keys.
cli use "$raw_endpoint" first >/dev/null
saved_endpoint=$(
  # shellcheck disable=SC1090
  source "$config_dir/settings.bash"
  printf '%s' "$LMLINE_ACTIVE_ENDPOINT"
)
[[ "$saved_endpoint" == "$raw_endpoint" ]] || fail 'selection stores the exact raw endpoint'
current=$(cli current)
assert_safe_text "$current" 'current'
[[ "$current" == *$'endpoint=endpoint_suffix\nprofile_status=matched'* ]] || fail 'current matches raw selection and renders a safe endpoint'
config_get=$(cli config get)
assert_safe_text "$config_get" 'config get'
[[ "$config_get" == *"LMLINE_ACTIVE_ENDPOINT='endpoint_suffix'"* ]] || fail 'config get renders the selected endpoint safely'
config_get_raw=$(cli config get --raw)
grep -Fq -- "$raw_endpoint" <<<"$config_get_raw" || fail 'raw config get preserves the selected endpoint'
config_effective=$(cli config effective)
assert_safe_text "$config_effective" 'config effective'
[[ "$config_effective" == *$'LMLINE_ACTIVE_ENDPOINT\tendpoint_suffix\t'* ]] || fail 'config effective renders the selected endpoint safely'
config_effective_raw=$(cli config effective --raw)
grep -Fq -- $'LMLINE_ACTIVE_ENDPOINT\t'"$raw_endpoint"$'\t' <<<"$config_effective_raw" || fail 'raw config effective preserves the selected endpoint'
config_description=$(cli config describe LMLINE_ACTIVE_ENDPOINT)
assert_safe_text "$config_description" 'config description'
[[ "$config_description" == *$'value=endpoint_suffix\n'* ]] || fail 'config describe renders the selected endpoint safely'
config_description_raw=$(cli config describe --raw LMLINE_ACTIVE_ENDPOINT)
grep -Fq -- "value=$raw_endpoint" <<<"$config_description_raw" || fail 'raw config describe preserves the selected endpoint'
mkdir -p "$work/project"
(
  cd "$work/project" || exit
  cli config project-set LMLINE_ACTIVE_ENDPOINT "$raw_endpoint"
  project_config=$(cli config project-get)
  assert_safe_text "$project_config" 'project config get'
  [[ "$project_config" == *"LMLINE_ACTIVE_ENDPOINT='endpoint_suffix'"* ]] || fail 'project config renders endpoint safely'
  project_config_raw=$(cli config project-get --raw)
  grep -Fq -- "$raw_endpoint" <<<"$project_config_raw" || fail 'raw project config preserves endpoint bytes'
)
sed '/LMLINE_ACTIVE_ENDPOINT=/d' "$config_dir/settings.bash" >"$work/fallback-settings"
cp "$work/fallback-settings" "$config_dir/settings.bash"
[[ $(cli current) == *profile_status=unmatched ]] || fail 'shared URL and model do not identify a unique endpoint'
cli config set LMLINE_MODEL second
fallback=$(cli current)
assert_safe_text "$fallback" 'fallback current'
[[ "$fallback" == *$'endpoint=endpoint_suffix\nprofile_status=matched'* ]] || fail 'base URL fallback renders a safe endpoint'
for endpoint in ordinary "$unicode_endpoint"; do
  cli use "$endpoint" first >/dev/null
  [[ $(cli current) == *"endpoint=$endpoint"* ]] || fail 'ordinary and Unicode selection stays readable'
done
cli use "$raw_endpoint" first >/dev/null

unknown="missing-$raw_endpoint"
rejected use "$unknown"
rejected model add "$unknown" first
rejected model refresh "$unknown"
rejected endpoint remove "$unknown"
rejected endpoint set-secret "$unknown"
rejected model remove "$raw_endpoint" missing
rejected use "$raw_endpoint" missing
# Empty input exercises the prompt without ever storing or supplying a secret.
if printf '\n' | cli endpoint set-secret "$raw_endpoint" >"$work/prompt.out" 2>"$work/prompt.err"; then
  fail 'empty secret should be rejected'
fi
prompt=$(cat "$work/prompt.err")
assert_safe_text "$prompt" 'secret prompt'
[[ "$prompt" == *"endpoint $safe_endpoint_label API key:"* ]] || fail 'secret prompt uses a safe endpoint label'
[[ ! -d "$config_dir/secrets" ]] || fail 'display test must not write secrets'

# Refresh uses the raw endpoint for its lookup, request URL, merge and warnings.
mkdir -p "$work/bin"
cat >"$work/bin/curl" <<'CURL'
#!/usr/bin/env bash
[[ ${LMLINE_TEST_FETCH_FAIL:-0} == 0 ]] || exit 1
[[ ${!#} == https://endpoint.example/v1/models ]] || exit 1
printf '{"data":[{"id":"second"}]}\n'
CURL
chmod +x "$work/bin/curl"
PATH="$work/bin:$PATH" LMLINE_CONFIG_DIR="$config_dir" "$lmline" model refresh "$raw_endpoint" >"$work/refresh.out" 2>"$work/refresh.err" || fail 'raw endpoint refresh succeeds'
refresh=$(cat "$work/refresh.err")
assert_safe_text "$refresh" 'refresh summary'
[[ "$refresh" == *"models for $safe_endpoint_label"* && "$refresh" == *"no longer served by $safe_endpoint_label; run lmline use $quoted_endpoint MODEL"* ]] || fail 'refresh summary and removed selection warning render endpoints safely'
[[ $(cli complete models --raw "$raw_endpoint") == second ]] || fail 'refresh merges under the exact raw endpoint'
[[ $(cli complete models --raw "$safe_endpoint_label") == first ]] || fail 'refresh leaves display-colliding endpoints alone'
if PATH="$work/bin:$PATH" LMLINE_TEST_FETCH_FAIL=1 cli model refresh "$raw_endpoint" >"$work/fetch.out" 2>"$work/fetch.err"; then
  fail 'failed fetch must fail'
fi
fetch_error=$(cat "$work/fetch.err")
assert_safe_text "$fetch_error" 'refresh failure'
[[ "$fetch_error" == *"model refresh failed for endpoint: $safe_endpoint_label"* ]] || fail 'refresh failure uses a safe endpoint label'

# Doctor's invalid-jq and orphan warnings use labels, not raw endpoint bytes.
printf '%s\thttps://invalid.example/v1\t\t\t\t\t\t\t\t[\t\t\t\tapi-key\n' "$raw_endpoint" >>"$config_dir/endpoints.tsv"
printf '%s\tmissing\t\t\t\tchat\n' "$unknown" >>"$config_dir/models.tsv"
doctor=$(cli doctor)
assert_safe_text "$doctor" 'doctor'
[[ "$doctor" == *"endpoint $safe_endpoint_label has an invalid models_jq"* ]] || fail 'doctor sanitizes endpoint validation warnings'
[[ "$doctor" == *"unknown endpoint: missing-$safe_endpoint_label/missing"* ]] || fail 'doctor sanitizes orphan endpoint warnings'
if cli endpoint remove "$raw_endpoint" --keep-secret >"$work/remove.out" 2>"$work/remove.err"; then
  fail 'selected endpoint removal must be refused'
else
  remove_status=$?
fi
[[ $remove_status == 2 ]] || fail 'selected endpoint removal returns usage status'
remove=$(cat "$work/remove.err")
assert_safe_text "$remove" 'selected endpoint removal'
[[ "$remove" == *"cannot remove selected endpoint $safe_endpoint_label"* ]] || fail 'selected endpoint removal uses a safe label'
[[ "$remove" == *"change its effective selection to another endpoint first"* ]] || fail 'selected endpoint removal explains how to proceed'
[[ "$remove" == *"\`lmline use\` changes user settings and overrides environment values"* ]] || fail 'selected endpoint removal explains environment precedence'
[[ "$remove" == *"update any project override too"* ]] || fail 'selected endpoint removal warns about project overrides'
[[ "$remove" == *"clearing only LMLINE_ACTIVE_ENDPOINT leaves its copied route active"* ]] || fail 'selected endpoint removal warns that clearing its marker is insufficient'
[[ $(cli complete models --raw "$raw_endpoint") == second ]] || fail 'refused removal preserves the selected endpoint models'
cli use ordinary first >/dev/null
cli endpoint remove "$raw_endpoint" --keep-secret >"$work/remove.out" 2>"$work/remove.err"
remove=$(cat "$work/remove.err")
assert_safe_text "$remove" 'unselected endpoint removal'
[[ $(cli current) == *$'endpoint=ordinary\nprofile_status=matched'* ]] || fail 'removal preserves the newly selected endpoint'
[[ $(cli complete models --raw "$safe_endpoint_label") == first ]] || fail 'removal keeps display-colliding endpoint models'

# Selected model IDs remain raw in configuration storage but are safe in every
# human-readable configuration view, including the shared project renderer.
raw_model=$'model_\302\23552;c;payload\302\234suffix'
model_label=model_suffix
cli config set LMLINE_MODEL ordinary-model
ordinary_model_description=$(cli config describe LMLINE_MODEL)
[[ "$ordinary_model_description" == *$'value=ordinary-model\n'* ]] || fail 'ordinary model labels remain unchanged'
cli config set LMLINE_MODEL "$raw_model"
stored_model=$(
  # shellcheck disable=SC1090
  source "$config_dir/settings.bash"
  printf '%s' "$LMLINE_MODEL"
)
[[ "$stored_model" == "$raw_model" ]] || fail 'model setting preserves the exact raw ID'
model_config_get=$(cli config get)
assert_safe_text "$model_config_get" 'model config get'
[[ "$model_config_get" == *"LMLINE_MODEL='$model_label'"* ]] || fail 'config get renders the selected model safely'
model_config_effective=$(cli config effective)
assert_safe_text "$model_config_effective" 'model config effective'
[[ "$model_config_effective" == *$'LMLINE_MODEL\t'"$model_label"$'\t'* ]] || fail 'config effective renders the selected model safely'
model_config_description=$(cli config describe LMLINE_MODEL)
assert_safe_text "$model_config_description" 'model config description'
[[ "$model_config_description" == *$'value='"$model_label"$'\n'* ]] || fail 'config describe renders the selected model safely'
(
  cd "$work/project" || exit
  cli config project-set LMLINE_MODEL "$raw_model"
  project_raw_model=$(
    # shellcheck disable=SC1091
    source .lmline.bash
    printf '%s' "$LMLINE_MODEL"
  )
  [[ "$project_raw_model" == "$raw_model" ]] || fail 'project setting preserves the exact raw model ID'
  project_model_config=$(cli config project-get)
  assert_safe_text "$project_model_config" 'model project config get'
  [[ "$project_model_config" == *"LMLINE_MODEL='$model_label'"* ]] || fail 'project config renders the selected model safely'
)
# Credential-path diagnostics must sanitize both configured directory paths
# and paths loaded from profile storage, without using those display values for I/O.
unsafe_config_dir=$work/$'\033[31mconfig'
mkdir -p "$unsafe_config_dir" "$work/unsafe-secrets-target"
ln -s "$work/unsafe-secrets-target" "$unsafe_config_dir/secrets"
LMLINE_CONFIG_DIR="$unsafe_config_dir" "$lmline" endpoint add credential-path https://credential.example/v1 >/dev/null
secret_status=0
printf 'synthetic-test-value\n' | LMLINE_CONFIG_DIR="$unsafe_config_dir" "$lmline" endpoint set-secret credential-path \
  >"$work/unsafe-secret.out" 2>"$work/unsafe-secret.err" || secret_status=$?
[[ $secret_status == 2 ]] || fail 'unsafe secrets directory still refuses credential storage'
unsafe_secret_error=$(cat "$work/unsafe-secret.err")
assert_safe_text "$unsafe_secret_error" 'unsafe secrets-directory diagnostic'
[[ "$unsafe_secret_error" == *'secrets directory is unsafe; refusing to store the credential:'* ]] || fail 'unsafe secrets directory remains diagnosable'
[[ -z $(find "$work/unsafe-secrets-target" -type f -print) ]] || fail 'unsafe secrets path stores no synthetic credential'

cli endpoint add stored-path https://stored.example/v1 >/dev/null
stored_secret_path=$work/outside/$'credential\033[31m'
python3 - "$config_dir/endpoints.tsv" stored-path "$stored_secret_path" <<'PY_DATA'
import os, pathlib, sys
path = pathlib.Path(sys.argv[1])
endpoint = os.fsencode(sys.argv[2])
secret = os.fsencode(sys.argv[3])
rows = path.read_bytes().splitlines()
for index, row in enumerate(rows):
    fields = row.split(b"\t")
    if fields and fields[0] == endpoint:
        fields[4] = secret
        rows[index] = b"\t".join(fields)
        break
else:
    raise SystemExit("synthetic endpoint row not found")
path.write_bytes(b"\n".join(rows) + b"\n")
PY_DATA
remove_status=0
cli endpoint remove stored-path >"$work/stored-path.out" 2>"$work/stored-path.err" || remove_status=$?
[[ $remove_status == 0 ]] || fail 'endpoint removal with external stored path preserves its status'
stored_path_error=$(cat "$work/stored-path.err")
assert_safe_text "$stored_path_error" 'stored secret-path diagnostic'
[[ "$stored_path_error" == *"secret file outside $config_dir/secrets was kept:"* ]] || fail 'outside secret path remains diagnosable'
[[ "$stored_path_error" == *'/outside/credential'* ]] || fail 'stored secret path retains its readable label'

ok 'endpoint and model displays are terminal-safe while raw lookup and selection remain exact'
