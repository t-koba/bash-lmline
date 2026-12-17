#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-risk-notice-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
control=$'\033[2J'
unsafe_reason="unsafe-${control}reason"

run_bash_notice() {
  local risk=$1 reason=$2 output=$3 inserted=$4
  LMLINE_CONFIG_DIR="$work/bash-config" LMLINE_TEST_RISK="$risk" \
    LMLINE_TEST_REASON="$reason" NOTICE_OUT="$output" INSERTED_OUT="$inserted" \
    bash --norc -i -c '
      source "$1/lmline/init.bash"
      __lmline_load_runtime || exit 1
      __lmline_set_line() { printf "%s" "$1" >"$INSERTED_OUT"; }
      __lmline_record_suggestion() { return 0; }
      __lmline_candidate_notice() { printf "%s\\n" "$1" >"$NOTICE_OUT"; }
      __LMLINE_CANDIDATES=("echo safe")
      __LMLINE_CANDIDATE_RISKS=("$LMLINE_TEST_RISK")
      __LMLINE_CANDIDATE_REASONS=("$LMLINE_TEST_REASON")
      __LMLINE_CANDIDATE_FLAGS=(-)
      LMLINE_STATUS_MODE=log LMLINE_RECORD_SUGGESTIONS=0
      __lmline_apply_candidate 0
    ' _ "$repo_dir" >"$work/bash.out" 2>"$work/bash.err"
}

run_zsh_notice() {
  local risk=$1 reason=$2 output=$3 inserted=$4
  LMLINE_CONFIG_DIR="$work/zsh-config" LMLINE_TEST_RISK="$risk" \
    LMLINE_TEST_REASON="$reason" NOTICE_OUT="$output" INSERTED_OUT="$inserted" \
    zsh -f -i -c '
      source "$1/lmline/init.zsh"
      __lmline_zsh_hint() { print -r -- "$1" >"$NOTICE_OUT"; }
      __lmline_zsh_record_suggestion() { return 0; }
      __LMLINE_ZSH_CANDIDATES=("echo safe")
      __LMLINE_ZSH_RISKS=("$LMLINE_TEST_RISK")
      __LMLINE_ZSH_REASONS=("$LMLINE_TEST_REASON")
      __LMLINE_ZSH_FLAGS=(-)
      LMLINE_STATUS_MODE=log LMLINE_RECORD_SUGGESTIONS=0
      __lmline_zsh_apply_index 1
      print -r -- "$BUFFER" >"$INSERTED_OUT"
    ' _ "$repo_dir" >"$work/zsh.out" 2>"$work/zsh.err"
}

for risk in medium high; do
  if [[ $risk == medium ]]; then
    expected='medium-risk; review before Enter'
    expected_bash='unsafe-reason'
    expected_zsh='unsafe-^[[2Jreason'
    expected_insert='echo safe'
  else
    expected='high-risk; inserted as comment'
    expected_bash='unsafe-reason'
    expected_zsh='unsafe-^[[2Jreason'
    expected_insert='# REVIEW REQUIRED: echo safe'
  fi
  run_bash_notice "$risk" "$unsafe_reason" "$work/bash-$risk.notice" "$work/bash-$risk.inserted" || fail 'Bash candidate application failed'
  ! grep -Fq "$control" "$work/bash-$risk.notice" || fail 'Bash risk notice leaked a terminal control sequence'
  grep -Fq "$expected ($expected_bash)" "$work/bash-$risk.notice" || fail 'Bash risk reason did not remain useful'
  [[ $(cat "$work/bash-$risk.inserted") == "$expected_insert" ]] || fail 'Bash inserted command or risk marker changed'

  run_zsh_notice "$risk" "$unsafe_reason" "$work/zsh-$risk.notice" "$work/zsh-$risk.inserted" || fail 'Zsh candidate application failed'
  ! grep -Fq "$control" "$work/zsh-$risk.notice" || fail 'Zsh risk notice leaked a terminal control sequence'
  grep -Fq "$expected ($expected_zsh)" "$work/zsh-$risk.notice" || fail 'Zsh risk reason was not rendered visibly'
  [[ $(cat "$work/zsh-$risk.inserted") == "$expected_insert" ]] || fail 'Zsh inserted command or risk marker changed'
done

run_bash_notice medium 'ordinary reason' "$work/bash-ordinary.notice" "$work/bash-ordinary.inserted" || fail 'Bash ordinary candidate application failed'
grep -Fq 'medium-risk; review before Enter (ordinary reason)' "$work/bash-ordinary.notice" || fail 'Bash ordinary reason changed'
run_zsh_notice medium 'ordinary reason' "$work/zsh-ordinary.notice" "$work/zsh-ordinary.inserted" || fail 'Zsh ordinary candidate application failed'
grep -Fq 'medium-risk; review before Enter (ordinary reason)' "$work/zsh-ordinary.notice" || fail 'Zsh ordinary reason changed'

ok 'Bash and Zsh risk notices sanitize unsafe reasons and retain ordinary text'
