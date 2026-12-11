#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=lmline/context.bash
source "$repo_dir/lmline/context.bash"
# shellcheck source=lmline/actions.bash
source "$repo_dir/lmline/actions.bash"
# shellcheck source=lmline/policy.bash
source "$repo_dir/lmline/policy.bash"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-risk-reason-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
__lmline_run_explain_engine() { printf 'Synthetic explanation\n'; }

run_explanation() {
  LMLINE_CONFIG_DIR="$work/config" LMLINE_RISK_PATTERNS_FILE="$work/risk_patterns.tsv" \
    LMLINE_INCLUDE_SHELL_CONTEXT=0 LMLINE_INCLUDE_CWD_CONTEXT=0 \
    LMLINE_INCLUDE_GIT_CONTEXT=0 LMLINE_INCLUDE_PROJECT_CONTEXT=0 \
    LMLINE_INCLUDE_SUGGESTED_COMMANDS=0 LMLINE_TOOL_MODE=none LMLINE_STREAM=0 \
    __lmline_print_explanation synthetic-engine bash 'echo hi' 7 'lmline: ' \
      >"$work/out" 2>"$work/err"
}

control=$'\033[2J'
printf 'low\t*echo*\tunsafe-%sreason\n' "$control" >"$work/risk_patterns.tsv"
run_explanation || fail 'synthetic explanation with custom risk rule failed'
risk_line=$(grep '^lmline: risk=' "$work/out") || fail 'risk summary missing'
[[ "$risk_line" == 'lmline: risk=low reason=unsafe-reason' ]] || fail 'custom risk reason was not sanitized'
! grep -Fq "$control" "$work/out" || fail 'custom risk reason leaked a terminal control sequence'
grep -q '^Synthetic explanation$' "$work/out" || fail 'synthetic engine output missing'
[[ ! -s "$work/err" ]] || fail 'valid custom risk rule wrote diagnostics'

printf 'low\t*echo*\tordinary custom reason\n' >"$work/risk_patterns.tsv"
run_explanation || fail 'ordinary custom explanation failed'
risk_line=$(grep '^lmline: risk=' "$work/out") || fail 'ordinary risk summary missing'
[[ "$risk_line" == 'lmline: risk=low reason=ordinary custom reason' ]] || fail 'ordinary custom reason changed'

ok 'explanation sanitizes custom risk reasons and retains ordinary text'
