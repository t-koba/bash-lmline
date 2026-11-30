#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: concurrent widgets can mix suggestion records, and malformed mode markers can skew counts.

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-suggestion-history.XXXXXX")
cleanup() {
  rm -rf "$tmp"
}
trap cleanup EXIT

# A complete record has six fields in a fixed order; only those fields are
# eligible for the history readers.
append_history_record() {
  printf 'id=%s\ntimestamp=2026-01-01T00:00:00Z\ncwd=/work\nmode=%s\noriginal=original-%s\ncandidate=candidate-%s\n' \
    "$1" "$2" "$1" "$1"
}

mkdir "$tmp/tendencies"
{
  append_history_record id-generate generate
  printf '%s\n' 'unrecognized line'
  append_history_record id-empty ''
  append_history_record id-fix fix
} >"$tmp/tendencies/suggestions.log"
tendencies=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$tmp/tendencies" \
  "$repo_dir/lmline/lmline" history tendencies) || fail "history tendencies command failed"
[[ $tendencies == $'total=2\nfix=1\ngenerate=1' ]] || fail "unexpected history tendencies: $tendencies"
ok "history tendencies count only nonempty modes"

mkdir "$tmp/history=sample"
{
  append_history_record id-generate-1 generate
  append_history_record id-fix fix
  append_history_record id-generate-2 generate
} >"$tmp/history=sample/suggestions.log"
equals_tendencies=$(
  cd -- "$tmp" &&
    LMLINE_CONFIG_DIR="$tmp/config-equals" LMLINE_HISTORY_DIR='history=sample' \
      "$repo_dir/lmline/lmline" history tendencies </dev/null
) || fail "history tendencies failed for an equals-bearing relative path"
[[ $equals_tendencies == $'total=3\nfix=1\ngenerate=2' ]] ||
  fail "unexpected history tendencies for equals-bearing relative path: $equals_tendencies"
ok "history tendencies reads equals-bearing relative paths with closed stdin"

# A trailing fragment never reaches the candidate= boundary, so its mode
# marker must not be counted as a recorded suggestion.
mkdir "$tmp/tendencies-fragment"
{
  append_history_record id-1 generate
  append_history_record id-2 generate
  printf '%s\n' 'id=frag' 'timestamp=2026-01-03T00:00:00Z' 'mode=fix'
} >"$tmp/tendencies-fragment/suggestions.log"
fragment_tendencies=$(LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$tmp/tendencies-fragment" \
  "$repo_dir/lmline/lmline" history tendencies) ||
  fail "history tendencies failed with a trailing fragment"
[[ $fragment_tendencies == $'total=2\ngenerate=2' ]] ||
  fail "unexpected history tendencies with a trailing fragment: $fragment_tendencies"
ok "history tendencies ignores a mode line in a trailing fragment"

# Six field markers are not enough when the append stopped before its final
# newline: the recorder always terminates candidate= with LF. Both readers
# must reject that record until the terminator is actually written.
mkdir "$tmp/tendencies-unterminated"
{
  append_history_record id-complete generate
  printf 'id=cut\ntimestamp=2026-01-04T00:00:00Z\ncwd=/work\nmode=fix\noriginal=cut\ncandidate=cut'
} >"$tmp/tendencies-unterminated/suggestions.log"
cut_tendencies=$(LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$tmp/tendencies-unterminated" \
  "$repo_dir/lmline/lmline" history tendencies) ||
  fail "history tendencies failed with an unterminated final record"
[[ $cut_tendencies == $'total=1\ngenerate=1' ]] ||
  fail "unterminated final record was counted: $cut_tendencies"
cut_show=$(LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$tmp/tendencies-unterminated" \
  "$repo_dir/lmline/lmline" history show) ||
  fail "history show failed with an unterminated final record"
[[ $cut_show == "$(append_history_record id-complete generate)" ]] ||
  fail "history show displayed an unterminated final record: $cut_show"
printf '\n' >>"$tmp/tendencies-unterminated/suggestions.log"
terminated_tendencies=$(LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$tmp/tendencies-unterminated" \
  "$repo_dir/lmline/lmline" history tendencies) ||
  fail "history tendencies failed after the final newline arrived"
[[ $terminated_tendencies == $'total=2\nfix=1\ngenerate=1' ]] ||
  fail "terminated final record was not counted: $terminated_tendencies"
ok "history readers require the record's terminating newline"

# Exceed common shell stdio buffer sizes; one print call need not be one write.
printf -v padding '%8192s' ''
padding=${padding// /x}
mkdir "$tmp/bin"
cat >"$tmp/bin/dd" <<'DD'
#!/bin/sh
# Hold the lock long enough to exercise contenders, then keep peers waiting
# while the append fd is open.
# One record must be one fixture append: a second call can interleave fields.
# Stage the shell's here-string before releasing peers, then copy it from a
# regular file so a slow pipe cannot leave a partial record under CI load.
payload="$LMLINE_HISTORY_DIR/dd-payload.$$"
command cat >"$payload" || exit 1
printf x >>"$LMLINE_HISTORY_DIR/dd-calls" || exit 1
: >"$LMLINE_HISTORY_DIR/start-peers" || exit 1
[ -z "${LMLINE_TEST_DD_SLEEP-}" ] || sleep "$LMLINE_TEST_DD_SLEEP"
attempt=0
while [ ! -e "$LMLINE_HISTORY_DIR/entered-2" ] || [ ! -e "$LMLINE_HISTORY_DIR/entered-3" ]; do
  attempt=$((attempt + 1))
  [ "$attempt" -lt 800 ] || exit 1
  sleep 0.025
done
# cat is free to split a large file copy across several writes. Replay the
# staged record through the real dd with the recorder's output block size so
# a contender cannot observe several appends for one record under CI load.
"$LMLINE_TEST_DD" if="$payload" "$@"
rc=$?
command rm -f "$payload"
exit $rc
DD
chmod +x "$tmp/bin/dd"
cat >"$tmp/writer" <<'WRITER'
source "$1/lmline/init.$2"
writer=$3 padding=$4 script_dir=$5
await() {
  local attempt
  for ((attempt=0; attempt<800; ++attempt)); do
    [[ ! -e "$LMLINE_HISTORY_DIR/$1" ]] || return 0
    sleep 0.025
  done
  exit 1
}
if [[ $writer == 1 ]]; then
  if [[ $2 == bash ]]; then
    LMLINE_TEST_DD=$(type -P dd)
  else
    LMLINE_TEST_DD=$(command -v dd)
  fi
  export LMLINE_TEST_DD
  PATH="$script_dir/bin:$PATH"
  export PATH
fi
if [[ $2 == bash ]]; then
  record_suggestion=__lmline_record_suggestion
else
  record_suggestion=__lmline_zsh_record_suggestion
fi
if [[ $writer != 1 ]]; then
  await start-peers
  # Writer 1's fake dd waits for the peers while it holds the lock.
  [[ -d "$LMLINE_HISTORY_DIR/.suggestions.lock" ]] || exit 1
  # Signal before recording: writer 1 cannot release the lock until both
  # peers are about to enter the real recorder, so they genuinely contend for
  # the replacement lock instead of being serialized by the fixture.
  : >"$LMLINE_HISTORY_DIR/done-$writer"
  : >"$LMLINE_HISTORY_DIR/entered-$writer"
fi
"$record_suggestion" generate "original $writer-$padding" "candidate $writer-$padding"
if [[ $writer == 1 ]]; then
  : >"$LMLINE_HISTORY_DIR/done-$writer"
fi
WRITER

# Only a proven fixture/setup failure may retry. Once a writer has produced an
# observed record or append artifact, a later good trial must not erase it.
concurrent_failure=
concurrent_diagnostic=
concurrent_retryable=0
check_concurrent_records() {
  local shell=$1 history_dir=$2 out_prefix=$3 config_dir=$4
  local pad2=${5:-$padding} pad3=${6:-$padding} dd_sleep=${7:-0}
  local strip_final_lf=${8:-0}
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  mkdir -m 700 "$history_dir"
  local pids=() pid writer failed=0
  for writer in 1 2 3; do
    case $writer in
      1) writer_padding=$padding ;;
      2) writer_padding=$pad2 ;;
      *) writer_padding=$pad3 ;;
    esac
    LMLINE_CONFIG_DIR="$config_dir" LMLINE_HISTORY_DIR="$history_dir" LMLINE_BIND_KEYS=0 \
      LMLINE_TEST_DD_SLEEP=$dd_sleep "$shell" "${flags[@]}" -c 'source "$@"' _ \
      "$tmp/writer" "$repo_dir" "$shell" "$writer" "$writer_padding" "$tmp" \
      >"$out_prefix-$writer.out" 2>&1 &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || failed=1
  done
  local setup_failure=$failed
  if ((setup_failure)); then
    concurrent_diagnostic=$(cat "$out_prefix"-*.out 2>&1)
    [[ -z $concurrent_diagnostic ]] || printf '%s\n' "$concurrent_diagnostic" >&2
    concurrent_failure="$shell suggestion writers did not finish"
  fi
  # Artifact evidence is terminal even when a writer also exited nonzero. A
  # later clean trial cannot repair a partial record that already reached the
  # real history file.
  if ((strip_final_lf)) && [[ -f $history_dir/suggestions.log ]]; then
    local stripped_bytes
    stripped_bytes=$(wc -c <"$history_dir/suggestions.log")
    dd if="$history_dir/suggestions.log" of="$history_dir/stripped.log" \
      bs=1 count=$((stripped_bytes - 1)) 2>/dev/null ||
      { concurrent_failure="$shell could not strip the final LF"; return 1; }
    mv -f "$history_dir/stripped.log" "$history_dir/suggestions.log"
  fi
  local append_calls
  if [[ -f $history_dir/dd-calls ]]; then
    # BSD wc pads its count; compare numerically, not as text.
    append_calls=$(wc -c <"$history_dir/dd-calls")
    if ((append_calls != 1)); then
      concurrent_failure="$shell suggestion record used more than one append"
      concurrent_diagnostic="dd-calls: $append_calls"
      concurrent_retryable=0
      return 1
    fi
  elif ((setup_failure)); then
    concurrent_retryable=1
    return 1
  else
    concurrent_failure="$shell suggestion append did not start"
    concurrent_diagnostic=
    concurrent_retryable=0
    return 1
  fi
  # Check the six fields in order and exactly one original/candidate pair per writer.
  local diagnostic
  if ! diagnostic=$(awk -v pad1="$padding" -v pad2="$pad2" -v pad3="$pad3" -v shell="$shell" '
    function bad() {
      line = NR
      # Report only known field names and lengths, never values.
      actual = "(unrecognized field)"
      if (match($0, /^(id|timestamp|cwd|mode|original|candidate)=/)) actual = substr($0, 1, RLENGTH)
      copy = $0
      n_id = gsub(/id=/, "", copy)
      copy = $0
      n_ts = gsub(/timestamp=/, "", copy)
      copy = $0
      n_orig = gsub(/original=/, "", copy)
      copy = $0
      n_cand = gsub(/candidate=/, "", copy)
      actual = actual " (" length($0) " bytes; markers id=" n_id " ts=" n_ts " orig=" n_orig " cand=" n_cand ")"
    }
    BEGIN {
      # Both shells shell-quote the space in the padded field.
      sep = "\\ "
      original = "original=original" sep
      candidate = "candidate=candidate" sep
      split("id= timestamp= cwd= mode=generate original= candidate=", fields)
    }
    line { next }
    NR > 18 { bad(); next }
    NR % 6 == 1 { if ($0 !~ /^id=.+$/) bad() }
    NR % 6 == 2 { if ($0 !~ /^timestamp=.+$/) bad() }
    NR % 6 == 3 { if ($0 !~ /^cwd=.+$/) bad() }
    NR % 6 == 4 { if ($0 != "mode=generate") bad() }
    NR % 6 == 5 {
      pair = substr($0, length(original) + 1)
      writer = substr(pair, 1, 1)
      expected_pad = (writer == 1 ? pad1 : (writer == 2 ? pad2 : pad3))
      if ($0 != original pair || pair !~ /^[123]-/ || substr(pair, 3) != expected_pad || seen[pair]++) bad()
    }
    NR % 6 == 0 { if ($0 != candidate pair) bad() }
    END {
      if (!line && NR == 18) exit
      if (!line) {
        line = NR + 1
        actual = "(end of file)"
      }
      expected = (line > 18 ? "(end of file)" : fields[(line - 1) % 6 + 1])
      printf "suggestions.log: %d lines\n", NR
      printf "first offending line %d: expected %s, got %s\n", line, expected, actual
      exit 1
    }
  ' "$history_dir/suggestions.log" 2>&1); then
    local bytes newlines
    bytes=$(wc -c <"$history_dir/suggestions.log")
    newlines=$(wc -l <"$history_dir/suggestions.log")
    diagnostic+=$'\n'"log bytes/newlines: $((bytes))/$((newlines))"
    concurrent_failure="$shell suggestion records interleaved or mismatched"
    concurrent_diagnostic=$diagnostic
    concurrent_retryable=0
    return 1
  fi
  # Every writer field must be physically terminated. A final field without
  # its LF still parses as a sixth line, so the record shapes alone cannot
  # distinguish a torn append from a healthy one.
  local newlines
  newlines=$(wc -l <"$history_dir/suggestions.log")
  if ((newlines != 18)); then
    concurrent_failure="$shell suggestion log has an unterminated final field"
    concurrent_diagnostic="log lines: $newlines"
    concurrent_retryable=0
    return 1
  fi
  if ((setup_failure)); then
    concurrent_retryable=1
    return 1
  fi
  concurrent_retryable=0
  return 0
}

run_concurrent_check() {
  local label=$1 shell=$2 history_prefix=$3 out_prefix=$4 config_prefix=$5
  shift 5
  local attempt=0 history_dir out_path config_dir
  while :; do
    attempt=$((attempt + 1))
    history_dir="$tmp/${history_prefix}-$shell-attempt$attempt"
    if [[ -n $out_prefix ]]; then
      out_path="$tmp/$out_prefix-$shell-attempt$attempt"
    else
      out_path="$tmp/$shell-attempt$attempt"
    fi
    config_dir="$tmp/$config_prefix-$shell-attempt$attempt"
    if check_concurrent_records "$shell" "$history_dir" "$out_path" "$config_dir" "$@"; then
      return 0
    fi
    if (( ! concurrent_retryable )) || (( attempt >= 6 )); then
      [[ -z $concurrent_diagnostic ]] || printf '%s\n' "$concurrent_diagnostic" >&2
      fail "$concurrent_failure"
    fi
    printf 'retry - %s %s attempt %d of 6 failed: %s\n' \
      "$shell" "$label" "$attempt" "$concurrent_failure" >&2
    [[ -z $concurrent_diagnostic ]] || printf '%s\n' "$concurrent_diagnostic" >&2
  done
}

for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s suggestion history (shell unavailable)\n' "$shell"
    continue
  fi
  run_concurrent_check 'suggestion history' "$shell" history '' config
  ok "$shell suggestion history keeps concurrent records intact"
  concurrent_failure=
  concurrent_diagnostic=
  if check_concurrent_records "$shell" "$tmp/no-lf-$shell" "$tmp/no-lf-$shell" \
    "$tmp/no-lf-$shell-config" "$padding" "$padding" 0 1; then
    fail "$shell writer gate accepted a final field without its LF"
  fi
  [[ $concurrent_failure == *unterminated* ]] ||
    fail "$shell writer gate expected an unterminated field, got '$concurrent_failure': $concurrent_diagnostic"
  ok "$shell writer gate rejects a final field without its LF"
done

# A short contender must not vanish behind a large live append just because its
# own record is small. Hold the lock for longer than the old short-writer wait.
for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s mixed-size suggestion append (shell unavailable)\n' "$shell"
    continue
  fi
  run_concurrent_check 'mixed-size append' "$shell" mixed-history mixed mixed-config SHORT SHORT 2
  ok "$shell suggestion history survives a mixed-size slow append"
done

# A live owner can hold the lock much longer than any short-writer attempt
# budget. Waiting for that live owner must keep every contender's record.
for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s long suggestion append (shell unavailable)\n' "$shell"
    continue
  fi
  run_concurrent_check 'long append' "$shell" long-history long long-config SHORT SHORT 8
  ok "$shell suggestion history survives a long live append"
done

# Inject a truncated append through the real classifier. A later clean trial
# must never erase an observed partial record, with or without a child failure.
corrupt_dd_probe() {
  local label=$1 fail_child=$2 prefix=$3 out=$4
  (
    cp "$tmp/bin/dd" "$tmp/bin/dd.probe-orig"
    cp "$tmp/writer" "$tmp/writer.probe-orig"
    trap 'mv -f "$tmp/bin/dd.probe-orig" "$tmp/bin/dd"; mv -f "$tmp/writer.probe-orig" "$tmp/writer"' EXIT
    cat >"$tmp/bin/dd" <<'CORRUPT_DD'
#!/bin/sh
printf x >>"$LMLINE_HISTORY_DIR/dd-calls" || exit 1
: >"$LMLINE_HISTORY_DIR/start-peers" || exit 1
[ -z "${LMLINE_TEST_DD_SLEEP-}" ] || sleep "$LMLINE_TEST_DD_SLEEP"
attempt=0
while [ ! -e "$LMLINE_HISTORY_DIR/done-2" ] || [ ! -e "$LMLINE_HISTORY_DIR/done-3" ]; do
  attempt=$((attempt + 1))
  [ "$attempt" -lt 800 ] || exit 1
  sleep 0.025
done
head -c 4096 | "$LMLINE_TEST_DD" "$@"
exit $?
CORRUPT_DD
    chmod +x "$tmp/bin/dd"
    if [[ -n $fail_child ]]; then
      printf '\nexit 1\n' >>"$tmp/writer"
    fi
    run_concurrent_check "$label" bash "$prefix" '' "$prefix-config"
    exit 1
  ) >"$out" 2>&1 && fail "$label passed the retry policy"
  grep -Fq 'retry -' "$out" && fail "$label was retried after an observed partial record"
  grep -Fq 'not ok -' "$out" || fail "$label did not fail"
  grep -Fq 'suggestions.log:' "$out" || fail "$label skipped the record classifier"
}
corrupt_dd_probe 'truncated append' '' corrupt-append "$tmp/corrupt-append.out"
corrupt_dd_probe 'truncated append with failed child' 1 corrupt-child "$tmp/corrupt-child.out"
ok 'observed partial suggestion records are terminal'

# Zsh must keep shell-quoted newlines and backslashes escaped in the record;
# reinterpreting them would add a stray physical line to the history log.
if command -v zsh >/dev/null; then
  escapes_dir=$tmp/escapes-zsh
  mkdir -m 700 "$escapes_dir"
  original=$'line1\nline2\\tail'
  escaped=$(zsh -f -c 'print -r -- ${(q)1}' _ "$original") ||
    fail "zsh quoting helper failed"
  LMLINE_CONFIG_DIR=$tmp/config-escapes-zsh LMLINE_HISTORY_DIR=$escapes_dir LMLINE_BIND_KEYS=0 \
    zsh -f -e -i -c 'source "$1/lmline/init.zsh"; __lmline_zsh_record_suggestion generate "$2" "$3"' \
    _ "$repo_dir" "$original" candidate-plain >"$tmp/escapes-zsh.out" 2>&1 ||
    { cat "$tmp/escapes-zsh.out" >&2; fail "zsh escaped suggestion writer failed"; }
  mapfile -t escaped_lines <"$escapes_dir/suggestions.log"
  [[ ${#escaped_lines[@]} == 6 ]] ||
    fail "zsh suggestion record has ${#escaped_lines[@]} lines, expected 6"
  [[ ${escaped_lines[4]} == "original=$escaped" ]] ||
    fail "zsh suggestion record lost its escaped newline or backslash"
  [[ ${escaped_lines[5]} == candidate=candidate-plain ]] ||
    fail "zsh suggestion record misplaced the candidate"
  ok "zsh keeps escaped newlines and backslashes in one suggestion record"
fi

# A delayed creator holds the lock after mkdir but before publishing its pid.
mkdir -p "$tmp/delayed-bin"
cat >"$tmp/delayed-bin/mkdir" <<'DELAYED_MKDIR'
#!/usr/bin/env bash
"$LMLINE_TEST_MKDIR" "$@" || exit $?
case $* in
  */.suggestions.lock)
    : >"$LMLINE_HISTORY_DIR/created" || exit 1
    sleep "${LMLINE_TEST_MKDIR_DELAY:-0}"
    exit $?
    ;;
esac
DELAYED_MKDIR
chmod +x "$tmp/delayed-bin/mkdir"
cat >"$tmp/delayed-writer" <<'DELAYED_WRITER'
source "$1/lmline/init.$2"
if [[ $2 == bash ]]; then
  __lmline_record_suggestion generate original-delayed candidate-delayed
else
  __lmline_zsh_record_suggestion generate original-delayed candidate-delayed
fi
DELAYED_WRITER
cat >"$tmp/quick-writer" <<'QUICK_WRITER'
source "$1/lmline/init.$2"
if [[ $2 == bash ]]; then
  __lmline_record_suggestion generate original-successor candidate-successor
else
  __lmline_zsh_record_suggestion generate original-successor candidate-successor
fi
QUICK_WRITER
mkdir -p "$tmp/orphan-bin"
cat >"$tmp/orphan-bin/mkdir" <<'ORPHAN_MKDIR'
#!/usr/bin/env bash
"$LMLINE_TEST_MKDIR" "$@" || exit $?
case $* in
  */.suggestions.lock)
    : >"$LMLINE_HISTORY_DIR/orphan-created" || exit 1
    for ((i = 0; i < 1200; i++)); do
      [[ -e "$LMLINE_HISTORY_DIR/orphan-release" ]] && exit 0
      sleep 0.025
    done
    exit 0
    ;;
esac
ORPHAN_MKDIR
chmod +x "$tmp/orphan-bin/mkdir"
cat >"$tmp/orphan-writer" <<'ORPHAN_WRITER'
source "$1/lmline/init.$2"
orphan_pid=
orphan_cleanup() {
  : >"$LMLINE_HISTORY_DIR/orphan-release"
  if [[ -n ${orphan_pid:-} ]]; then
    kill -KILL "$orphan_pid" 2>/dev/null || true
    wait "$orphan_pid" 2>/dev/null || true
  fi
}
trap orphan_cleanup EXIT
(
  export PATH="$3:$PATH" LMLINE_TEST_MKDIR="$4"
  if [[ $2 == bash ]]; then
    __lmline_record_suggestion generate orphan candidate-orphan
  else
    __lmline_zsh_record_suggestion generate orphan candidate-orphan
  fi
) &
orphan_pid=$!
printf '%s\n' "$orphan_pid" >"$LMLINE_HISTORY_DIR/orphan-pid"
for ((i = 0; i < 400; i++)); do
  [[ -e "$LMLINE_HISTORY_DIR/orphan-created" ]] && break
  sleep 0.025
done
[[ -e "$LMLINE_HISTORY_DIR/orphan-created" ]] || exit 10
orphan_reservation=$(command find "$LMLINE_HISTORY_DIR" -type d \
  -name ".suggestions.lock.claim.$orphan_pid.*" -print | command head -n 1)
[[ -n $orphan_reservation ]] || {
  printf 'history reservation did not identify the live child process %s\n' "$orphan_pid" >&2
  exit 11
}
kill -0 "$orphan_pid" 2>/dev/null || exit 12
kill -KILL "$orphan_pid" 2>/dev/null || exit 13
: >"$LMLINE_HISTORY_DIR/orphan-release"
wait "$orphan_pid" 2>/dev/null || true
orphan_pid=
trap - EXIT
sleep 0.1
if [[ $2 == bash ]]; then
  __lmline_record_suggestion generate parent candidate-parent
else
  __lmline_zsh_record_suggestion generate parent candidate-parent
fi
ORPHAN_WRITER

# Privacy helpers must establish the mode before the append. The fake dd
# checks the log mode at append time, so a record can only appear if the
# tightening happened first.
mkdir -p "$tmp/private-bin"
cat >"$tmp/private-bin/dd" <<'DD'
#!/usr/bin/env bash
mode=$(stat -c %a "$LMLINE_HISTORY_DIR/suggestions.log" 2>/dev/null || stat -f %Lp "$LMLINE_HISTORY_DIR/suggestions.log") || exit 1
[[ $mode == 600 || $mode == 0600 ]] || exit 1
exec "$LMLINE_TEST_DD" "$@"
DD
chmod +x "$tmp/private-bin/dd"
cat >"$tmp/private-writer" <<'PRIVATE_WRITER'
source "$1/lmline/init.$2"
if [[ $2 == bash ]]; then
  __lmline_record_suggestion generate original-private candidate-private
else
  __lmline_zsh_record_suggestion generate original-private candidate-private
fi
PRIVATE_WRITER
# This fake dd runs while the history lock is held; it proves ownership was
# published even under a restrictive umask.
mkdir -p "$tmp/umask-bin"
cat >"$tmp/umask-bin/dd" <<'UMASK_DD'
#!/usr/bin/env bash
pid_file=$LMLINE_HISTORY_DIR/.suggestions.lock/pid
[[ -f $pid_file ]] || exit 1
pid=$(command cat "$pid_file") || exit 1
[[ $pid == [1-9]* ]] || exit 1
printf x >>"$LMLINE_HISTORY_DIR/pid-ok" || exit 1
exec "$LMLINE_TEST_DD" "$@"
UMASK_DD
chmod +x "$tmp/umask-bin/dd"
cat >"$tmp/original-writer" <<'ORIGINAL_WRITER'
source "$1/lmline/init.$2"
if [[ $2 == bash ]]; then
  __LMLINE_CANDIDATES=("candidate-original")
  __LMLINE_CANDIDATE_RISKS=(low)
  __LMLINE_CANDIDATE_REASONS=(-)
  __LMLINE_CANDIDATE_FLAGS=(-)
  __LMLINE_LAST_MODE=rewrite
  __LMLINE_LAST_ORIGINAL="candidate-original"
  __LMLINE_SHOW_CANDIDATE_COUNT=0
  __lmline_apply_candidate 0
  [[ $READLINE_LINE == candidate-original ]] || exit 9
else
  __LMLINE_ZSH_CANDIDATES=("candidate-original")
  __LMLINE_ZSH_RISKS=(low)
  __LMLINE_ZSH_REASONS=(-)
  __LMLINE_ZSH_FLAGS=(-)
  __LMLINE_ZSH_LAST_MODE=rewrite
  __LMLINE_ZSH_LAST_ORIGINAL="candidate-original"
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
  __lmline_zsh_apply_index 1
  [[ $BUFFER == candidate-original ]] || exit 9
fi
ORIGINAL_WRITER

# A transiently unreadable pid must not look like a lost lock to the writer.
mkdir -p "$tmp/empty-pid-bin"
cat >"$tmp/empty-pid-bin/cat" <<'EMPTY_PID_CAT'
#!/bin/sh
case $* in
  */.suggestions.lock/pid) exit 0 ;;
esac
exec "$LMLINE_TEST_CAT" "$@"
EMPTY_PID_CAT
chmod +x "$tmp/empty-pid-bin/cat"
# Hold well past the short attempt budget but inside the live-owner budget, so
# a contender that mistakes a private claim for a short wait loses the record.
# The sleeper is reaped by its own parent, making the claim dead on exit.
cat >"$tmp/expiring-owner" <<'EXPIRING_OWNER'
#!/bin/sh
sleep 15 &
owner=$!
printf '%s\n' "$owner" >"$1/pid"
printf '%s\n' "$owner" >"$1/claim.$owner"
wait "$owner"
EXPIRING_OWNER
chmod +x "$tmp/expiring-owner"

private_mode() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

private_record() {
  local shell=$1 history_dir=$2 record_suggestions=${3-1}
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-private-$shell" LMLINE_HISTORY_DIR="$history_dir" LMLINE_BIND_KEYS=0 \
    LMLINE_RECORD_SUGGESTIONS="$record_suggestions" \
    "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/private-$shell.out" 2>&1 || {
      cat "$tmp/private-$shell.out" >&2
      fail "$shell private suggestion writer failed"
    }
}

original_apply_record() {
  local shell=$1 history_dir=$2
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-original-$shell" LMLINE_HISTORY_DIR="$history_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/original-writer" "$repo_dir" "$shell" \
    >"$tmp/original-$shell.out" 2>&1 || {
      cat "$tmp/original-$shell.out" >&2
      fail "$shell kept-original rewrite writer failed"
    }
}

for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s private suggestion history (shell unavailable)\n' "$shell"
    continue
  fi

  history_dir="$tmp/private-log-$shell"
  mkdir -m 700 "$history_dir"
  : >"$history_dir/suggestions.log"
  chmod 666 "$history_dir/suggestions.log"
  private_record "$shell" "$history_dir"
  grep -q '^candidate=candidate-private$' "$history_dir/suggestions.log" ||
    fail "$shell did not record after tightening a loose log"
  [[ $(private_mode "$history_dir/suggestions.log") == 600 ]] ||
    fail "$shell left the suggestion log world-writable"
  ok "$shell tightens a loose suggestion log before recording"

  # Keeping the original in rewrite mode still accepts a candidate, so both
  # frontends must record it. Bash used to return early without recording.
  original_dir="$tmp/original-log-$shell"
  mkdir -m 700 "$original_dir"
  original_apply_record "$shell" "$original_dir"
  original_log="$original_dir/suggestions.log"
  grep -q '^candidate=candidate-original$' "$original_log" ||
    fail "$shell did not record a kept-original rewrite"
  grep -q '^mode=rewrite$' "$original_log" ||
    fail "$shell recorded a kept-original rewrite with the wrong mode"
  [[ $(grep -c '^id=' "$original_log") == 1 ]] ||
    fail "$shell recorded a duplicate or missing kept-original rewrite"
  ok "$shell records a kept-original rewrite"

  # A legitimate relative directory beginning with a dash must not be parsed
  # as an option by the directory utilities in either shell.
  dash_dir="-history-$shell"
  (cd "$tmp" && private_record "$shell" "$dash_dir") || {
    cat "$tmp/private-$shell.out" >&2
    fail "$shell private writer failed in dash-leading history directory"
  }
  grep -q '^candidate=candidate-private$' "$tmp/$dash_dir/suggestions.log" ||
    fail "$shell did not record in a dash-leading history directory"
  [[ $(private_mode "$tmp/$dash_dir") == 700 ]] ||
    fail "$shell left a dash-leading history directory non-private"
  ok "$shell records in a dash-leading relative history directory"

  # history show must read only the suggestion log, even when the history
  # directory is relative and begins with a dash.
  sibling_marker="sibling-marker-$shell"
  printf '%s\n' "$sibling_marker" >"$tmp/$dash_dir/unrelated.log"
  run_engine_at() {
    (cd "$tmp" && LMLINE_CONFIG_DIR="$tmp/config-private-$shell" \
      LMLINE_HISTORY_DIR="$1" "$repo_dir/lmline/lmline" history show)
  }
  if ! run_engine_at "$dash_dir" >"$tmp/show-$shell.out" 2>"$tmp/show-$shell.err"; then
    cat "$tmp/show-$shell.err" >&2
    fail "$shell history show failed in a dash-leading history directory"
  fi
  grep -q '^candidate=candidate-private$' "$tmp/show-$shell.out" ||
    fail "$shell history show omitted the recorded candidate"
  ! grep -q "$sibling_marker" "$tmp/show-$shell.out" ||
    fail "$shell history show printed an unrelated sibling file"
  [[ ! -s "$tmp/show-$shell.err" ]] || {
    cat "$tmp/show-$shell.err" >&2
    fail "$shell history show wrote to stderr"
  }
  ok "$shell history show reads only the log in a dash-leading relative history directory"

  # A linked ancestor is allowed (macOS /tmp relies on this); only the final
  # component must be a real private directory.
  ancestor_real="$tmp/private-ancestor-$shell"
  ancestor_link="$tmp/private-ancestor-link-$shell"
  mkdir -m 700 "$ancestor_real"
  ln -s "$ancestor_real" "$ancestor_link"
  private_record "$shell" "$ancestor_link/history"
  grep -q '^candidate=candidate-private$' "$ancestor_real/history/suggestions.log" ||
    fail "$shell did not record through a linked ancestor"
  [[ $(private_mode "$ancestor_real/history") == 700 ]] ||
    fail "$shell left a directory under a linked ancestor non-private"
  ok "$shell records through a linked ancestor with a private final directory"

  history_dir="$tmp/private-symlink-$shell"
  mkdir -m 700 "$history_dir"
  canary="$tmp/private-canary-$shell"
  printf 'canary-only\n' >"$canary"
  ln -s "$canary" "$history_dir/suggestions.log"
  private_record "$shell" "$history_dir"
  [[ -L "$history_dir/suggestions.log" ]] || fail "$shell replaced a suggestion log symlink"
  [[ $(readlink "$history_dir/suggestions.log") == "$canary" ]] ||
    fail "$shell changed a suggestion log symlink target"
  grep -q '^canary-only$' "$canary" || fail "$shell truncated a symlink target"
  ! grep -q '^id=' "$canary" || fail "$shell wrote a record through a symlink"
  ok "$shell refuses to record through a suggestion log symlink"

  history_dir="$tmp/private-history-symlink-$shell"
  target="$tmp/private-history-target-$shell"
  mkdir -m 700 "$target"
  ln -s "$target" "$history_dir"
  private_record "$shell" "$history_dir"
  [[ -L "$history_dir" ]] || fail "$shell replaced a history directory symlink"
  [[ $(readlink "$history_dir") == "$target" ]] || fail "$shell changed a history directory symlink target"
  [[ ! -e "$target/suggestions.log" ]] || fail "$shell wrote a record into a symlinked history directory"
  ! grep -q '^id=' "$target/suggestions.log" 2>/dev/null || fail "$shell wrote a record through a history directory symlink"
  ok "$shell refuses to record into a symlinked history directory"

  # A trailing slash resolves a symlink before [[ -L ]] can see it, so the
  # normalized path must be refused exactly like the plain one.
  target_mode=$(private_mode "$target") || fail "cannot read symlink target mode"
  for slashes in / ///; do
    private_record "$shell" "$history_dir$slashes"
    [[ -L "$history_dir" ]] || fail "$shell replaced a history directory symlink with trailing slashes"
    [[ $(readlink "$history_dir") == "$target" ]] || fail "$shell changed a history directory symlink target with trailing slashes"
    [[ ! -e "$target/suggestions.log" ]] || fail "$shell wrote a record into a symlinked history directory with trailing slashes"
    ! grep -q '^id=' "$target/suggestions.log" 2>/dev/null || fail "$shell wrote a record through a history directory symlink with trailing slashes"
    [[ $(private_mode "$target") == "$target_mode" ]] || fail "$shell changed a symlink target's mode with trailing slashes"
  done
  ok "$shell refuses to record into a symlinked history directory with trailing slashes"

  # A dot component after the symlink resolves it before [[ -L ]] can see it;
  # every such spelling must be refused without touching the target.
  target_mode=$(private_mode "$target") || fail "cannot read symlink target mode"
  for dot_form in "$history_dir/." "$history_dir/./" "$history_dir/../${target##*/}"; do
    private_record "$shell" "$dot_form"
    [[ -L "$history_dir" ]] || fail "$shell replaced a history directory symlink with a dot component"
    [[ $(readlink "$history_dir") == "$target" ]] || fail "$shell changed a history directory symlink target with a dot component"
    [[ ! -e "$target/suggestions.log" ]] || fail "$shell wrote a record into a symlinked history directory with a dot component"
    ! grep -q '^id=' "$target/suggestions.log" 2>/dev/null || fail "$shell wrote a record through a history directory symlink with a dot component"
    [[ $(private_mode "$target") == "$target_mode" ]] || fail "$shell changed a symlink target's mode with a dot component"
  done
  ok "$shell refuses to record into a symlinked history directory via dot components"

  parent="$tmp/private-blocked-$shell"
  mkdir -m 700 "$parent"
  mkdir -m 500 "$parent/no-write"
  # A privileged runner can still create the directory; do not claim a check
  # the fixture cannot make.
  if mkdir "$parent/no-write/probe" 2>/dev/null; then
    rmdir "$parent/no-write/probe"
    printf 'skip - %s unwritable parent (parent is writable here)\n' "$shell"
    continue
  fi
  history_dir="$parent/no-write/history"
  private_record "$shell" "$history_dir"
  [[ ! -e "$history_dir/suggestions.log" ]] || fail "$shell recorded into an unwritable parent"
  ok "$shell writes no record when the history directory cannot be established"
done

# Only the seven newest records are displayed. Verify the window starts and
# ends on record boundaries and omits older records and trailing fragments.
show_records_dir="$tmp/history-show-records"
mkdir -m 700 "$show_records_dir"
show_log="$show_records_dir/suggestions.log"
: >"$show_log"
chmod 600 "$show_log"
for entry in {1..10}; do
  printf 'id=id-%04d\ntimestamp=2026-01-%02dT00:00:00Z\ncwd=/work/%d\nmode=generate\noriginal=original-%d\ncandidate=candidate-%04d\n' \
    "$entry" "$entry" "$entry" "$entry" "$entry" >>"$show_log"
done
# An incomplete record must not shift the seven-entry window or appear in it.
printf 'id=id-0011\ntimestamp=2026-01-11T00:00:00Z\n' >>"$show_log"
show_records=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$show_records_dir" \
  "$repo_dir/lmline/lmline" history show) || fail "history show failed with ten records"
[[ $(head -n 1 <<<"$show_records") == 'id=id-0004' ]] ||
  fail "history show started inside a record: $(head -n 1 <<<"$show_records")"
[[ $(tail -n 1 <<<"$show_records") == 'candidate=candidate-0010' ]] ||
  fail "history show ended inside a record"
grep -Fxq 'candidate=candidate-0010' <<<"$show_records" ||
  fail "history show omitted the newest candidate"
if grep -Fxq 'id=id-0003' <<<"$show_records"; then
  fail "history show included the first omitted record"
fi
if grep -Fxq 'id=id-0011' <<<"$show_records"; then
  fail "history show included the truncated record"
fi
if grep -Fxq 'timestamp=2026-01-11T00:00:00Z' <<<"$show_records"; then
  fail "history show included the truncated record's timestamp"
fi
ok "history show prints seven whole records from a ten-entry log with a truncated tail"

# An append that lands after a reader's first byte read must not be authorized
# by the earlier terminating LF: both readers must judge termination from the
# same bytes they parse. The shim wraps the real tail/cat and appends once.
reader_race=$tmp/history-reader-race
mkdir -p "$reader_race/log" "$reader_race/bin"
chmod 700 "$reader_race/log" "$reader_race/bin"
complete_record='id=id-0001
timestamp=2026-01-01T00:00:00Z
cwd=/work
mode=generate
original=original-0001
candidate=candidate-0001
'
fragment='id=id-0002
timestamp=2026-01-02T00:00:00Z
cwd=/work
mode=fix
original=original-0002
candidate=candidate-0002'
make_reader_shim() {
  local tool=$1 real_tool=$2 payload=$3 script=$4
  cat >"$script" <<EOF
#!/bin/sh
"$real_tool" "\$@"
for arg in "\$@"; do
  case \$arg in
    */suggestions.log)
      marker=\${arg%/*}/race-appended
      if [ ! -e "\$marker" ]; then
        : >"\$marker"
        printf '%s' '$payload' >>"\$arg"
      fi
      ;;
  esac
done
EOF
  chmod +x "$script"
}
for tool in tail cat; do
  make_reader_shim "$tool" "$(command -v "$tool")" "$fragment" "$reader_race/bin/$tool"
done
printf '%s' "$complete_record" >"$reader_race/log/suggestions.log"
race_show=$(PATH="$reader_race/bin:$PATH" LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$reader_race/log" "$repo_dir/lmline/lmline" history show) \
  || fail "history show failed during an ordered append"
[[ $(grep -c '^id=' <<<"$race_show") == 1 ]] ||
  fail "history show accepted a fragment appended after its first read"
grep -Fxq 'id=id-0001' <<<"$race_show" ||
  fail "history show lost the complete record during an ordered append"
rm -f "$reader_race/log/race-appended"
printf '%s' "$complete_record" >"$reader_race/log/suggestions.log"
race_tendencies=$(PATH="$reader_race/bin:$PATH" LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$reader_race/log" "$repo_dir/lmline/lmline" history tendencies) \
  || fail "history tendencies failed during an ordered append"
[[ ${race_tendencies%%$'\n'*} == total=1 ]] ||
  fail "history tendencies counted a fragment appended after its first read"
ok "history readers reject a fragment appended during the read"

# The same ordering with complete appended records must include both records.
rm -f "$reader_race/log/race-appended"
printf '%s' "$complete_record" >"$reader_race/log/suggestions.log"
full_append='id=id-0002
timestamp=2026-01-02T00:00:00Z
cwd=/work
mode=fix
original=original-0002
candidate=candidate-0002
'
for tool in tail cat; do
  make_reader_shim "$tool" "$(command -v "$tool")" "$fragment" "$reader_race/bin/$tool"
done
printf '%s%s' "$complete_record" "$full_append" >"$reader_race/log/suggestions.log"
control_show=$(PATH="$reader_race/bin:$PATH" LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$reader_race/log" "$repo_dir/lmline/lmline" history show) \
  || fail "history show failed with a complete ordered append"
[[ $(grep -c '^id=' <<<"$control_show") == 2 ]] ||
  fail "history show rejected a complete record appended during the read"
rm -f "$reader_race/log/race-appended"
printf '%s%s' "$complete_record" "$full_append" >"$reader_race/log/suggestions.log"
control_tendencies=$(PATH="$reader_race/bin:$PATH" LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$reader_race/log" "$repo_dir/lmline/lmline" history tendencies) \
  || fail "history tendencies failed with a complete ordered append"
[[ ${control_tendencies%%$'\n'*} == total=2 ]] ||
  fail "history tendencies rejected a complete record appended during the read"
ok "history readers accept a complete record appended during the read"

# A log larger than the initial suffix must widen the scan until it holds the
# seven newest whole records, without exposing the older ones.
large_show_dir="$tmp/history-show-large"
mkdir -m 700 "$large_show_dir"
large_show_log="$large_show_dir/suggestions.log"
: >"$large_show_log"
chmod 600 "$large_show_log"
for entry in {1..200}; do
  printf 'id=id-%04d\ntimestamp=2026-01-01T00:00:00Z\ncwd=/work\nmode=generate\noriginal=original-%d\ncandidate=candidate-%04d\n' \
    "$entry" "$entry" "$entry" >>"$large_show_log"
done
# The final fragment is deliberately larger than the first window, so seven
# whole records cannot fit in 8,192 bytes and the reader must widen once.
{
  printf 'id=id-0201\nmode=fix'
  printf 'X%.0s' {1..9010}
  printf '\n'
} >>"$large_show_log"
large_tail_dir=$tmp/history-show-tail
mkdir -p "$large_tail_dir/bin"
real_tail=$(command -v tail)
cat >"$large_tail_dir/bin/tail" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$large_tail_dir/calls"
"$real_tail" "\$@"
EOF
chmod +x "$large_tail_dir/bin/tail"
large_show=$(PATH="$large_tail_dir/bin:$PATH" LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$large_show_dir" "$repo_dir/lmline/lmline" history show) \
  || fail "history show failed with 200 records"
grep -Fxq -- '-c 32768 suggestions' <(sed "s|$large_show_dir/suggestions.log|suggestions|" "$large_tail_dir/calls") \
  || fail "history show did not widen its suffix window"
[[ $(grep -c '^id=' <<<"$large_show") == 7 ]] ||
  fail "history show returned the wrong number of records from a large log"
[[ $(head -n 1 <<<"$large_show") == 'id=id-0194' ]] ||
  fail "history show started at the wrong record in a large log"
[[ $(tail -n 1 <<<"$large_show") == 'candidate=candidate-0200' ]] ||
  fail "history show ended at the wrong record in a large log"
if grep -Fxq 'id=id-0193' <<<"$large_show" || grep -Fxq 'id=id-0201' <<<"$large_show"; then
  fail "history show exposed a record outside its seven-entry window"
fi
ok "history show widens its suffix scan to the seven newest records"

# Opt-out must be exact: only 0 stops recording. Empty or other non-0 values
# must keep today's behavior.
for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s suggestion history opt-out (shell unavailable)\n' "$shell"
    continue
  fi

  history_dir="$tmp/opt-out-$shell"
  mkdir -m 700 "$history_dir"
  private_record "$shell" "$history_dir" 0
  [[ ! -e "$history_dir/suggestions.log" ]] ||
    fail "$shell recorded a suggestion with LMLINE_RECORD_SUGGESTIONS=0"
  ok "$shell skips suggestion history when recording is disabled"

  for value in '' false 00; do
    history_dir="$tmp/keep-recording-$shell-${value:-empty}"
    mkdir -m 700 "$history_dir"
    private_record "$shell" "$history_dir" "$value"
    grep -q '^candidate=candidate-private$' "$history_dir/suggestions.log" ||
      fail "$shell stopped recording for LMLINE_RECORD_SUGGESTIONS='$value'"
  done
  ok "$shell keeps recording unless the opt-out is exactly 0"
done

# No history reader may follow a symlinked log: the writer refuses to create
# one, so its target can only be an unrelated file.
symlink_dir="$tmp/history-show-symlink"
mkdir -m 700 "$symlink_dir"
symlink_target="$tmp/history-show-symlink-target"
symlink_marker="unrelated-symlink-target"
printf '%s\n' "$symlink_marker" 'mode=generate' >"$symlink_target"
ln -s "$symlink_target" "$symlink_dir/suggestions.log"
show_out=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$symlink_dir" \
  "$repo_dir/lmline/lmline" history show 2>"$tmp/show-symlink.err") ||
  fail "history show failed with a symlinked suggestion log"
[[ -z "$show_out" ]] || fail "history show followed a symlinked suggestion log"
[[ ! -s "$tmp/show-symlink.err" ]] || {
  cat "$tmp/show-symlink.err" >&2
  fail "history show wrote to stderr with a symlinked log"
}
ok "history show ignores a symlinked suggestion log"
tendencies_out=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$symlink_dir" \
  "$repo_dir/lmline/lmline" history tendencies 2>"$tmp/tendencies-symlink.err") ||
  fail "history tendencies failed with a symlinked suggestion log"
[[ -z "$tendencies_out" ]] || fail "history tendencies followed a symlinked suggestion log"
[[ ! -s "$tmp/tendencies-symlink.err" ]] || {
  cat "$tmp/tendencies-symlink.err" >&2
  fail "history tendencies wrote to stderr with a symlinked log"
}
ok "history tendencies ignores a symlinked suggestion log"

# A symlink at the final history-directory component is not a valid record
# destination; an allowed linked ancestor must still be readable.
reader_real="$tmp/history-reader-real"
reader_link="$tmp/history-reader-link"
mkdir -m 700 "$reader_real"
printf '%s\n' 'final-dir-marker' >"$reader_real/suggestions.log"
ln -s "$reader_real" "$reader_link"
for dir in "$reader_link" "$reader_link/" "$reader_link/." "$reader_link/./" "$reader_link/../history-reader-real"; do
  for command in show tendencies; do
    reader_out=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$dir" \
      "$repo_dir/lmline/lmline" history "$command" 2>"$tmp/reader-link.err") ||
      fail "history $command failed with a symlinked history directory"
    [[ -z "$reader_out" ]] ||
      fail "history $command followed a symlinked history directory"
  done
done
ok "history readers refuse a symlinked final history directory"

reader_ancestor="$tmp/history-reader-ancestor"
reader_ancestor_link="$tmp/history-reader-ancestor-link"
reader_history="$reader_ancestor/history"
mkdir -m 700 "$reader_ancestor" "$reader_history"
printf '%s\n' 'id=id-linked' 'timestamp=2026-01-01T00:00:00Z' \
  'cwd=/work/linked' 'mode=generate' 'original=original-linked' \
  'candidate=candidate-linked' >"$reader_history/suggestions.log"
ln -s "$reader_ancestor" "$reader_ancestor_link"
reader_show=$(LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$reader_ancestor_link/history" \
  "$repo_dir/lmline/lmline" history show 2>"$tmp/reader-ancestor.err") ||
  fail "history show failed with a linked ancestor"
grep -q '^mode=generate$' <<<"$reader_show" ||
  fail "history show ignored a real directory under a linked ancestor"
reader_tendencies=$(LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$reader_ancestor_link/history" \
  "$repo_dir/lmline/lmline" history tendencies 2>"$tmp/reader-ancestor.err") ||
  fail "history tendencies failed with a linked ancestor"
grep -q '^generate=1$' <<<"$reader_tendencies" ||
  fail "history tendencies ignored a real directory under a linked ancestor"
ok "history readers allow a linked ancestor"

# A live owner that writes its pid late must keep the lock it already holds.
cat >"$tmp/late-owner" <<'LATE_OWNER'
lock_dir=$1 owner=$2
sleep 0.6
printf '%s\n' "$owner" >"$lock_dir/pid" 2>/dev/null || exit 1
sleep 0.2
[[ -d "$lock_dir" ]] || exit 1
rm -f "$lock_dir/pid"
rmdir "$lock_dir"
LATE_OWNER
chmod +x "$tmp/late-owner"

# A dead owner must not block later records; a live owner's lock is kept.
cat >"$tmp/self-writer" <<'SELF_WRITER'
source "$1/lmline/init.$2"
lock_dir=$LMLINE_HISTORY_DIR/.suggestions.lock
command mkdir "$lock_dir" 2>/dev/null || exit 1
printf '%s\n' "$$" >"$lock_dir/pid" 2>/dev/null || exit 1
if [[ $2 == bash ]]; then
  __lmline_record_suggestion generate original-self candidate-self
else
  __lmline_zsh_record_suggestion generate original-self candidate-self
fi
SELF_WRITER
for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s stale suggestion lock (shell unavailable)\n' "$shell"
    continue
  fi
  stale_flags=(-f -e -i)
  [[ $shell != bash ]] || stale_flags=(--norc -e -i)
  stale_dir="$tmp/stale-lock-$shell"
  mkdir -m 700 "$stale_dir"
  sleep 0.01 &
  stale_dead=$!
  wait "$stale_dead" || true
  kill -0 "$stale_dead" 2>/dev/null && fail "$shell dead-pid fixture is still alive"
  mkdir "$stale_dir/.suggestions.lock"
  printf '%s\n' "$stale_dead" >"$stale_dir/.suggestions.lock/pid"
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-stale-$shell" LMLINE_HISTORY_DIR="$stale_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/stale-$shell.out" 2>"$tmp/stale-$shell.err" || {
    cat "$tmp/stale-$shell.err" >&2
    fail "$shell stale-lock writer failed"
  }
  # Interactive bash prints job-control noise without a tty; only lock noise is a defect.
  if grep -q 'suggestions\.lock\|\.stale\|/pid' "$tmp/stale-$shell.err" 2>/dev/null; then
    cat "$tmp/stale-$shell.err" >&2
    fail "$shell stale-lock writer wrote lock noise to stderr"
  fi
  grep -q '^candidate=candidate-private$' "$stale_dir/suggestions.log" ||
    fail "$shell did not record through a dead-owner lock"
  [[ ! -e "$stale_dir/.suggestions.lock" ]] ||
    fail "$shell left a reclaimed suggestion lock behind"
  ok "$shell reclaims a dead-owner suggestion lock"

  # A lock left by the current shell is stale and must be reclaimed.
  self_dir="$tmp/self-lock-$shell"
  mkdir -m 700 "$self_dir"
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-self-$shell" LMLINE_HISTORY_DIR="$self_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/self-writer" "$repo_dir" "$shell" \
    >"$tmp/self-$shell.out" 2>"$tmp/self-$shell.err" || {
    cat "$tmp/self-$shell.err" >&2
    fail "$shell self-lock writer failed"
  }
  if grep -q 'suggestions\.lock\|\.stale\|/pid' "$tmp/self-$shell.err" 2>/dev/null; then
    cat "$tmp/self-$shell.err" >&2
    fail "$shell self-lock writer wrote lock noise to stderr"
  fi
  grep -q '^candidate=candidate-self$' "$self_dir/suggestions.log" ||
    fail "$shell did not record through a self-pid lock"
  [[ ! -e "$self_dir/.suggestions.lock" ]] ||
    fail "$shell left a reclaimed self-pid lock behind"
  ok "$shell reclaims a self-pid suggestion lock"

  # A killed reclamation may leave a renamed lock; it must not block records.
  leftover_dir="$tmp/stale-leftover-$shell"
  mkdir -m 700 "$leftover_dir"
  sleep 0.01 &
  leftover_dead=$!
  wait "$leftover_dead" || true
  kill -0 "$leftover_dead" 2>/dev/null && fail "$shell dead-pid fixture is still alive"
  mkdir "$leftover_dir/.suggestions.lock.stale.$leftover_dead"
  printf '%s\n' "$leftover_dead" >"$leftover_dir/.suggestions.lock.stale.$leftover_dead/pid"
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-leftover-$shell" LMLINE_HISTORY_DIR="$leftover_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/leftover-$shell.out" 2>"$tmp/leftover-$shell.err" || {
    cat "$tmp/leftover-$shell.err" >&2
    fail "$shell stale-leftover writer failed"
  }
  if grep -q 'suggestions\.lock\|\.stale\|/pid' "$tmp/leftover-$shell.err" 2>/dev/null; then
    cat "$tmp/leftover-$shell.err" >&2
    fail "$shell stale-leftover writer wrote lock noise to stderr"
  fi
  grep -q '^candidate=candidate-private$' "$leftover_dir/suggestions.log" ||
    fail "$shell did not record with a stale-directory leftover present"
  [[ ! -e "$leftover_dir/.suggestions.lock" ]] ||
    fail "$shell left the active suggestion lock behind"
  for stale_path in "$leftover_dir"/.suggestions.lock.stale.*; do
    [[ ! -e "$stale_path" ]] ||
      fail "$shell left a stale-directory leftover behind"
  done
  ok "$shell cleans a stale-directory leftover"

  # A lock whose owner publishes its pid after the grace window is still live.
  late_dir="$tmp/late-lock-$shell"
  mkdir -m 700 "$late_dir"
  mkdir "$late_dir/.suggestions.lock"
  sleep 2 &
  late_owner=$!
  bash "$tmp/late-owner" "$late_dir/.suggestions.lock" "$late_owner" &
  late_helper=$!
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-late-$shell" LMLINE_HISTORY_DIR="$late_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/late-$shell.out" 2>"$tmp/late-$shell.err" &
  late_writer=$!
  wait "$late_helper" || fail "$shell late-pid owner lost its lock"
  wait "$late_writer" || fail "$shell late-pid writer failed"
  wait "$late_owner" 2>/dev/null || true
  grep -q '^candidate=candidate-private$' "$late_dir/suggestions.log" ||
    fail "$shell did not record after a late-pid lock"
  ok "$shell keeps a late-pid suggestion lock"

  # A reclamation that removes this process's claim before the append must
  # retry the claim, not report success with no record at all.
  lost_claim_dir=$tmp/lost-claim-$shell
  mkdir -m 700 "$lost_claim_dir"
  rm -f "$tmp/wc-shim-stripped-$shell"
  real_wc=$(command -v wc)
  mkdir -p "$tmp/wc-shim-$shell"
  cat >"$tmp/wc-shim-$shell/wc" <<EOF
#!/bin/sh
if [ "\$1" = -c ] && [ \$# -eq 1 ] && [ ! -e "$tmp/wc-shim-stripped-$shell" ]; then
  : >"$tmp/wc-shim-stripped-$shell"
  rm -f "$lost_claim_dir"/.suggestions.lock/claim.* 2>/dev/null
fi
exec "$real_wc" "\$@"
EOF
  chmod +x "$tmp/wc-shim-$shell/wc"
  lost_recorder=__lmline_record_suggestion
  [[ $shell != zsh ]] || lost_recorder=__lmline_zsh_record_suggestion
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/wc-shim-$shell:$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-lost-$shell" LMLINE_HISTORY_DIR="$lost_claim_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$1"; "$2" generate original LOSTCLAIM' _ \
    "$repo_dir/lmline/init.$shell" "$lost_recorder" >"$tmp/lost-claim-$shell.out" 2>&1 || {
    cat "$tmp/lost-claim-$shell.out" >&2
    fail "$shell recorder failed after its claim was displaced"
  }
  grep -q '^candidate=LOSTCLAIM$' "$lost_claim_dir/suggestions.log" ||
    fail "$shell recorder lost its record after the claim was displaced"
  ok "$shell retries a displaced append instead of reporting silent success"

  # A restrictive umask must leave the lock directory writable by its owner.
  umask_dir="$tmp/umask-lock-$shell"
  mkdir -m 700 "$umask_dir"
  real_dd=$(type -P dd)
  (
    umask 0222
    LMLINE_TEST_DD=$real_dd PATH="$tmp/umask-bin:$PATH" \
      LMLINE_CONFIG_DIR="$tmp/config-umask-$shell" LMLINE_HISTORY_DIR="$umask_dir" LMLINE_BIND_KEYS=0 \
      "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
      >"$tmp/umask-$shell.out" 2>"$tmp/umask-$shell.err"
  ) || fail "$shell umask lock writer failed"
  if grep -q 'suggestions\.lock\|\.stale\|/pid\|permission denied' "$tmp/umask-$shell.err" 2>/dev/null; then
    cat "$tmp/umask-$shell.err" >&2
    fail "$shell umask lock writer wrote lock noise to stderr"
  fi
  [[ -s "$umask_dir/pid-ok" ]] ||
    fail "$shell did not publish the lock pid under a restrictive umask"
  grep -q '^candidate=candidate-private$' "$umask_dir/suggestions.log" ||
    fail "$shell did not record under a restrictive umask"
  [[ ! -e "$umask_dir/.suggestions.lock" ]] ||
    fail "$shell left a lock under a restrictive umask"
  ok "$shell records under a restrictive umask"

  # An empty pid read after acquiring the lock must not discard the record.
  claim_dir=$tmp/claim-$shell
  mkdir -m 700 "$claim_dir"
  LMLINE_TEST_CAT=$(type -P cat) LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/empty-pid-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-claim-$shell" LMLINE_HISTORY_DIR="$claim_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/claim-$shell.out" 2>"$tmp/claim-$shell.err" || fail "$shell claim writer failed"
  grep -q '^candidate=candidate-private$' "$claim_dir/suggestions.log" ||
    fail "$shell dropped a record when the pid read empty"
  [[ ! -e "$claim_dir/.suggestions.lock" ]] ||
    fail "$shell left a lock after an empty pid read"
  ok "$shell keeps a record when the lock pid reads empty"

  # If mkdir has succeeded but its caller is delayed before publishing the
  # claim, a contender must allow that owner to finish setup instead of
  # reclaiming the same pathname and silently dropping the first record.
  claim_race_dir="$tmp/claim-race-$shell"
  mkdir -m 700 "$claim_race_dir"
  LMLINE_TEST_MKDIR_DELAY=4.5 LMLINE_TEST_MKDIR=$(type -P mkdir) \
    PATH="$tmp/delayed-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-claim-race-$shell" \
    LMLINE_HISTORY_DIR="$claim_race_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ \
    "$tmp/delayed-writer" "$repo_dir" "$shell" \
    >"$tmp/claim-race-owner-$shell.out" 2>"$tmp/claim-race-owner-$shell.err" &
  claim_race_owner=$!
  for ((i = 0; i < 200; i++)); do
    [[ -e "$claim_race_dir/created" ]] && break
    sleep 0.025
  done
  [[ -e "$claim_race_dir/created" ]] || fail "$shell delayed claimant never created the lock"
  claim_reservations=("$claim_race_dir"/.suggestions.lock.claim.*)
  ((${#claim_reservations[@]} == 1)) ||
    fail "$shell delayed creator did not publish exactly one setup reservation"
  [[ -d ${claim_reservations[0]} ]] || fail "$shell setup reservation is not a directory"
  claim_reservation_mode=$(private_mode "${claim_reservations[0]}")
  [[ $claim_reservation_mode == 700 || $claim_reservation_mode == 0700 ]] ||
    fail "$shell setup reservation is not private: $claim_reservation_mode"
  LMLINE_CONFIG_DIR="$tmp/config-claim-race-successor-$shell" \
    LMLINE_HISTORY_DIR="$claim_race_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ \
    "$tmp/quick-writer" "$repo_dir" "$shell" \
    >"$tmp/claim-race-successor-$shell.out" 2>"$tmp/claim-race-successor-$shell.err" ||
    fail "$shell contender failed while the lock creator was delayed"
  wait "$claim_race_owner" || fail "$shell delayed lock creator failed"
  grep -q '^candidate=candidate-delayed$' "$claim_race_dir/suggestions.log" ||
    fail "$shell dropped the delayed creator's record"
  grep -q '^candidate=candidate-successor$' "$claim_race_dir/suggestions.log" ||
    fail "$shell dropped the successor's record"
  claim_race_lines=$(wc -l <"$claim_race_dir/suggestions.log")
  ((claim_race_lines == 12)) || fail "$shell delayed lock race did not leave two complete records"
  [[ ! -e "$claim_race_dir/.suggestions.lock" ]] ||
    fail "$shell delayed lock race left the lock behind"
  for claim_reservation in "$claim_race_dir"/.suggestions.lock.claim.*; do
    [[ ! -e $claim_reservation ]] || fail "$shell delayed lock race left a setup reservation"
  done
  ok "$shell preserves both records when lock claim publication is delayed"

  orphan_dir="$tmp/orphan-lock-$shell"
  mkdir -m 700 "$orphan_dir"
  LMLINE_CONFIG_DIR="$tmp/config-orphan-$shell" LMLINE_HISTORY_DIR="$orphan_dir" \
    LMLINE_BIND_KEYS=0 "$shell" "${stale_flags[@]}" -c 'source "$@"' _ \
    "$tmp/orphan-writer" "$repo_dir" "$shell" "$tmp/orphan-bin" "$(type -P mkdir)" \
    >"$tmp/orphan-$shell.out" 2>"$tmp/orphan-$shell.err" || {
    cat "$tmp/orphan-$shell.err" >&2
    fail "$shell failed to recover a killed subshell writer's reservation"
  }
  grep -q '^candidate=candidate-parent$' "$orphan_dir/suggestions.log" ||
    fail "$shell did not append after reclaiming an orphaned subshell lock"
  if grep -q '^candidate=candidate-orphan$' "$orphan_dir/suggestions.log"; then
    fail "$shell orphan writer appended after being killed"
  fi
  [[ ! -e "$orphan_dir/.suggestions.lock" ]] ||
    fail "$shell left an orphaned subshell lock behind"
  for orphan_reservation in "$orphan_dir"/.suggestions.lock.claim.*; do
    [[ ! -e $orphan_reservation ]] || fail "$shell left an orphaned reservation behind"
  done
  ok "$shell reclaims a killed subshell writer's reservation"

  live_dir="$tmp/live-lock-$shell"
  mkdir -m 700 "$live_dir"
  mkdir "$live_dir/.suggestions.lock"
  printf '%s\n' "$$" >"$live_dir/.suggestions.lock/pid"
  live_owner=$(command cat "$live_dir/.suggestions.lock/pid" 2>/dev/null) ||
    fail "$shell cannot read live lock fixture"
  if LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-live-$shell" LMLINE_HISTORY_DIR="$live_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/live-$shell.out" 2>"$tmp/live-$shell.err"; then
    cat "$tmp/live-$shell.err" >&2
    fail "$shell live-lock writer reported success after its wait expired"
  fi
  if grep -q 'suggestions\.lock\|\.stale\|/pid' "$tmp/live-$shell.err" 2>/dev/null; then
    cat "$tmp/live-$shell.err" >&2
    fail "$shell live-lock writer wrote lock noise to stderr"
  fi
  # The log file itself is created before the lock is taken; only a record proves theft.
  ! grep -q '^id=' "$live_dir/suggestions.log" 2>/dev/null ||
    fail "$shell stole a live-owner suggestion lock"
  [[ -d "$live_dir/.suggestions.lock" ]] ||
    fail "$shell removed a live-owner suggestion lock"
  live_current=$(command cat "$live_dir/.suggestions.lock/pid" 2>/dev/null) || live_current=
  [[ $live_current == "$live_owner" ]] ||
    fail "$shell changed a live-owner suggestion lock"
  ok "$shell keeps a live-owner suggestion lock"

  # A live owner with a transiently unreadable pid is still protected by its
  # private claim; a contender must not record or replace that lock.
  claim_live_dir="$tmp/claim-live-lock-$shell"
  mkdir -m 700 "$claim_live_dir"
  mkdir "$claim_live_dir/.suggestions.lock"
  printf '%s\n' "$$" >"$claim_live_dir/.suggestions.lock/pid"
  printf '%s\n' "$$" >"$claim_live_dir/.suggestions.lock/claim.$$"
  claim_live_owner=$(command cat "$claim_live_dir/.suggestions.lock/pid") ||
    fail "$shell cannot read live-claim lock fixture"
  LMLINE_TEST_CAT=$(type -P cat) LMLINE_TEST_DD=$(type -P dd) \
    PATH="$tmp/empty-pid-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-claim-live-$shell" LMLINE_HISTORY_DIR="$claim_live_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/claim-live-$shell.out" 2>"$tmp/claim-live-$shell.err" &
  claim_live_writer=$!
  sleep 2
  if ! kill -0 "$claim_live_writer" 2>/dev/null; then
    wait "$claim_live_writer" 2>/dev/null || true
    cat "$tmp/claim-live-$shell.err" >&2
    fail "$shell live-claim writer exited while the owner was still live"
  fi
  kill "$claim_live_writer" 2>/dev/null || true
  wait "$claim_live_writer" 2>/dev/null || true
  if grep -q 'suggestions\.lock\|\.stale\|/pid' "$tmp/claim-live-$shell.err" 2>/dev/null; then
    cat "$tmp/claim-live-$shell.err" >&2
    fail "$shell live-claim writer wrote lock noise to stderr"
  fi
  ! grep -q '^id=' "$claim_live_dir/suggestions.log" 2>/dev/null ||
    fail "$shell stole a claimed live-owner suggestion lock"
  [[ -d "$claim_live_dir/.suggestions.lock" ]] ||
    fail "$shell removed a claimed live-owner suggestion lock"
  claim_live_current=$(command cat "$claim_live_dir/.suggestions.lock/pid") ||
    claim_live_current=
  [[ $claim_live_current == "$claim_live_owner" ]] ||
    fail "$shell changed a claimed live-owner suggestion lock"
  [[ -e "$claim_live_dir/.suggestions.lock/claim.$$" ]] ||
    fail "$shell removed a live owner's private claim"
  ok "$shell keeps a live-owner claim when the pid reads empty"

  # A claimed live owner that exits during the wait must not cost the record:
  # the claim uses the live-owner budget, then the released lock is reclaimed.
  claim_wait_dir="$tmp/claim-wait-$shell"
  mkdir -m 700 "$claim_wait_dir"
  mkdir "$claim_wait_dir/.suggestions.lock"
  "$tmp/expiring-owner" "$claim_wait_dir/.suggestions.lock" &
  expiring_owner=$!
  claim_ready=0
  for ((i = 0; i < 200; i++)); do
    for claim_path in "$claim_wait_dir"/.suggestions.lock/claim.[0-9]*; do
      [[ -e $claim_path ]] && claim_ready=1
    done
    ((claim_ready)) && break
    sleep 0.025
  done
  ((claim_ready)) || fail "$shell expiring-owner fixture never published its claim"
  LMLINE_TEST_CAT=$(type -P cat) LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/empty-pid-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-claim-wait-$shell" LMLINE_HISTORY_DIR="$claim_wait_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${stale_flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/claim-wait-$shell.out" 2>"$tmp/claim-wait-$shell.err" || {
    cat "$tmp/claim-wait-$shell.err" >&2
    fail "$shell contender failed while a claimed live owner's pid read empty"
  }
  wait "$expiring_owner" || fail "$shell expiring-owner fixture failed"
  grep -q '^candidate=candidate-private$' "$claim_wait_dir/suggestions.log" ||
    fail "$shell dropped a record while waiting for a claimed live owner"
  [[ ! -e "$claim_wait_dir/.suggestions.lock" ]] ||
    fail "$shell left a lock after a claimed live owner exited"
  ok "$shell records after a claimed live owner exits when the pid reads empty"
done

# A widget keeps the inserted line but must report an expired history wait.
# Only the child's sleep is accelerated; the recorder's retry budget and its
# live-owner check are unchanged.
mkdir -p "$tmp/timeout-bin"
cat >"$tmp/timeout-bin/sleep" <<'FAKE_SLEEP'
#!/bin/sh
exit 0
FAKE_SLEEP
chmod +x "$tmp/timeout-bin/sleep"
cat >"$tmp/timeout-writer" <<'TIMEOUT_WRITER'
source "$1/lmline/init.$2"
lock_dir=$LMLINE_HISTORY_DIR/.suggestions.lock
command mkdir "$lock_dir" 2>/dev/null || exit 8
printf '%s\n' "$3" >"$lock_dir/pid" 2>/dev/null || exit 8
branch=${4:-rewrite}
if [[ $2 == bash ]]; then
  __LMLINE_CANDIDATES=("TIMEOUTSECRET-candidate")
  __LMLINE_CANDIDATE_RISKS=(low)
  __LMLINE_CANDIDATE_REASONS=(-)
  __LMLINE_CANDIDATE_FLAGS=(-)
  if [[ $branch == rewrite ]]; then
    __LMLINE_LAST_MODE=rewrite
    __LMLINE_LAST_ORIGINAL="TIMEOUTSECRET-candidate"
  else
    __LMLINE_LAST_MODE=generate
    __LMLINE_LAST_ORIGINAL="TIMEOUTSECRET-original"
  fi
  __LMLINE_SHOW_CANDIDATE_COUNT=0
  __lmline_apply_candidate 0
  [[ $READLINE_LINE == "TIMEOUTSECRET-candidate" ]] || exit 9
else
  __LMLINE_ZSH_CANDIDATES=("TIMEOUTSECRET-candidate")
  __LMLINE_ZSH_RISKS=(low)
  __LMLINE_ZSH_REASONS=(-)
  __LMLINE_ZSH_FLAGS=(-)
  if [[ $branch == rewrite ]]; then
    __LMLINE_ZSH_LAST_MODE=rewrite
    __LMLINE_ZSH_LAST_ORIGINAL="TIMEOUTSECRET-candidate"
  else
    __LMLINE_ZSH_LAST_MODE=generate
    __LMLINE_ZSH_LAST_ORIGINAL="TIMEOUTSECRET-original"
  fi
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
  __lmline_zsh_apply_index 1
  [[ $BUFFER == "TIMEOUTSECRET-candidate" ]] || exit 9
fi
TIMEOUT_WRITER

timeout_apply_record() {
  local shell=$1 history_dir=$2 owner=$3 branch=$4
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  PATH="$tmp/timeout-bin:$PATH" LMLINE_TEST_DD=$(type -P dd) \
    LMLINE_CONFIG_DIR="$tmp/config-timeout-$shell-$branch" LMLINE_HISTORY_DIR="$history_dir" \
    LMLINE_BIND_KEYS=0 LMLINE_SPINNER=0 \
    "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/timeout-writer" "$repo_dir" \
    "$shell" "$owner" "$branch" \
    >"$tmp/timeout-$shell-$branch.out" 2>"$tmp/timeout-$shell-$branch.err"
}

real_sleep=$(type -P sleep)
for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s widget history timeout (shell unavailable)\n' "$shell"
    continue
  fi
  for branch in rewrite normal; do
    "$real_sleep" 120 & owner=$!
    timeout_dir="$tmp/timeout-$shell-$branch"
    mkdir -m 700 "$timeout_dir"
    : >"$timeout_dir/suggestions.log"
    if ! timeout_apply_record "$shell" "$timeout_dir" "$owner" "$branch"; then
      cat "$tmp/timeout-$shell-$branch.out" "$tmp/timeout-$shell-$branch.err" >&2
      fail "$shell $branch apply failed after history wait expired"
    fi
    kill "$owner" 2>/dev/null || true
    wait "$owner" 2>/dev/null || true
    combined="$tmp/timeout-$shell-$branch.combined"
    cat "$tmp/timeout-$shell-$branch.out" "$tmp/timeout-$shell-$branch.err" >"$combined"
    grep -q 'history lock timed out' "$combined" 2>/dev/null ||
      fail "$shell $branch apply hid the history timeout"
    if grep -q 'TIMEOUTSECRET' "$combined" 2>/dev/null; then
      cat "$combined" >&2
      fail "$shell $branch history notice exposed candidate or original data"
    fi
    if grep -q '^id=\|^candidate=' "$timeout_dir/suggestions.log" 2>/dev/null; then
      fail "$shell $branch appended a record after its history wait expired"
    fi
    ok "$shell $branch surfaces an expired history wait without exposing text"
  done
done

# An append failure must also keep the inserted line and report a static
# notice. Only dd is accelerated; it fails before writing any record.
mkdir -p "$tmp/append-fail-bin"
cat >"$tmp/append-fail-bin/dd" <<'FAIL_DD'
#!/bin/sh
exit 1
FAIL_DD
chmod +x "$tmp/append-fail-bin/dd"
cat >"$tmp/append-fail-writer" <<'APPEND_WRITER'
source "$1/lmline/init.$2"
branch=${3:-rewrite}
if [[ $2 == bash ]]; then
  __LMLINE_CANDIDATES=("APPENDSECRET-candidate")
  __LMLINE_CANDIDATE_RISKS=(low)
  __LMLINE_CANDIDATE_REASONS=(-)
  __LMLINE_CANDIDATE_FLAGS=(-)
  if [[ $branch == rewrite ]]; then
    __LMLINE_LAST_MODE=rewrite
    __LMLINE_LAST_ORIGINAL="APPENDSECRET-candidate"
  else
    __LMLINE_LAST_MODE=generate
    __LMLINE_LAST_ORIGINAL="APPENDSECRET-original"
  fi
  __LMLINE_SHOW_CANDIDATE_COUNT=0
  __lmline_apply_candidate 0
  [[ $READLINE_LINE == "APPENDSECRET-candidate" ]] || exit 9
else
  __LMLINE_ZSH_CANDIDATES=("APPENDSECRET-candidate")
  __LMLINE_ZSH_RISKS=(low)
  __LMLINE_ZSH_REASONS=(-)
  __LMLINE_ZSH_FLAGS=(-)
  if [[ $branch == rewrite ]]; then
    __LMLINE_ZSH_LAST_MODE=rewrite
    __LMLINE_ZSH_LAST_ORIGINAL="APPENDSECRET-candidate"
  else
    __LMLINE_ZSH_LAST_MODE=generate
    __LMLINE_ZSH_LAST_ORIGINAL="APPENDSECRET-original"
  fi
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
  __lmline_zsh_apply_index 1
  [[ $BUFFER == "APPENDSECRET-candidate" ]] || exit 9
fi
APPEND_WRITER

append_fail_apply_record() {
  local shell=$1 history_dir=$2 branch=$3
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  PATH="$tmp/append-fail-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-append-fail-$shell-$branch" LMLINE_HISTORY_DIR="$history_dir" \
    LMLINE_BIND_KEYS=0 LMLINE_SPINNER=0 \
    "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/append-fail-writer" "$repo_dir" \
    "$shell" "$branch" \
    >"$tmp/append-fail-$shell-$branch.out" 2>"$tmp/append-fail-$shell-$branch.err"
}

for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s widget history append failure (shell unavailable)\n' "$shell"
    continue
  fi
  for branch in rewrite normal; do
    append_dir="$tmp/append-fail-$shell-$branch"
    mkdir -m 700 "$append_dir"
    : >"$append_dir/suggestions.log"
    if ! append_fail_apply_record "$shell" "$append_dir" "$branch"; then
      cat "$tmp/append-fail-$shell-$branch.out" "$tmp/append-fail-$shell-$branch.err" >&2
      fail "$shell $branch apply failed after a history append failure"
    fi
    combined="$tmp/append-fail-$shell-$branch.combined"
    cat "$tmp/append-fail-$shell-$branch.out" "$tmp/append-fail-$shell-$branch.err" >"$combined"
    grep -q 'history append failed' "$combined" 2>/dev/null ||
      fail "$shell $branch apply hid the history append failure"
    if grep -q 'APPENDSECRET' "$combined" 2>/dev/null; then
      cat "$combined" >&2
      fail "$shell $branch append notice exposed candidate or original data"
    fi
    [[ ! -s "$append_dir/suggestions.log" ]] ||
      fail "$shell $branch appended a record after a failed history append"
    ok "$shell $branch surfaces a failed history append without exposing text"
  done
done
