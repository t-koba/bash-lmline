#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-endpoint-remove-active.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
[[ ${1-} != --version ]] || { printf 'curl test\n'; exit 0; }
out= url=
while (($#)); do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w|-H|--max-time|-X|--data-binary) shift 2 ;;
    -q|-sS|-N) shift ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
[[ -n $out && -n $url ]] || exit 2
printf '%s\n' "$url" >>"$LMLINE_TEST_URL_LOG"
printf '%s\n' '{"choices":[{"message":{"role":"assistant","content":"echo safe"},"finish_reason":"stop"}]}' >"$out"
printf '200\tapplication/json'
CURL
chmod +x "$work/bin/curl"
export HOME="$work" PATH="$work/bin:$PATH" LMLINE_GENERATE_BACKEND=engine \
  LMLINE_HTTP_RETRIES=0 LMLINE_STREAM=0 LMLINE_TEST_URL_LOG="$work/requests"
cli="$repo_dir/lmline/lmline"

# Removing a selected endpoint must fail before touching its route or catalog.
config_dir=$work/selected
mkdir -p "$config_dir"
export LMLINE_CONFIG_DIR=$config_dir
"$cli" endpoint add demo https://demo.test.invalid/v1 >/dev/null
"$cli" model add demo demo-model --api-format chat >/dev/null
"$cli" endpoint add next https://next.test.invalid/v1 >/dev/null
"$cli" model add next next-model --api-format chat >/dev/null
"$cli" use demo demo-model >/dev/null
if "$cli" endpoint remove demo >"$work/remove.out" 2>"$work/remove.err"; then
  fail 'removing the selected endpoint unexpectedly succeeded'
else
  remove_status=$?
fi
[[ $remove_status == 2 ]] || fail 'selected endpoint removal returns usage status'
grep -Fq 'cannot remove selected endpoint demo' "$work/remove.err" || fail 'selected endpoint refusal is explained'
[[ $("$cli" current) == *$'endpoint=demo\nprofile_status=matched'* ]] || fail 'fresh invocation retains the selected endpoint'
[[ $("$cli" complete models --raw demo) == demo-model ]] || fail 'refused removal preserves the endpoint catalog'

# Once another endpoint is selected, removal is safe and a fresh generation
# reaches only the new route.
"$cli" use next next-model >/dev/null
"$cli" endpoint remove demo >/dev/null 2>"$work/unselected.err"
: >"$work/requests"
"$cli" generate 'show something' >"$work/candidates" 2>"$work/generate.err" || {
  cat "$work/generate.err" >&2
  fail 'generation after removing an unselected endpoint'
}
[[ $(cat "$work/candidates") == 'echo safe' ]] || fail 'fake endpoint response is returned'
grep -Fxq 'https://next.test.invalid/v1/chat/completions' "$work/requests" || fail 'fresh generation uses the selected route'
if grep -Fq 'https://demo.test.invalid/' "$work/requests"; then
  fail 'fresh generation contacted the removed endpoint'
fi

# Removing an unselected catalog entry must not rewrite an explicitly
# configured standalone route.
config_dir=$work/standalone
mkdir -p "$config_dir"
export LMLINE_CONFIG_DIR=$config_dir
cat >"$config_dir/settings.bash" <<'SETTINGS'
export LMLINE_BASE_URL=https://standalone.test.invalid/v1
export LMLINE_MODEL=standalone-model
export LMLINE_API_FORMAT=chat
export LMLINE_GENERATE_BACKEND=engine
export LMLINE_HTTP_RETRIES=0
export LMLINE_STREAM=0
SETTINGS
"$cli" endpoint add catalog-only https://catalog.test.invalid/v1 >/dev/null
"$cli" model add catalog-only catalog-model --api-format chat >/dev/null
"$cli" endpoint remove catalog-only >/dev/null 2>"$work/standalone-remove.err"
: >"$work/requests"
"$cli" generate 'show something' >"$work/standalone-candidates" 2>"$work/standalone-generate.err" || {
  cat "$work/standalone-generate.err" >&2
  fail 'standalone generation after catalog removal'
}
[[ $(cat "$work/standalone-candidates") == 'echo safe' ]] || fail 'standalone route still returns candidates'
grep -Fxq 'https://standalone.test.invalid/v1/chat/completions' "$work/requests" || fail 'standalone route survives catalog removal'
if grep -Fq 'https://catalog.test.invalid/' "$work/requests"; then
  fail 'standalone generation contacted the removed catalog endpoint'
fi

# An enabled project override remains effective after lmline use updates only
# the global settings; the refusal must explain which selection to change.
project_dir=$work/project
config_dir=$work/project-config
mkdir -p "$project_dir" "$config_dir"
export LMLINE_CONFIG_DIR=$config_dir LMLINE_PROJECT_CONFIG=1
cd "$project_dir"
"$cli" endpoint add project-active https://project-active.test.invalid/v1 >/dev/null
"$cli" model add project-active project-model >/dev/null
"$cli" endpoint add user-choice https://user-choice.test.invalid/v1 >/dev/null
"$cli" model add user-choice user-model >/dev/null
"$cli" use project-active project-model >/dev/null
"$cli" config project-set LMLINE_ACTIVE_ENDPOINT project-active >/dev/null
"$cli" config project-set LMLINE_BASE_URL https://project-active.test.invalid/v1 >/dev/null
"$cli" config project-set LMLINE_MODEL project-model >/dev/null
"$cli" use user-choice user-model >/dev/null
[[ $("$cli" current) == *$'endpoint=project-active\nprofile_status=matched'* ]] || fail 'project override stays effective after global use'
if "$cli" endpoint remove project-active >"$work/project-remove.out" 2>"$work/project-remove.err"; then
  fail 'project-selected endpoint removal unexpectedly succeeded'
else
  project_remove_status=$?
fi
[[ $project_remove_status == 2 ]] || fail 'project-selected endpoint removal returns usage status'
grep -Fq 'change its effective selection to another endpoint first' "$work/project-remove.err" || fail 'project-selected refusal explains effective selection'
grep -Fq '`lmline use` changes user settings and overrides environment values.' "$work/project-remove.err" || fail 'project-selected refusal explains environment precedence'
grep -Fq 'update any project override too' "$work/project-remove.err" || fail 'project-selected refusal explains project overrides'
# The inverse override masks the saved user selection, not the project one:
# retiring the globally saved endpoint from inside a project must also fail,
# because fresh invocations outside the project still route through it.
inverse_dir=$work/inverse-project
inverse_config=$work/inverse-config
mkdir -p "$inverse_dir" "$inverse_config"
export LMLINE_CONFIG_DIR=$inverse_config LMLINE_PROJECT_CONFIG=1
"$cli" endpoint add retired https://retired.test.invalid/v1 >/dev/null
"$cli" model add retired retired-model >/dev/null
"$cli" endpoint add work https://work.test.invalid/v1 >/dev/null
"$cli" model add work work-model >/dev/null
"$cli" use retired retired-model >/dev/null
cd "$inverse_dir"
"$cli" config project-set LMLINE_ACTIVE_ENDPOINT work >/dev/null
"$cli" config project-set LMLINE_BASE_URL https://work.test.invalid/v1 >/dev/null
"$cli" config project-set LMLINE_MODEL work-model >/dev/null
[[ $("$cli" current) == *$'endpoint=work\nprofile_status=matched'* ]] || fail 'project override masks the saved user selection'
if "$cli" endpoint remove retired >"$work/inverse-remove.out" 2>"$work/inverse-remove.err"; then
  fail 'removing the saved user selection under a project override unexpectedly succeeded'
else
  inverse_remove_status=$?
fi
[[ $inverse_remove_status == 2 ]] || fail 'saved-selection removal returns usage status'
grep -Fq 'a user or environment selection still names it outside this project' "$work/inverse-remove.err" || fail 'saved-selection refusal explains the saved selection'
grep -Fq 'select another endpoint with `lmline use` first' "$work/inverse-remove.err" || fail 'saved-selection refusal explains how to proceed'
[[ $("$cli" complete models --raw retired) == retired-model ]] || fail 'refused saved-selection removal preserves the catalog'
cd "$work"
[[ $("$cli" current) == *$'endpoint=retired\nprofile_status=matched'* ]] || fail 'outside the project the saved selection stays active'
: >"$work/requests"
"$cli" generate 'show something' >"$work/inverse-candidates" 2>"$work/inverse-generate.err" || {
  cat "$work/inverse-generate.err" >&2
  fail 'generation through the saved user selection'
}
grep -Fxq 'https://retired.test.invalid/v1/chat/completions' "$work/requests" || fail 'saved user selection still routes outside the project'

# An environment selection can be masked by the project too, but remains
# active outside it when no user settings assignment overrides it.
env_project=$work/environment-project
env_outside=$work/environment-outside
env_config=$work/environment-config
mkdir -p "$env_project" "$env_outside" "$env_config"
export LMLINE_CONFIG_DIR=$env_config LMLINE_ACTIVE_ENDPOINT=env-retired \
  LMLINE_BASE_URL=https://env-retired.test.invalid/v1 LMLINE_MODEL=env-model
"$cli" endpoint add env-retired https://env-retired.test.invalid/v1 >/dev/null
"$cli" model add env-retired env-model >/dev/null
"$cli" endpoint add env-work https://env-work.test.invalid/v1 >/dev/null
"$cli" model add env-work env-work-model >/dev/null
cd "$env_project"
"$cli" config project-set LMLINE_ACTIVE_ENDPOINT env-work >/dev/null
"$cli" config project-set LMLINE_BASE_URL https://env-work.test.invalid/v1 >/dev/null
"$cli" config project-set LMLINE_MODEL env-work-model >/dev/null
[[ $("$cli" current) == *$'endpoint=env-work\nprofile_status=matched'* ]] || fail 'project masks the environment selection'
if "$cli" endpoint remove env-retired >"$work/environment-remove.out" 2>"$work/environment-remove.err"; then
  fail 'removing an environment-selected endpoint under a project override unexpectedly succeeded'
else
  env_remove_status=$?
fi
[[ $env_remove_status == 2 ]] || fail 'environment-selected removal returns usage status'
grep -Fq 'user or environment selection still names it outside this project' "$work/environment-remove.err" || fail 'environment refusal explains the surviving selection'
cd "$env_outside"
[[ $("$cli" current) == *$'endpoint=env-retired\nprofile_status=matched'* ]] || fail 'environment selection remains matched outside project'
: >"$work/requests"
"$cli" generate 'show something' >"$work/environment-candidates" 2>"$work/environment-generate.err" || {
  cat "$work/environment-generate.err" >&2
  fail 'generation through environment selection outside project'
}
grep -Fxq 'https://env-retired.test.invalid/v1/chat/completions' "$work/requests" || fail 'environment selection routes outside the project'
# An explicit user setting takes precedence over the environment baseline, so
# a stale environment value must not block removal of the now-unselected row.
"$cli" use env-work env-work-model >/dev/null
cd "$env_project"
"$cli" endpoint remove env-retired >/dev/null 2>"$work/environment-unselected.err"
[[ -z $("$cli" model list env-retired) ]] || fail 'masked environment selection does not block unrelated removal'
cd "$env_outside"
[[ $("$cli" current) == *$'endpoint=env-work\nprofile_status=matched'* ]] || fail 'saved user selection takes precedence over environment'
ok 'endpoint removal protects effective and surviving selections while preserving standalone routes'
