#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-node-version-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin"
cat >"$work/bin/node" <<'NODE'
#!/usr/bin/env bash
[[ ${1-} == --version ]] || exit 97
printf '%s\n' "${LMLINE_TEST_NODE_VERSION:?}"
NODE
cat >"$work/bin/npm" <<'NPM'
#!/usr/bin/env bash
: >"${LMLINE_TEST_NPM_MARKER:?}"
exit 99
NPM
chmod +x "$work/bin/node" "$work/bin/npm"

run_setup() {
  local version=$1 status=0
  PATH="$work/bin:$PATH" LMLINE_CONFIG_DIR="$work/config" \
    LMLINE_TEST_NODE_VERSION="$version" LMLINE_TEST_NPM_MARKER="$work/npm-called" \
    "$repo_dir/lmline/lmline" copilot setup >"$work/out" 2>"$work/err" || status=$?
  [[ $status == 1 ]] || fail 'unsupported Node version status changed'
  [[ ! -e "$work/npm-called" ]] || fail 'npm was invoked for unsupported Node'
}

control=$'\033[2J'
run_setup "v19.0.0${control}" || fail 'unsafe version setup failed unexpectedly'
! grep -Fq "$control" "$work/err" || fail 'Node version diagnostic leaked a terminal control sequence'
grep -Fq 'found 19.0.0' "$work/err" || fail 'safe Node version text was lost'
[[ ! -s "$work/out" ]] || fail 'unsupported Node version wrote unexpected stdout'

run_setup v19.0.0 || fail 'ordinary version setup failed unexpectedly'
grep -Fq 'found 19.0.0' "$work/err" || fail 'ordinary Node version text changed'

ok 'Copilot Node version diagnostics sanitize controls and preserve ordinary output'
