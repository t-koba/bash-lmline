#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-copilot-client-path.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
control=$'\033[2J'
unsafe_dir="$work/installed-${control}client"
mkdir "$unsafe_dir" "$work/bin"
cp "$repo_dir/lmline/actions.bash" "$unsafe_dir/actions.bash"
cat >"$work/bin/node" <<'NODE'
#!/bin/sh
printf ran >"$LMLINE_TEST_NODE_MARKER"
exit 99
NODE
chmod +x "$work/bin/node"
run_missing_client() {
  local path=$1 status=0
  if PATH="$path" LMLINE_TEST_NODE_MARKER="$work/node-ran" bash -c '
    __lmline_tmp_root() { :; }
    __lmline_engine_error_message() { :; }
    source "$2"
    source "$1"
    __LMLINE_VALIDATION_ISOLATED=1
    __lmline_copilot_candidates "" 0 bash generate "" plain
  ' _ "$unsafe_dir/actions.bash" "$repo_dir/lmline/context.bash" >"$work/out" 2>"$work/err"; then
    fail 'missing Copilot client unexpectedly succeeded'
  else
    status=$?
  fi
  [[ $status == 1 ]] || fail 'missing Copilot client changed its failure status'
  [[ ! -s "$work/out" ]] || fail 'missing Copilot client wrote to stdout'
  [[ ! -e "$work/node-ran" ]] || fail 'missing-client check executed the fake node client'
  cat "$work/err"
}

output=$(run_missing_client "$work/bin:$PATH")
[[ "$output" == lmline-copilot:\ client\ is\ missing:*copilot-client.js ]] || fail 'missing-client diagnostic lost its path context'
for forbidden in $'\033' $'\007' $'\302\233' $'\302\235' $'\302\234' \
  $'\342\200\xae' $'\001' $'\177' $'\t' $'\r' $'\n'; do
  [[ "$output" != *"$forbidden"* ]] || fail 'missing-client diagnostic leaked terminal controls or newlines'
done

mkdir "$work/no-awk"
printf '#!/bin/sh\nexit 127\n' >"$work/no-awk/awk"
chmod +x "$work/no-awk/awk"
fallback=$(run_missing_client "$work/no-awk:$work/bin:$PATH")
[[ "$fallback" == 'lmline-copilot: client is missing: [unavailable]' ]] || fail 'missing-client path did not fail closed when filtering failed'

ok 'missing Copilot client paths are displayed safely'
