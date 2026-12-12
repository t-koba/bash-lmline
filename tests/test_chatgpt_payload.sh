#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: inspecting a subscription payload starts sign-in or contacts the provider.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/config"
printf '# list files\n' >"$tmp/line"
: >"$tmp/context"
for probe in node curl; do
  cat >"$tmp/$probe" <<'PROBE'
#!/bin/sh
echo "${0##*/}" >>"$HOME/calls"
exit 1
PROBE
  chmod +x "$tmp/$probe"
done

env -i HOME="$tmp" PATH="$tmp:$PATH" LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_AUTH_MODE=chatgpt LMLINE_BASE_URL=https://api.openai.com/v1 \
  "$repo_dir/lmline/engine" --dry-run-payload --mode generate --shell bash \
  --cwd "$tmp" --point 0 --line-file "$tmp/line" --context-file "$tmp/context" \
  >"$tmp/body" 2>"$tmp/err" || fail 'subscription preview failed'
[[ ! -e "$tmp/calls" ]] || fail 'subscription preview invoked node or curl'
jq -e '.model == "<auto-discover>" and .store == false and (.input | length > 0)' \
  "$tmp/body" >/dev/null || fail 'expected a Responses preview without model discovery'
! grep -q 'no API key' "$tmp/err" || fail 'subscription preview requested an API key'
ok 'subscription payload preview needs neither sign-in nor network access'
