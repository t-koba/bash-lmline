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
grep -Fq '`lmline use` changes user settings only; update any project or environment override too' "$work/project-remove.err" || fail 'project-selected refusal explains project overrides'
ok 'endpoint removal protects selected routes, project overrides, and standalone configuration'
