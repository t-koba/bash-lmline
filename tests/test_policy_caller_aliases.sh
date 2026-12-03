#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# Feed the protected annotation path directly: no provider or candidate runs.
work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-alias-risk.XXXXXX")
trap 'rm -rf "$work"' EXIT
annotate() {
  printf 'fixture\t%s\n' "$1" | __lmline_validation_run copilot "$target" rewrite
}
check_risk() {
  local candidate=$1 level=$2 reason=${3:-$alias_reason} record
  record=$(annotate "$candidate") || return 1
  [[ $record == "lmline-candidate: $level"$'\t'"$reason"$'\tcopilot:fixture\t'"$candidate" ]] ||
    fail "$target: expected $level ($reason) for $candidate, got $record"
}
# shellcheck source=lmline/validation-boundary.bash
source "$repo_dir/lmline/validation-boundary.bash"
alias_reason='caller alias invocation (expansion not inspected)'
no_match='no matching risk rule'

shells=(bash)
command -v zsh >/dev/null && shells+=(zsh)
for target in "${shells[@]}"; do
  # An alias with no fallback verifies availability and annotation together.
  # Use a builtin alias name as well so the quoted and nested controls pass
  # validation without requiring an alias in those namespaces.
  export LMLINE_SHELL_ALIASES=$'lmline-risk-alias\ntrue\ncommand'
  check_risk lmline-risk-alias high
  check_risk 'command lmline-risk-missing' high
  check_risk 'true > /dev/null' high # The shipped redirect rule is medium.
  check_risk 'printf "%s" "$(lmline-risk-alias)"' high
  check_risk 'printf "%s" `lmline-risk-alias`' high
  check_risk 'cat <(lmline-risk-alias)' high
  check_risk 'cat >(lmline-risk-alias)' high
  check_risk 'printf lmline-risk-alias' low "$no_match"
  check_risk '"true"' low "$no_match"
  check_risk 'builtin true' low "$no_match"
  check_risk "bash -c 'true'" low "$no_match"
  if [[ $target == zsh ]]; then
    check_risk "zsh -f -c 'true'" low "$no_match"
    check_risk 'repeat 1 lmline-risk-alias' high
  fi

  LMLINE_SHELL_FUNCTIONS=lmline-risk-alias check_risk lmline-risk-alias high
  LMLINE_SHELL_ALIASES=: LMLINE_SHELL_FUNCTIONS=fixture_fun check_risk fixture_fun low "$no_match"

  # A match in a replacement file wins; an unmatched alias still falls back.
  printf 'low\t* true *\tfixture override\n' >"$work/rules"
  LMLINE_RISK_PATTERNS_FILE="$work/rules" check_risk true low 'fixture override'
  LMLINE_RISK_PATTERNS_FILE="$work/rules" check_risk lmline-risk-alias high
  unset LMLINE_SHELL_ALIASES
  check_risk true low "$no_match"
done
ok 'Bash and available Zsh annotate only recognized caller alias uses and respect risk precedence'

# Plain assignments, not exports, exercise the validator's config forwarding.
target=bash
export LMLINE_SHELL_ALIASES=lmline-risk-alias
LMLINE_RISK_ALIAS_LEVEL=medium
check_risk lmline-risk-alias medium
LMLINE_RISK_ALIAS_LEVEL=low
check_risk lmline-risk-alias low
LMLINE_RISK_ALIAS_LEVEL=invalid
check_risk lmline-risk-alias high
LMLINE_RISK_ALIAS_LEVEL=''
check_risk lmline-risk-alias high
ok 'Caller alias risk level is forwarded with a high fallback for invalid or empty settings'

config_dir=$work/config
alias_config=$(LMLINE_CONFIG_DIR="$config_dir" "$repo_dir/lmline/lmline" config describe LMLINE_RISK_ALIAS_LEVEL)
grep -qx 'default=high' <<<"$alias_config" || fail 'alias risk setting default'
alias_values=$(LMLINE_CONFIG_DIR="$config_dir" "$repo_dir/lmline/lmline" complete setting-values LMLINE_RISK_ALIAS_LEVEL)
[[ "$alias_values" == $'low\nmedium\nhigh' ]] || fail 'alias risk setting values'
LMLINE_CONFIG_DIR="$config_dir" "$repo_dir/lmline/lmline" config set LMLINE_RISK_ALIAS_LEVEL medium
LMLINE_CONFIG_DIR="$config_dir" "$repo_dir/lmline/lmline" config get | grep -qx "export LMLINE_RISK_ALIAS_LEVEL='medium'" ||
  fail 'alias risk setting round trip'
ok 'Caller alias risk setting is discoverable and configurable through the CLI'
