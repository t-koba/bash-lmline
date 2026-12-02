#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: concurrent widgets can mix suggestion records, and malformed mode markers can skew counts.

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-suggestion-history.XXXXXX")
cleanup() {
  rm -rf "$tmp"
}
trap cleanup EXIT
umask 077
unset LMLINE_HISTORY_MAX_BYTES

cat >"$tmp/lock-holder.pl" <<'LOCK_HOLDER'
use Fcntl qw(:flock);

my ($log_path, $ready_path, $pid_path, $parent) = @ARGV;
exit 2 unless defined($parent) && $parent =~ /\A[1-9][0-9]*\z/ && getppid() == $parent;
umask 0077;
open(my $log, "+<", $log_path) or exit 2;
flock($log, LOCK_EX | LOCK_NB) or exit 2;
open(my $pid, ">", $pid_path) or exit 2;
print {$pid} "$$\n" or exit 2;
close($pid) or exit 2;
exit 2 unless getppid() == $parent;
open(my $ready, ">", $ready_path) or exit 2;
close($ready) or exit 2;
# The expected parent is supplied before readiness; exit promptly on its death.
# Bound lifetime as a fallback if the parent remains stuck.
for (1 .. 1200) {
  last if getppid() != $parent;
  select undef, undef, undef, 0.25;
}
LOCK_HOLDER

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
[[ $tendencies == $'total=2\nfix=1\ngenerate=1' ]] || fail "unexpected history tendencies"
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
  fail "unexpected history tendencies for equals-bearing relative path"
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
  fail "unexpected history tendencies with a trailing fragment"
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
  fail "unterminated final record was counted"
cut_show=$(LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$tmp/tendencies-unterminated" \
  "$repo_dir/lmline/lmline" history show) ||
  fail "history show failed with an unterminated final record"
[[ $cut_show == "$(append_history_record id-complete generate)" ]] ||
  fail "history show displayed an unterminated final record"
printf '\n' >>"$tmp/tendencies-unterminated/suggestions.log"
terminated_tendencies=$(LMLINE_CONFIG_DIR="$tmp/config" \
  LMLINE_HISTORY_DIR="$tmp/tendencies-unterminated" \
  "$repo_dir/lmline/lmline" history tendencies) ||
  fail "history tendencies failed after the final newline arrived"
[[ $terminated_tendencies == $'total=2\nfix=1\ngenerate=1' ]] ||
  fail "terminated final record was not counted"
ok "history readers require the record's terminating newline"

# Exceed common shell stdio buffer sizes; one print call need not be one write.
printf -v padding '%8192s' ''
padding=${padding// /x}
mkdir "$tmp/bin"
cat >"$tmp/lock-contended" <<'LOCK_PROBE'
use Fcntl qw(:flock O_WRONLY);
sysopen(my $log, $ARGV[0], O_WRONLY) or exit 2;
exit 2 if flock($log, LOCK_EX | LOCK_NB);
exit($!{EWOULDBLOCK} || $!{EAGAIN} ? 0 : 2);
LOCK_PROBE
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
  perl "$script_dir/lock-contended" "$LMLINE_HISTORY_DIR/suggestions.log" || exit 1
  # Signal before recording: writer 1 cannot release the lock until both
  # peers are about to enter the real recorder, so they genuinely contend for
  # the kernel lock instead of being serialized by the fixture.
  : >"$LMLINE_HISTORY_DIR/entered-$writer"
fi
"$record_suggestion" generate "original $writer-$padding" "candidate $writer-$padding"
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
    concurrent_diagnostic=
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

# Inject a truncated append through the real classifier. A later clean trial
# must never erase an observed partial record, with or without a child failure.
corrupt_dd_probe() {
  local label=$1 fail_child=$2 prefix=$3 out=$4
  (
    cp "$tmp/bin/dd" "$tmp/bin/dd.probe-orig"
    trap 'mv -f "$tmp/bin/dd.probe-orig" "$tmp/bin/dd"' EXIT
    cat >"$tmp/bin/dd" <<'CORRUPT_DD'
#!/bin/sh
printf x >>"$LMLINE_HISTORY_DIR/dd-calls" || exit 1
: >"$LMLINE_HISTORY_DIR/start-peers" || exit 1
[ -z "${LMLINE_TEST_DD_SLEEP-}" ] || sleep "$LMLINE_TEST_DD_SLEEP"
attempt=0
while [ ! -e "$LMLINE_HISTORY_DIR/entered-2" ] || [ ! -e "$LMLINE_HISTORY_DIR/entered-3" ]; do
  attempt=$((attempt + 1))
  [ "$attempt" -lt 800 ] || exit 1
  sleep 0.025
done
head -c 4096 | "$LMLINE_TEST_DD" "$@" || exit $?
[ -z "$LMLINE_TEST_DD_FAIL" ]
CORRUPT_DD
    chmod +x "$tmp/bin/dd"
    export LMLINE_TEST_DD_FAIL=$fail_child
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
    fail "zsh escaped suggestion writer failed"
  mapfile -t escaped_lines <"$escapes_dir/suggestions.log"
  [[ ${#escaped_lines[@]} == 6 ]] ||
    fail "zsh suggestion record has ${#escaped_lines[@]} lines, expected 6"
  [[ ${escaped_lines[4]} == "original=$escaped" ]] ||
    fail "zsh suggestion record lost its escaped newline or backslash"
  [[ ${escaped_lines[5]} == candidate=candidate-plain ]] ||
    fail "zsh suggestion record misplaced the candidate"
  ok "zsh keeps escaped newlines and backslashes in one suggestion record"
fi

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

private_mode() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

private_inode() {
  stat -c %i "$1" 2>/dev/null || stat -f %i "$1" 2>/dev/null
}

private_record() {
  local shell=$1 history_dir=$2 record_suggestions=${3-1} expected_status=${4:-0} status=0
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-private-$shell" LMLINE_HISTORY_DIR="$history_dir" LMLINE_BIND_KEYS=0 \
    LMLINE_RECORD_SUGGESTIONS="$record_suggestions" \
    "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/private-$shell.out" 2>&1 || status=$?
  [[ $status == "$expected_status" ]] ||
    fail "$shell private suggestion writer returned $status; expected $expected_status"
}

original_apply_record() {
  local shell=$1 history_dir=$2
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  LMLINE_TEST_DD=$(type -P dd) PATH="$tmp/private-bin:$PATH" \
    LMLINE_CONFIG_DIR="$tmp/config-original-$shell" LMLINE_HISTORY_DIR="$history_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/original-writer" "$repo_dir" "$shell" \
    >"$tmp/original-$shell.out" 2>&1 || fail "$shell kept-original rewrite writer failed"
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
  (cd "$tmp" && private_record "$shell" "$dash_dir") ||
    fail "$shell private writer failed in dash-leading history directory"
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
    fail "$shell history show failed in a dash-leading history directory"
  fi
  grep -q '^candidate=candidate-private$' "$tmp/show-$shell.out" ||
    fail "$shell history show omitted the recorded candidate"
  ! grep -q "$sibling_marker" "$tmp/show-$shell.out" ||
    fail "$shell history show printed an unrelated sibling file"
  [[ ! -s "$tmp/show-$shell.err" ]] || {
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
  private_record "$shell" "$history_dir" 1 2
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
  private_record "$shell" "$history_dir" 1 2
  [[ -L "$history_dir" ]] || fail "$shell replaced a history directory symlink"
  [[ $(readlink "$history_dir") == "$target" ]] || fail "$shell changed a history directory symlink target"
  [[ ! -e "$target/suggestions.log" ]] || fail "$shell wrote a record into a symlinked history directory"
  ! grep -q '^id=' "$target/suggestions.log" 2>/dev/null || fail "$shell wrote a record through a history directory symlink"
  ok "$shell refuses to record into a symlinked history directory"

  # A trailing slash resolves a symlink before [[ -L ]] can see it, so the
  # normalized path must be refused exactly like the plain one.
  target_mode=$(private_mode "$target") || fail "cannot read symlink target mode"
  for slashes in / ///; do
    private_record "$shell" "$history_dir$slashes" 1 2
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
    private_record "$shell" "$dot_form" 1 2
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
  private_record "$shell" "$history_dir" 1 2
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
  fail "history show started inside a record"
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
large_show=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$large_show_dir" \
  "$repo_dir/lmline/lmline" history show) || fail "history show failed with 200 records"
[[ $(grep -c '^id=' <<<"$large_show") == 7 ]] ||
  fail "history show returned the wrong number of records from a large log"
[[ $(head -n 1 <<<"$large_show") == 'id=id-0194' ]] ||
  fail "history show started at the wrong record in a large log"
[[ $(tail -n 1 <<<"$large_show") == 'candidate=candidate-0200' ]] ||
  fail "history show ended at the wrong record in a large log"
if grep -Fxq 'id=id-0193' <<<"$large_show" || grep -Fxq 'id=id-0201' <<<"$large_show"; then
  fail "history show exposed a record outside its seven-entry window"
fi
ok "history show finds the seven newest records behind a large trailing fragment"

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
  fail "history show wrote to stderr with a symlinked log"
}
ok "history show ignores a symlinked suggestion log"
tendencies_out=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$symlink_dir" \
  "$repo_dir/lmline/lmline" history tendencies 2>"$tmp/tendencies-symlink.err") ||
  fail "history tendencies failed with a symlinked suggestion log"
[[ -z "$tendencies_out" ]] || fail "history tendencies followed a symlinked suggestion log"
[[ ! -s "$tmp/tendencies-symlink.err" ]] || {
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

# Run a recorder or widget in a real interactive shell, with all output
# captured so even a broken privacy guard cannot expose the fixture record.
cat >"$tmp/history-writer" <<'HISTORY_WRITER'
source "$1/lmline/init.$2"
original=$4-original
candidate=$4-candidate
if [[ $3 == record ]]; then
  if [[ $2 == bash ]]; then
    __lmline_record_suggestion generate "$original" "$candidate"
  else
    __lmline_zsh_record_suggestion generate "$original" "$candidate"
  fi
  exit $?
fi
mode=generate
if [[ $3 == rewrite ]]; then
  mode=rewrite
  original=$candidate
fi
if [[ $2 == bash ]]; then
  __LMLINE_CANDIDATES=("$candidate")
  __LMLINE_CANDIDATE_RISKS=(low)
  __LMLINE_CANDIDATE_REASONS=(-)
  __LMLINE_CANDIDATE_FLAGS=(-)
  __LMLINE_LAST_MODE=$mode
  __LMLINE_LAST_ORIGINAL=$original
  __LMLINE_SHOW_CANDIDATE_COUNT=0
  __lmline_apply_candidate 0
  [[ $READLINE_LINE == "$candidate" ]]
else
  __LMLINE_ZSH_CANDIDATES=("$candidate")
  __LMLINE_ZSH_RISKS=(low)
  __LMLINE_ZSH_REASONS=(-)
  __LMLINE_ZSH_FLAGS=(-)
  __LMLINE_ZSH_LAST_MODE=$mode
  __LMLINE_ZSH_LAST_ORIGINAL=$original
  __LMLINE_ZSH_SHOW_CANDIDATE_COUNT=0
  __lmline_zsh_apply_index 1
  [[ $BUFFER == "$candidate" ]]
fi
HISTORY_WRITER

# Use in a subshell (or in the background) so its PID is the caller shell's PID.
exec_history_writer() {
  local shell=$1 dir=$2 branch=$3 marker=$4 output=$5 path_prefix=${6-}
  local -a child_env=(env)
  local flags=(-f -e -i)
  if [[ -n $path_prefix ]]; then
    child_env+=("PATH=$path_prefix:$PATH")
  fi
  [[ $shell != bash ]] || flags=(--norc -e -i)
  export LMLINE_CONFIG_DIR="$dir-config" LMLINE_HISTORY_DIR="$dir" LMLINE_BIND_KEYS=0
  export LMLINE_RECORD_SUGGESTIONS=1 LMLINE_SPINNER=0 LMLINE_STATUS_MODE=inline
  exec "${child_env[@]}" "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/history-writer" "$repo_dir" \
    "$shell" "$branch" "$marker" >"$output" 2>&1
}

check_history_notice() {
  local output=$1 notice=$2 marker=$3 label=$4
  grep -Fq "$notice" "$output" || fail "$label did not report $notice"
  if grep -Fq "$marker" "$output"; then
    fail "$label exposed original or candidate data"
  fi
}

# Refuse appends that would join a new record onto a torn legacy tail. The
# selected candidate still applies when recording fails, and both readers keep
# the last complete record while ignoring the fragment.
for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    continue
  fi
  history_dir="$tmp/unterminated-writer-$shell"
  mkdir -m 700 "$history_dir" "$history_dir-config"
  {
    append_history_record "id-complete-$shell" generate
    printf 'id=cut\ntimestamp=2026-01-04T00:00:00Z\ncwd=/work\nmode=fix\noriginal=cut\ncandidate=cut'
  } >"$history_dir/suggestions.log"
  chmod 600 "$history_dir/suggestions.log"
  cp "$history_dir/suggestions.log" "$tmp/unterminated-before-$shell"
  if (exec_history_writer "$shell" "$history_dir" record "append-check-$shell" "$tmp/unterminated-record-$shell.out"); then
    fail "$shell appended after an unterminated history tail"
  fi
  cmp -s "$tmp/unterminated-before-$shell" "$history_dir/suggestions.log" ||
    fail "$shell changed existing history after refusing an unterminated tail"
  if ! (exec_history_writer "$shell" "$history_dir" generate "widget-check-$shell" "$tmp/unterminated-widget-$shell.out"); then
    fail "$shell rejected candidate insertion after history append failure"
  fi
  cmp -s "$tmp/unterminated-before-$shell" "$history_dir/suggestions.log" ||
    fail "$shell widget changed history after refusing an unterminated tail"
  check_history_notice "$tmp/unterminated-widget-$shell.out" \
    'history log has an unterminated final record' \
    "widget-check-$shell" "$shell widget torn-tail refusal"
  if grep -Fq 'history recording failed' "$tmp/unterminated-widget-$shell.out"; then
    fail "$shell tail refusal used the generic history notice"
  fi
  tail_tendencies=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$history_dir" \
    "$repo_dir/lmline/lmline" history tendencies) || fail "$shell tendencies reader failed on unterminated tail"
  [[ $tail_tendencies == $'total=1\ngenerate=1' ]] || fail "$shell tendencies counted an unterminated tail"
  tail_show=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$history_dir" \
    "$repo_dir/lmline/lmline" history show) || fail "$shell history reader failed on unterminated tail"
  [[ $tail_show == "$(append_history_record "id-complete-$shell" generate)" ]] ||
    fail "$shell history reader displayed an unterminated tail"
  ok "$shell refuses unterminated-tail append and preserves candidate insertion"
done

await_file() {
  local file=$1 attempt
  # File-backed fixture startup can be slow on shared CI runners.
  for ((attempt=0; attempt<1200; ++attempt)); do
    [[ ! -e $file ]] || return 0
    sleep 0.025
  done
  return 1
}

mkdir "$tmp/paused-bin" "$tmp/append-fail-bin" "$tmp/no-fcntl"
cat >"$tmp/paused-bin/dd" <<'PAUSED_DD'
#!/usr/bin/env perl
alarm 30;
my $dir = $ENV{LMLINE_HISTORY_DIR};
my $locker = getppid();
open(my $pid, ">", "$dir/locker-pid") or exit 1;
print {$pid} "$locker\n" or exit 1;
close($pid) or exit 1;
open(my $ready, ">", "$dir/ready") or exit 1;
close($ready) or exit 1;
select undef, undef, undef, 0.025 while getppid() == $locker;
open(my $orphaned, ">", "$dir/orphaned") or exit 1;
close($orphaned) or exit 1;
select undef, undef, undef, 0.025 until -e "$dir/release";
exec { $ENV{LMLINE_TEST_DD} } $ENV{LMLINE_TEST_DD}, @ARGV;
PAUSED_DD
cat >"$tmp/append-fail-bin/dd" <<'FAIL_DD'
#!/bin/sh
cat >/dev/null
exit 75
FAIL_DD
chmod +x "$tmp/paused-bin/dd" "$tmp/append-fail-bin/dd"
printf '%s\n' 'die "Fcntl unavailable in fixture";' >"$tmp/no-fcntl/Fcntl.pm"

check_orphaned_append() (
  local shell=$1 dir=$tmp/orphaned-$1 caller='' locker='' real_dd
  trap 'if [[ -n $caller ]]; then kill -KILL "$caller" 2>/dev/null || true; wait "$caller" 2>/dev/null || true; fi' EXIT
  mkdir -m 700 "$dir"
  real_dd=$(type -P dd)
  PATH="$tmp/paused-bin:$PATH" LMLINE_TEST_DD="$real_dd" \
    exec_history_writer "$shell" "$dir" record orphan "$dir/orphan.out" &
  caller=$!
  await_file "$dir/ready" || fail "$shell append child never reached the lock barrier"
  read -r locker <"$dir/locker-pid"
  [[ $locker =~ ^[1-9][0-9]*$ && $locker != "$caller" ]] || fail "$shell append child has no separate locker"
  kill -KILL "$caller" || fail "$shell recorder caller did not survive to the barrier"
  wait "$caller" 2>/dev/null || true
  caller=
  # Kill the Perl waiter too: the lock must belong to the append child, not
  # merely to a helper that survived the caller. Wait for actual reparenting.
  kill -KILL "$locker" || fail "$shell history locker did not survive its caller"
  await_file "$dir/orphaned" || fail "$shell append child did not survive its locker"
  for file in suggestions.log .suggestions.log.lock; do
    perl "$tmp/lock-contended" "$dir/$file" || fail "$shell orphaned append lost the $file lock"
  done
  [[ ! -s $dir/suggestions.log ]] || fail "$shell orphaned append wrote before release"
  : >"$dir/release"
  (exec_history_writer "$shell" "$dir" record successor "$dir/successor.out") ||
    fail "$shell could not append after the orphaned child finished"
  local log=$dir/suggestions.log
  [[ $(wc -l <"$log") -eq 12 && $(sed -n '6p' "$log") == candidate=orphan-candidate &&
     $(sed -n '12p' "$log") == candidate=successor-candidate ]] ||
    fail "$shell did not preserve both records in lock order"
  ok "$shell append child keeps the kernel lock after caller and locker death"
)

check_timeout_and_holder_death() (
  local shell=$1 dir=$tmp/timeout-$1 holder='' holder_parent branch=normal
  [[ $shell != bash ]] || branch=rewrite
  trap 'if [[ -n $holder ]]; then kill -KILL "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; fi' EXIT
  mkdir -m 700 "$dir"
  (umask 077; : >"$dir/suggestions.log")
  holder_parent=$BASHPID
  perl "$tmp/lock-holder.pl" "$dir/suggestions.log" "$dir/ready" "$dir/holder.pid" "$holder_parent" &
  holder=$!
  await_file "$dir/ready" || fail "$shell timeout fixture could not lock the log"
  (exec_history_writer "$shell" "$dir" "$branch" TIMEOUTSECRET "$dir/widget.out") ||
    fail "$shell widget did not keep the inserted line after contention"
  check_history_notice "$dir/widget.out" 'history lock timed out' TIMEOUTSECRET "$shell widget"
  [[ ! -s $dir/suggestions.log ]] || fail "$shell wrote to the log while its kernel lock was held"
  ok "$shell widget reports a history timeout without exposing text"

  kill -KILL "$holder" || fail "$shell timeout holder was no longer alive"
  wait "$holder" 2>/dev/null || true
  holder=
  (exec_history_writer "$shell" "$dir" record recovered "$dir/recovered.out") ||
    fail "$shell could not append after the kernel lock holder died"
  grep -Fxq 'candidate=recovered-candidate' "$dir/suggestions.log" ||
    fail "$shell lost the record after the kernel lock holder died"
  ok "$shell can append after the kernel lock holder dies"
)

check_holder_parent_death() (
  local dir=$tmp/holder-parent-death parent='' holder='' probe=0 released=0 attempt
  trap 'if [[ -n $holder ]]; then kill -KILL "$holder" 2>/dev/null || true; fi
        if [[ -n $parent ]]; then kill -KILL "$parent" 2>/dev/null || true; wait "$parent" 2>/dev/null || true; fi' EXIT
  mkdir -m 700 "$dir"
  (umask 077; : >"$dir/suggestions.log")
  (
    holder_parent=$BASHPID
    perl "$tmp/lock-holder.pl" "$dir/suggestions.log" "$dir/ready" "$dir/holder.pid" "$holder_parent" &
    wait
  ) &
  parent=$!
  await_file "$dir/ready" || fail "parent-death fixture could not lock the log"
  holder=$(<"$dir/holder.pid")
  # Force the SIGSTOP-after-readiness race: the holder must already know its
  # expected parent before the parent dies, then release the lock on resume.
  kill -STOP "$holder" || fail "could not stop the lock holder after readiness"
  kill -KILL "$parent" || fail "could not terminate the lock holder parent"
  wait "$parent" 2>/dev/null || true
  parent=''
  kill -CONT "$holder" || fail "could not resume the lock holder after parent death"
  for ((attempt = 0; attempt < 80; ++attempt)); do
    perl -MFcntl=:flock -e '
      open(my $log, "+<", $ARGV[0]) or exit 2;
      exit 0 if flock($log, LOCK_EX | LOCK_NB);
      exit(($!{EWOULDBLOCK} || $!{EAGAIN}) ? 1 : 2);
    ' -- "$dir/suggestions.log" && {
      released=1
      holder=''
      break
    }
    probe=$?
    ((probe == 1)) || fail "lock probe failed after killing the holder parent"
    sleep 0.025
  done
  ((released)) || fail "orphaned lock holder retained the log after parent death"
  ok "history lock holder exits when its parent dies"
)
check_holder_parent_death

for shell in bash zsh; do
  command -v "$shell" >/dev/null || continue
  check_orphaned_append "$shell"

  dir=$tmp/append-fail-$shell
  mkdir -m 700 "$dir"
  setup_dir=$dir/setup-fail
  mkdir -m 700 "$setup_dir" "$setup_dir/suggestions.log"
  for branch in rewrite normal; do
    (exec_history_writer "$shell" "$setup_dir" "$branch" SETUPSECRET "$dir/setup-widget.out") ||
      fail "$shell $branch widget did not keep the inserted line after history setup failure"
    check_history_notice "$dir/setup-widget.out" 'history recording failed' SETUPSECRET "$shell $branch widget setup failure"
  done
  [[ -z $(find "$setup_dir/suggestions.log" -mindepth 1 -maxdepth 1 -print -quit) ]] ||
    fail "$shell wrote a record after history log setup failed"
  ok "$shell widgets report history setup failures without exposing text"

  # A dd exit status equal to the Perl timeout sentinel is still failure 2.
  status=0
  (exec_history_writer "$shell" "$dir" record APPENDSECRET "$dir/direct.out" "$tmp/append-fail-bin") || status=$?
  [[ $status == 2 ]] || fail "$shell failed append returned $status; expected 2"
  ! grep -Fq APPENDSECRET "$dir/direct.out" || fail "$shell leaked failed append data"
  for branch in rewrite normal; do
    (exec_history_writer "$shell" "$dir" "$branch" APPENDSECRET "$dir/widget.out" "$tmp/append-fail-bin") ||
      fail "$shell $branch widget did not keep the inserted line after an append failure"
    check_history_notice "$dir/widget.out" 'history recording failed' APPENDSECRET "$shell $branch widget"
  done
  [[ ! -s $dir/suggestions.log ]] || fail "$shell left a record after a failed append"
  ok "$shell widgets report append failures without exposing text"

  status=0
  # This fixture intentionally changes Perl module search only in its child shell.
  # shellcheck disable=SC2030,SC2031
  (export PERL5LIB="$tmp/no-fcntl${PERL5LIB:+:$PERL5LIB}"; exec_history_writer "$shell" "$dir" record LOCKSECRET "$dir/no-fcntl.out") || status=$?
  [[ $status == 2 && ! -s $dir/suggestions.log ]] || fail "$shell did not fail closed without Fcntl"
  ! grep -Fq LOCKSECRET "$dir/no-fcntl.out" || fail "$shell leaked data when Fcntl was unavailable"
  ok "$shell fails closed without Fcntl"
done

# The real timeout budget is shared across the two shell checks in wall time.
timeout_pids=()
for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s suggestion history failure cases (shell unavailable)\n' "$shell"
    continue
  fi
  check_timeout_and_holder_death "$shell" &
  timeout_pids+=("$!")
done
for pid in "${timeout_pids[@]}"; do
  wait "$pid" || fail 'kernel lock timeout or recovery check failed'
done

history_cli() {
  LMLINE_CONFIG_DIR="$tmp/cap-config" LMLINE_HISTORY_DIR="$1" "$repo_dir/lmline/lmline" "${@:2}"
}
for pair in ':4194304' '000:4194304' '-3:4194304' '2.5:4194304' 'invalid:4194304' \
  '000410:410' '99999999999999999999999:99999999999999999999999'; do
  value=${pair%:*}
  expected=${pair#*:}
  described=$(LMLINE_HISTORY_MAX_BYTES=$value history_cli "$tmp" config describe LMLINE_HISTORY_MAX_BYTES) ||
    fail "could not describe history limit"
  grep -Fxq 'default=4194304' <<<"$described" || fail "history limit default not shown"
  grep -Fxq "value=$expected" <<<"$described" || fail "wrong effective history limit"
done
ok "the history limit accepts positive decimal bytes and defaults on invalid values"

# Interrupt the real compactor with one complete and one partial record in the
# stage. Intercept syswrite and flock only in the test processes.
mkdir "$tmp/history-fault"
cat >"$tmp/history-fault/HistoryFault.pm" <<'PERL'
use Errno qw(ENOSPC);

sub signal_fixture {
  my ($path, $value) = @_;
  open(my $file, '>', "$path.tmp") or die 'fixture ready file';
  print {$file} ($value // $$), "\n" or die 'fixture ready write';
  close($file) or die 'fixture ready close';
  rename("$path.tmp", $path) or die 'fixture ready rename';
}

my ($writes, $waiting);
*CORE::GLOBAL::syswrite = sub {
  if ($0 =~ m{/history\.pl\z} && $ENV{HISTORY_FIXTURE_FAULT}) {
    if (++$writes == 1) {
      my $candidate = index($_[1], "candidate=");
      my $end = $candidate < 0 ? -1 : index($_[1], "\n", $candidate);
      my $length = $end < 0 ? $_[2] : $end + 1 - ($_[3] || 0);
      return CORE::syswrite($_[0], $_[1], $length, $_[3]);
    }
    if ($writes == 2) {
      if ($ENV{HISTORY_FIXTURE_FAULT} eq 'pause') {
        signal_fixture("$ENV{LMLINE_HISTORY_DIR}/compaction-ready");
        select undef, undef, undef, 20;
      }
      $! = ENOSPC;
      return undef;
    }
  }
  return CORE::syswrite($_[0], $_[1], $_[2], $_[3]);
};

*CORE::GLOBAL::flock = sub {
  my $locked = CORE::flock($_[0], $_[1]);
  if (!$locked && $ENV{HISTORY_FIXTURE_WAIT} && !$waiting++) {
    local $!;
    signal_fixture($ENV{HISTORY_FIXTURE_WAIT}, (stat($_[0]))[1]);
  }
  return $locked;
};
1;
PERL

# The compaction fault modules and mode limit belong only to this fixture subshell.
# shellcheck disable=SC2030,SC2031
check_compaction() (
  local shell=$1 dir="$tmp/compact-$1" caller='' compactor='' reader_show='' reader_tendencies=''
  local log=$dir/suggestions.log backup=$dir/.suggestions.log.backup
  local owner=$backup.owner stage=$dir/.suggestions.log.stage lock=$dir/.suggestions.log.lock
  local inode lock_inode
  trap 'for pid in "$compactor" "$caller" "$reader_show" "$reader_tendencies"; do
          [[ -z $pid ]] || { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
        done' EXIT
  mkdir -m 700 "$dir"
  cd /
  append_history_record retain-02 fix >"$dir/retain"
  append_history_record retain-03 rewrite >>"$dir/retain"
  { append_history_record retire-01 generate; cat "$dir/retain"; } >"$dir/before"
  cp "$dir/before" "$log"
  inode=$(private_inode "$log")
  export LMLINE_HISTORY_MAX_BYTES=410

  start_compactor() {
    rm -f "$dir/compaction-ready"
    (export PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault HISTORY_FIXTURE_FAULT=pause
     exec_history_writer "$shell" "$dir" record PRIVATEINTERRUPTED "$dir/interrupt.out") &
    caller=$!
    await_file "$dir/compaction-ready" || fail "$shell did not reach the compaction barrier"
    read -r compactor <"$dir/compaction-ready"
    [[ $compactor =~ ^[1-9][0-9]*$ ]] || fail "$shell invalid compactor PID"
    [[ $(private_mode "$stage") == 600 && $(private_mode "$lock") == 600 ]] ||
      fail "$shell stage or stable lock was not private"
    [[ $(grep -c '^id=' "$stage") == 1 ]] || fail "$shell did not pause mid-stage"
    [[ ! -e $backup && ! -e $owner ]] || fail "$shell wrote a legacy backup during compaction"
  }

  stop_compactor() {
    kill -KILL "$compactor"
    compactor=''
    if wait "$caller"; then fail "$shell reported saving after compactor death"; fi
    caller=''
  }

  # A failed stage write must leave the original alone.
  (export PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault HISTORY_FIXTURE_FAULT=fail
   exec_history_writer "$shell" "$dir" generate PRIVATEFAULT "$dir/fail.out") ||
    fail "$shell did not insert the candidate after failed compaction"
  check_history_notice "$dir/fail.out" 'history recording failed' PRIVATEFAULT "$shell failed compaction"
  cmp -s "$log" "$dir/before" && [[ $(private_inode "$log") == "$inode" && ! -e $stage ]] ||
    fail "$shell changed the log or left a stage after a failed compaction"

  start_compactor
  cmp -s "$log" "$dir/before" && [[ $(private_inode "$log") == "$inode" ]] ||
    fail "$shell modified the original log while staging"
  lock_inode=$(private_inode "$lock")
  for file in "$log" "$lock"; do
    perl "$tmp/lock-contended" "$file" || fail "$shell compaction did not hold the $file lock"
  done

  for mode in show tendencies; do
    PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault HISTORY_FIXTURE_WAIT="$dir/$mode.wait" \
      history_cli "$dir" history "$mode" >"$dir/$mode.out" 2>"$dir/$mode.err" &
    if [[ $mode == show ]]; then reader_show=$!; else reader_tendencies=$!; fi
  done
  if ! await_file "$dir/show.wait" || ! await_file "$dir/tendencies.wait"; then
    fail "$shell history readers did not wait for the compactor's lock"
  fi
  [[ $(<"$dir/show.wait") == "$lock_inode" && $(<"$dir/tendencies.wait") == "$lock_inode" ]] ||
    fail "$shell history readers did not acquire the stable lock first"
  [[ ! -s $dir/show.out && ! -s $dir/tendencies.out ]] || fail "a reader exposed in-progress history"
  stop_compactor
  if ! wait "$reader_show" || ! wait "$reader_tendencies"; then
    fail "history readers failed after compactor death"
  fi
  reader_show='' reader_tendencies=''
  [[ -s $stage ]] || fail "$shell did not leave a stage to test reader isolation"
  cmp -s "$dir/show.out" "$dir/before" || fail "history show did not use the original complete log"
  [[ $(<"$dir/tendencies.out") == $'total=3\nfix=1\ngenerate=1\nrewrite=1' ]] ||
    fail "history tendencies counted in-progress records"
  [[ ! -s $dir/show.err && ! -s $dir/tendencies.err ]] || fail "history readers emitted recovery diagnostics"
  ! grep -Fq PRIVATEINTERRUPTED "$dir/interrupt.out" || fail "$shell exposed interrupted record text"

  (exec_history_writer "$shell" "$dir" record saved-004 "$dir/save.out") ||
    fail "$shell did not compact on the next save"
  [[ $(private_inode "$log") != "$inode" && $(private_inode "$lock") == "$lock_inode" ]] ||
    fail "$shell did not replace only the log inode"
  [[ $(private_mode "$log") == 600 && ! -e $stage && ! -e $backup && ! -e $owner &&
     $(wc -c <"$log") -le 410 ]] || fail "$shell failed mode check, cleanup or byte cap"
  [[ $(head -n 12 "$log") == "$(<"$dir/retain")" ]] || fail "$shell did not retain the newest old records"
  [[ $(grep -c '^id=' "$log") == 3 ]] || fail "$shell retained the wrong number of records"
  grep -Fxq 'candidate=saved-004-candidate' "$log" ||
    fail "$shell did not save the new candidate"

  # A complete log wins over even a matching backup, and an oversized record
  # must not evict anything.
  cp "$dir/before" "$backup"
  ln "$log" "$owner"
  [[ $(history_cli "$dir" history show) == "$(<"$log")" ]] || fail "history show did not prefer the complete log"
  [[ $(history_cli "$dir" history tendencies) == $'total=3\nfix=1\ngenerate=1\nrewrite=1' ]] ||
    fail "history tendencies omitted a retained record"
  cp "$log" "$dir/committed"
  (export LMLINE_HISTORY_MAX_BYTES=1
   exec_history_writer "$shell" "$dir" generate PRIVATEOVERSIZE "$dir/oversize.out") ||
    fail "$shell did not insert the oversized candidate"
  check_history_notice "$dir/oversize.out" 'history recording failed' PRIVATEOVERSIZE "$shell oversized record"
  cmp -s "$log" "$dir/committed" && [[ ! -e $backup && ! -e $owner ]] ||
    fail "$shell changed committed history on an oversized save"

  # Synthesize the old format: a torn log with a complete backup and a hard
  # link to the original inode. Readers use the backup, and a writer repairs it.
  cp "$dir/before" "$backup"
  ln "$log" "$owner"
  printf 'torn' >"$log"
  inode=$(private_inode "$log")
  [[ $(history_cli "$dir" history show) == "$(<"$dir/before")" &&
     $(history_cli "$dir" history tendencies) == $'total=3\nfix=1\ngenerate=1\nrewrite=1' ]] ||
    fail "$shell readers did not recover the owned legacy backup"
  (export LMLINE_HISTORY_MAX_BYTES=1024
   exec_history_writer "$shell" "$dir" record legacy-004 "$dir/legacy.out") ||
    fail "$shell writer did not recover the owned legacy backup"
  [[ $(private_inode "$log") == "$inode" && ! -e $backup && ! -e $owner &&
     $(head -n 18 "$log") == "$(<"$dir/before")" && $(grep -c '^id=' "$log") == 4 ]] &&
    grep -Fxq 'candidate=legacy-004-candidate' "$log" || fail "$shell did not restore and append"

  # Detach the owner link by replacing the log. Test the detached, unmarked,
  # and unsafe owned backup cases independently.
  cp "$dir/before" "$backup"
  ln "$log" "$owner"
  rm "$log"
  : >"$log"
  [[ -f $owner && ! $owner -ef $log ]] || fail "$shell did not replace the log inode"
  for kind in replaced legacy unsafe; do
    [[ $kind == replaced ]] || cp "$dir/before" "$backup"
    append_history_record "replacement-$kind" generate >"$dir/current-record"
    cat "$dir/current-record" >"$log"
    printf 'incomplete' >>"$log"
    if [[ $kind == unsafe ]]; then
      ln "$log" "$owner"
      chmod 644 "$backup"
    fi
    if (exec_history_writer "$shell" "$dir" record PRIVATEUNSAFE "$dir/unsafe.out"); then
      fail "$shell recovered a torn log from a $kind backup"
    fi
    cat "$dir/current-record" >"$dir/expected-torn"
    printf 'incomplete' >>"$dir/expected-torn"
    cmp -s "$log" "$dir/expected-torn" ||
      fail "$shell changed the torn replacement log with a $kind backup"
    for mode in show tendencies; do
      if [[ $kind == unsafe ]]; then
        if history_cli "$dir" history "$mode" >"$dir/unsafe-reader.out" 2>&1; then
          fail "history $mode accepted an unreadable owned backup"
        fi
        [[ ! -s $dir/unsafe-reader.out ]] || fail "history $mode reported an unsafe backup"
      elif [[ $mode == show ]]; then
        history_cli "$dir" history "$mode" >"$dir/unsafe-reader.out" ||
          fail "history show failed on a replacement log with a detached backup"
        [[ $(<"$dir/unsafe-reader.out") == "$(<"$dir/current-record")" ]] ||
          fail "history show did not report only the replacement record"
      else
        history_cli "$dir" history "$mode" >"$dir/unsafe-reader.out" ||
          fail "history tendencies failed on a replacement log with a detached backup"
        [[ $(<"$dir/unsafe-reader.out") == $'total=1\ngenerate=1' ]] ||
          fail "history tendencies counted a detached backup"
      fi
    done

    if [[ $kind == unsafe ]]; then
      # No writer is running. Remove the whole configured directory, including
      # the hidden recovery copy and its owner link, before the next writer.
      chmod 600 "$backup"
      rm -rf -- "$dir"
    else
      : >"$log"
      [[ -f $backup && -z $(history_cli "$dir" history show) &&
         $(history_cli "$dir" history tendencies) == total=0 ]] ||
        fail "$shell exposed a $kind backup for an empty log"
    fi
    (exec_history_writer "$shell" "$dir" record "fresh-$kind" "$tmp/fresh-$shell.out") ||
      fail "$shell did not save fresh history after $kind backup"
    [[ ! -e $backup && ! -e $owner && $(grep -c '^id=' "$log") == 1 ]] &&
      grep -Fxq "candidate=fresh-$kind-candidate" "$log" &&
      [[ $(history_cli "$dir" history show) == "$(<"$log")" &&
         $(history_cli "$dir" history tendencies) == $'total=1\ngenerate=1' ]] ||
      fail "$shell did not keep only fresh history after $kind backup"
  done
  ok "$shell publishes atomic compactions, recovers owned legacy backups, and starts fresh after deletion"
)

for shell in bash zsh; do
  if command -v "$shell" >/dev/null; then
    check_compaction "$shell"
  fi
done

# A legacy client may hold only the log inode lock. Replace that path while
# a current reader or writer is waiting and verify neither uses the old inode.
check_replaced_inode() (
  local mode=$1 dir=$tmp/wait-replaced-$1 holder='' waiter='' log inode parent=$BASHPID
  trap 'for pid in "$holder" "$waiter"; do
          [[ -z $pid ]] || { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
        done' EXIT
  mkdir -m 700 "$dir"
  log=$dir/suggestions.log
  append_history_record old-inode generate >"$dir/before"
  append_history_record new-inode fix >"$dir/replacement"
  append_history_record new-save rewrite >"$dir/input"
  cp "$dir/before" "$log"
  inode=$(private_inode "$log")
  perl "$tmp/lock-holder.pl" "$log" "$dir/ready" "$dir/holder.pid" "$parent" &
  holder=$!
  await_file "$dir/ready" || fail "$mode path-replacement fixture could not hold the log lock"
  PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault HISTORY_FIXTURE_WAIT="$dir/waiting" \
    perl "$repo_dir/lmline/history.pl" "$mode" "$dir" "$(wc -c <"$dir/input")" 4194304 \
    <"$dir/input" >"$dir/out" 2>"$dir/err" &
  waiter=$!
  await_file "$dir/waiting" && [[ $(<"$dir/waiting") == "$inode" ]] ||
    fail "$mode did not wait on the old inode"
  mv "$log" "$dir/old-log"
  cp "$dir/replacement" "$log"
  kill "$holder"
  wait "$holder" 2>/dev/null || true
  holder=''
  local status=0
  wait "$waiter" || status=$?
  waiter=''
  [[ $status == 2 && ! -s $dir/out && ! -s $dir/err ]] &&
    cmp -s "$dir/before" "$dir/old-log" && cmp -s "$dir/replacement" "$log" ||
    fail "$mode used a replaced log inode"
  ok "history $mode rejects a log replaced while waiting on the inode lock"
)
check_replaced_inode show
check_replaced_inode write
