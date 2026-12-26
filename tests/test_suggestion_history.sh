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

mkdir "$tmp/forget-cli"
{
  for id in one two three four five six seven eight nine; do
    append_history_record "$id" generate
  done
} >"$tmp/forget-cli/suggestions.log"
{
  for id in one two three four five six seven eight nine; do
    append_history_record "$id" generate
  done
} >"$tmp/forget-cli/all-before"
show_all=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$tmp/forget-cli" \
  "$repo_dir/lmline/lmline" history show --all) || fail "history show --all failed"
[[ $show_all == "$(<"$tmp/forget-cli/all-before")" ]] || fail "history show --all omitted a retained entry"
show_recent=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$tmp/forget-cli" \
  "$repo_dir/lmline/lmline" history show) || fail "history show failed in forget fixture"
[[ $show_recent == "$(tail -n 42 "$tmp/forget-cli/all-before")" ]] || fail "history show changed its seven-entry default"
forget_status=0
LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$tmp/forget-cli" \
  "$repo_dir/lmline/lmline" history forget one 'candidate text' >"$tmp/forget-cli/arity.out" 2>"$tmp/forget-cli/arity.err" || forget_status=$?
[[ $forget_status == 2 ]] || fail "history forget accepted extra command text"
[[ $(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$tmp/forget-cli" \
  "$repo_dir/lmline/lmline" history show --all) == "$(<"$tmp/forget-cli/all-before")" ]] || \
  fail "invalid forget arguments changed history"
forget_out=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$tmp/forget-cli" \
  "$repo_dir/lmline/lmline" history forget one) || fail "history forget failed"
[[ $forget_out == 'history entry forgotten' ]] || fail "history forget success output"
{
  for id in two three four five six seven eight nine; do
    append_history_record "$id" generate
  done
} >"$tmp/forget-cli/all-after"
show_all=$(LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$tmp/forget-cli" \
  "$repo_dir/lmline/lmline" history show --all) || fail "history show --all failed after forget"
[[ $show_all == "$(<"$tmp/forget-cli/all-after")" ]] || fail "history forget removed or reordered unrelated entries"
forget_status=0
LMLINE_CONFIG_DIR="$tmp/config" LMLINE_HISTORY_DIR="$tmp/forget-cli" \
  "$repo_dir/lmline/lmline" history forget one >"$tmp/forget-cli/stale.out" 2>"$tmp/forget-cli/stale.err" || forget_status=$?
[[ $forget_status == 1 && ! -s $tmp/forget-cli/stale.out && \
   $(<"$tmp/forget-cli/stale.err") == 'lmline: history ID was not found exactly once' ]] || \
  fail "history forget did not report a safe stale-ID error"
ok "history show --all exposes older IDs and the CLI forgets only the exact unique entry"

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

private_mode() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

private_inode() {
  stat -c %i "$1" 2>/dev/null || stat -f %i "$1" 2>/dev/null
}

await_file() {
  local file=$1 attempt
  # File-backed fixture startup can be slow on shared CI runners.
  for ((attempt=0; attempt<1200; ++attempt)); do
    [[ ! -e $file ]] || return 0
    sleep 0.025
  done
  return 1
}

# Exercise the real I/O with deterministic barriers and fault injection. Do
# not treat an observed failed or partial write as a retryable setup failure.
mkdir "$tmp/history-fault"
cat >"$tmp/history-fault/HistoryFault.pm" <<'PERL'
use Errno qw(ENOSPC);

BEGIN {
  *CORE::GLOBAL::select = sub { return 0; } if $ENV{HISTORY_SKIP_LOCK_BACKOFF};
}

sub signal_fixture {
  my ($path, $value) = @_;
  open(my $file, '>', "$path.tmp") or die 'fixture ready file';
  print {$file} ($value // $$), "\n" or die 'fixture ready write';
  close($file) or die 'fixture ready close';
  CORE::rename("$path.tmp", $path) or die 'fixture ready rename';
}

sub barrier {
  my $ready = $ENV{HISTORY_READY};
  signal_fixture($ready);
  if (my $caller = $ENV{HISTORY_CALLER}) {
    for (1 .. 1200) {
      last if getppid() != $caller;
      select undef, undef, undef, 0.025;
    }
    die 'fixture caller still running' if getppid() == $caller;
    signal_fixture("$ready.orphaned");
  }
  for (1 .. 1200) {
    return if -e "$ready.release";
    select undef, undef, undef, 0.025;
  }
  die 'fixture barrier expired';
}

my ($writes, $waiting, %io);
if ($ENV{HISTORY_IO}) {
  *CORE::GLOBAL::sysopen = sub { ++$io{opens}; CORE::sysopen($_[0], $_[1], $_[2], $_[3]); };
  *CORE::GLOBAL::stat = sub { ++$io{stats}; CORE::stat($_[0]); };
  *CORE::GLOBAL::lstat = sub { ++$io{stats}; CORE::lstat($_[0]); };
  *CORE::GLOBAL::opendir = sub { ++$io{dirs}; CORE::opendir($_[0], $_[1]); };
  *CORE::GLOBAL::sysread = sub { ++$io{reads}; CORE::sysread($_[0], $_[1], $_[2], $_[3]); };
}
END {
  if ($ENV{HISTORY_IO}) {
    open(my $counter, '>', $ENV{HISTORY_IO}) or die 'fixture I/O counts';
    print {$counter} join(' ', map { $io{$_} // 0 } qw(opens stats dirs reads written)), "\n";
    close($counter) or die 'fixture close I/O counts';
  }
}
*CORE::GLOBAL::syswrite = sub {
  if ($ENV{HISTORY_PRIVATE}) {
    my $dir = $ENV{LMLINE_HISTORY_DIR};
    die 'incorrect mode during history write' unless
      ((stat($dir))[2] & 07777) == 0700 &&
      ((stat("$dir/suggestions.log"))[2] & 07777) == 0600 &&
      ((stat($_[0]))[2] & 07777) == 0600;
  }
  if (++$writes == 1 && ($ENV{HISTORY_FAULT} // '') =~ /\A(?:write|partial)\z/) {
    return CORE::syswrite($_[0], $_[1], 17, $_[3]) if $ENV{HISTORY_FAULT} eq 'partial';
    $! = ENOSPC;
    return undef;
  }
  if ($writes == 2 && ($ENV{HISTORY_FAULT} // '') eq 'partial') {
    $! = ENOSPC;
    return undef;
  }
  my $n = CORE::syswrite($_[0], $_[1], $_[2], $_[3]);
  $io{written} += $n if $ENV{HISTORY_IO} && defined $n;
  if ($ENV{HISTORY_MEASURE} && defined $n) {
    open(my $counter, '>>', $ENV{HISTORY_MEASURE}) or die 'fixture byte count';
    print {$counter} "$n\n" or die 'fixture record byte count';
    close($counter) or die 'fixture close byte count';
  }
  return $n;
};

*CORE::GLOBAL::rename = sub {
  my $fault = $ENV{HISTORY_FAULT} // '';
  if ($_[0] =~ /\.root\.stage\z/ && $fault eq 'rename') {
    barrier() if $ENV{HISTORY_READY};
    $! = ENOSPC;
    return 0;
  }
  my $ok = CORE::rename($_[0], $_[1]);
  barrier() if $ok && $_[0] =~ /\.root\.stage\z/ && $fault eq 'committed';
  return $ok;
};

*CORE::GLOBAL::unlink = sub {
  my $ok = CORE::unlink(@_);
  barrier() if $ok && ($ENV{HISTORY_FAULT} // '') eq 'retiring' &&
    $_[0] =~ /\A(.*)\.seg\.[0-9]+\z/ && -e "$1.root";
  return $ok;
};

*CORE::GLOBAL::flock = sub {
  my $locked = CORE::flock($_[0], $_[1]);
  if (!$locked && $ENV{HISTORY_WAIT} && !$waiting++) {
    local $!;
    signal_fixture($ENV{HISTORY_WAIT}, (stat($_[0]))[1]);
  }
  return $locked;
};
1;
PERL

history_perl() {
  perl -- "$repo_dir/lmline/history.pl" "$@"
}

with_history_fault() {
  PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault "$@"
}

# BSD wc pads its count; on-disk fixtures need protocol digits only.
byte_count() {
  wc -c | tr -d '[:space:]'
}

save_fixture() {
  history_perl write "$1" "$(byte_count <"$2")" "${3-}" <"$2"
}

assert_history_all() {
  history_perl show-all "$1" | cmp -s "$2" - || fail "show-all did not match the $3 history"
}

assert_forget_status() {
  local status=0
  history_perl forget "$1" "$2" >"$1/forget.out" || status=$?
  [[ $status == "$3" && ! -s $1/forget.out ]] || fail "unexpected forget result for $2 (status $status)"
}

# Independently inspect committed bytes, including histories larger than show.
committed_history() {
  perl -e '
    use strict;
    use warnings;
    my $stem = "$ARGV[0]/.suggestions.log";
    open my $root, "<", "$stem.root" or die "fixture root open";
    <$root> eq "lmline-history-root-1\n" or die "fixture root header";
    my ($first, $last, $tail, $total, $slot) = split " ", <$root>;
    my $seen = 0;
    for (my $id = 0 + $first; $id <= $last; ++$id) {
      my $name = $id == $first && $slot ? "head.$slot" : "seg.$id";
      open my $part, "<", "$stem.$name" or die "fixture segment open";
      my $data = do { local $/; <$part> };
      if ($id == $last) { $data = substr($data, 0, $tail); }
      else { $data =~ s/\x00lmline-sealed\n\z// or die "fixture segment trailer"; }
      $seen += length $data;
      print $data;
    }
    die "fixture root byte total" unless $seen == $total;
  ' "$1"
}

cat >"$tmp/lock-contended" <<'LOCK_PROBE'
use Fcntl qw(:flock O_WRONLY);
sysopen(my $log, $ARGV[0], O_WRONLY) or exit 2;
exit 2 if flock($log, LOCK_EX | LOCK_NB);
exit($!{EWOULDBLOCK} || $!{EAGAIN} ? 0 : 2);
LOCK_PROBE

# Exceed common stdio buffers, and use both shells on the same store when
# available. The first writer pauses at the root commit boundary.
check_concurrent_records() (
  local shell=$1 other=$2 slow=$3 dir="$tmp/concurrent-$1-$3" locker='' n entry
  local -a pids=() pads flags writer_env
  trap 'for pid in "$locker" "${pids[@]}"; do
          [[ -z $pid ]] || { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
        done' EXIT
  mkdir -m 700 "$dir"
  printf -v entry '%8192s' ''
  entry=${entry// /x}
  pads=("$entry" "$entry" "$entry")
  if ((slow)); then pads[1]=SHORT pads[2]=SHORT; fi
  for n in 0 1 2; do
    if ((n == 1)); then shell=$other; fi
    flags=(-f -e -i)
    [[ $shell != bash ]] || flags=(--norc -e -i)
    if ((n == 0)); then
      writer_env=(HISTORY_FAULT=committed HISTORY_READY="$dir/pause")
    else
      writer_env=(HISTORY_WAIT="$dir/wait-$n")
    fi
    LMLINE_HISTORY_DIR="$dir" LMLINE_CONFIG_DIR="$dir-config" LMLINE_BIND_KEYS=0 \
      LMLINE_RECORD_SUGGESTIONS=1 \
      with_history_fault exec env "${writer_env[@]}" "$shell" "${flags[@]}" -c '
        source "$1/lmline/init.$2"
        if [[ $2 == bash ]]; then record=__lmline_record_suggestion; else record=__lmline_zsh_record_suggestion; fi
        "$record" generate "original $3-$4" "candidate $3-$4"
      ' _ "$repo_dir" "$shell" "$n" "${pads[n]}" >"$dir/writer-$n.out" 2>&1 &
    pids+=("$!")
    if ((n == 0)); then
      await_file "$dir/pause" || fail "first writer did not reach commit barrier"
      locker=$(<"$dir/pause")
    fi
  done
  local lock_inode
  lock_inode=$(private_inode "$dir/.suggestions.log.lock")
  for n in 1 2; do
    await_file "$dir/wait-$n" && [[ $(<"$dir/wait-$n") == "$lock_inode" ]] ||
      fail "concurrent writer did not contend on the stable lock"
  done
  if ((slow)); then sleep 2; fi
  : >"$dir/pause.release"
  for n in "${pids[@]}"; do wait "$n" || fail "concurrent writer failed"; done
  pids=() locker=''
  committed_history "$dir" >"$dir/committed" || fail "concurrent saves did not commit"
  local -a lines
  mapfile -t lines <"$dir/committed"
  [[ ${#lines[@]} == 18 && $(wc -l <"$dir/committed") -eq 18 ]] || fail "concurrent records were missing or torn"
  local -A seen=()
  local i original candidate
  for i in 0 6 12; do
    original=${lines[i+4]} candidate=${lines[i+5]}
    entry=${original#'original=original\ '}
    n=${entry%%-*}
    [[ $n =~ ^[012]$ && ! ${seen[$n]+yes} ]] || fail "duplicate or invalid concurrent writer record"
    seen[$n]=1
    [[ ${lines[i]} == id=?* && ${lines[i+1]} == timestamp=?* && ${lines[i+2]} == cwd=?* &&
       ${lines[i+3]} == mode=generate && $original == "original=original\ $n-${pads[n]}" &&
       $candidate == "candidate=candidate\ $n-${pads[n]}" ]] || fail "concurrent writer fields interleaved"
  done
  cmp -s "$dir/committed" <(history_perl show "$dir") || fail "concurrent history is not readable"
  ok "concurrent $1/$other writers preserve complete records (slow mixed sizes: $slow)"
)
for shell in bash zsh; do
  command -v "$shell" >/dev/null || continue
  other=bash
  if [[ $shell == bash ]] && command -v zsh >/dev/null; then other=zsh; fi
  check_concurrent_records "$shell" "$other" 0
  check_concurrent_records "$shell" "$other" 1
done

# Zsh must keep shell-quoted newlines and backslashes escaped in the record;
# reinterpreting them would add a stray physical line to the history log.
if command -v zsh >/dev/null; then
  escapes_dir=$tmp/escapes-zsh
  mkdir -m 700 "$escapes_dir"
  original=$'line1\nline2\\tail'
  escaped=$(zsh -f -c 'print -r -- ${(q)1}' _ "$original") ||
    fail "zsh quoting helper failed"
  LMLINE_CONFIG_DIR=$tmp/config-escapes-zsh LMLINE_HISTORY_DIR=$escapes_dir LMLINE_BIND_KEYS=0 \
    LMLINE_RECORD_SUGGESTIONS=1 \
    zsh -f -e -i -c 'source "$1/lmline/init.zsh"; __lmline_zsh_record_suggestion generate "$2" "$3"' \
    _ "$repo_dir" "$original" candidate-plain >"$tmp/escapes-zsh.out" 2>&1 ||
    fail "zsh escaped suggestion writer failed"
  mapfile -t escaped_lines < <(committed_history "$escapes_dir")
  [[ ${#escaped_lines[@]} == 6 ]] ||
    fail "zsh suggestion record has ${#escaped_lines[@]} lines, expected 6"
  [[ ${escaped_lines[4]} == "original=$escaped" ]] ||
    fail "zsh suggestion record lost its escaped newline or backslash"
  [[ ${escaped_lines[5]} == candidate=candidate-plain ]] ||
    fail "zsh suggestion record misplaced the candidate"
  ok "zsh keeps escaped newlines and backslashes in one suggestion record"
fi

# Check mode on the actual recorder's file descriptor before each write.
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

private_record() {
  local shell=$1 history_dir=$2 record_suggestions=${3-} expected_status=${4:-0} status=0
  local flags=(-f -e -i)
  local -a record_env
  [[ $shell != bash ]] || flags=(--norc -e -i)
  if (( $# >= 3 )); then
    record_env=(LMLINE_RECORD_SUGGESTIONS="$record_suggestions")
  else
    record_env=(-u LMLINE_RECORD_SUGGESTIONS)
  fi
  env "${record_env[@]}" PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault HISTORY_PRIVATE=1 \
    LMLINE_CONFIG_DIR="$tmp/config-private-$shell" LMLINE_HISTORY_DIR="$history_dir" LMLINE_BIND_KEYS=0 \
    "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/private-writer" "$repo_dir" "$shell" \
    >"$tmp/private-$shell.out" 2>&1 || status=$?
  [[ $status == "$expected_status" ]] ||
    fail "$shell private suggestion writer returned $status; expected $expected_status"
}

original_apply_record() {
  local shell=$1 history_dir=$2
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault HISTORY_PRIVATE=1 \
    LMLINE_CONFIG_DIR="$tmp/config-original-$shell" LMLINE_HISTORY_DIR="$history_dir" LMLINE_BIND_KEYS=0 \
    LMLINE_RECORD_SUGGESTIONS=1 \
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
  private_record "$shell" "$history_dir" 1
  grep -q '^candidate=candidate-private$' <(committed_history "$history_dir") ||
    fail "$shell did not record after tightening a loose log"
  [[ $(private_mode "$history_dir/suggestions.log") == 600 ]] ||
    fail "$shell left the suggestion log world-writable"
  ok "$shell tightens a loose suggestion log before recording"

  # Keeping the original in rewrite mode still accepts a candidate, so both
  # frontends must record it. Bash used to return early without recording.
  original_dir="$tmp/original-log-$shell"
  mkdir -m 700 "$original_dir"
  original_apply_record "$shell" "$original_dir"
  original_log="$tmp/original-committed-$shell"
  committed_history "$original_dir" >"$original_log" || fail "$shell did not commit kept-original rewrite"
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
  (cd "$tmp" && private_record "$shell" "$dash_dir" 1) ||
    fail "$shell private writer failed in dash-leading history directory"
  grep -q '^candidate=candidate-private$' <(committed_history "$tmp/$dash_dir") ||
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
  private_record "$shell" "$ancestor_link/history" 1
  grep -q '^candidate=candidate-private$' <(committed_history "$ancestor_real/history") ||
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

# Recording is opt-in and must be exact: only 1 records. Truly unset defaults
# off, and empty, false, 00, or any other non-1 value also stay off.
for shell in bash zsh; do
  if ! command -v "$shell" >/dev/null; then
    printf 'skip - %s suggestion history opt-in (shell unavailable)\n' "$shell"
    continue
  fi

  history_dir="$tmp/opt-in-default-$shell"
  mkdir -m 700 "$history_dir"
  private_record "$shell" "$history_dir"
  [[ ! -e "$history_dir/suggestions.log" ]] ||
    fail "$shell recorded a suggestion with LMLINE_RECORD_SUGGESTIONS unset"
  ok "$shell skips suggestion history by default when recording is unset"

  history_dir="$tmp/opt-in-enabled-$shell"
  mkdir -m 700 "$history_dir"
  private_record "$shell" "$history_dir" 1
  grep -q '^candidate=candidate-private$' <(committed_history "$history_dir") ||
    fail "$shell did not record for LMLINE_RECORD_SUGGESTIONS=1"
  ok "$shell records suggestion history when LMLINE_RECORD_SUGGESTIONS=1"

  for value in '' 0 false 00; do
    history_dir="$tmp/opt-in-disabled-$shell-${value:-empty}"
    mkdir -m 700 "$history_dir"
    private_record "$shell" "$history_dir" "$value"
    [[ ! -e "$history_dir/suggestions.log" ]] ||
      fail "$shell recorded a suggestion for LMLINE_RECORD_SUGGESTIONS='$value'"
  done
  ok "$shell keeps suggestion history off unless the opt-in is exactly 1"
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
if [[ $3 == record-twice ]]; then
  if [[ $2 == bash ]]; then
    date() { printf fixed-date; }
    __lmline_record_suggestion generate "$original" "$candidate" || exit $?
    first_id=$__LMLINE_LAST_SUGGESTION_ID
    __lmline_record_suggestion generate "$original-two" "$candidate-two" || exit $?
    second_id=$__LMLINE_LAST_SUGGESTION_ID
  else
    date() { print -r -- fixed-date; }
    __lmline_zsh_record_suggestion generate "$original" "$candidate" || exit $?
    first_id=$__LMLINE_ZSH_LAST_SUGGESTION_ID
    __lmline_zsh_record_suggestion generate "$original-two" "$candidate-two" || exit $?
    second_id=$__LMLINE_ZSH_LAST_SUGGESTION_ID
  fi
  [[ $first_id != "$second_id" ]] || exit 8
  exit 0
fi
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
  __lmline_load_runtime || exit 1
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
  local shell=$1 dir=$2 branch=$3 marker=$4 output=$5
  local flags=(-f -e -i)
  [[ $shell != bash ]] || flags=(--norc -e -i)
  LMLINE_CONFIG_DIR="$dir-config" LMLINE_HISTORY_DIR="$dir" LMLINE_BIND_KEYS=0 \
    LMLINE_RECORD_SUGGESTIONS=1 LMLINE_SPINNER=0 LMLINE_STATUS_MODE=inline \
    exec "$shell" "${flags[@]}" -c 'source "$@"' _ "$tmp/history-writer" "$repo_dir" \
      "$shell" "$branch" "$marker" >"$output" 2>&1
}

for shell in bash zsh; do
  command -v "$shell" >/dev/null || continue
  id_dir="$tmp/id-sequence-$shell"
  mkdir -m 700 "$id_dir"
  (exec_history_writer "$shell" "$id_dir" record-twice id-sequence-日本 "$tmp/id-sequence-$shell.out") ||
    fail "$shell generated duplicate IDs for two same-second records"
  committed_history "$id_dir" >"$tmp/id-sequence-$shell.records" ||
    fail "$shell did not commit same-second records"
  first_id=$(sed -n '1s/^id=//p' "$tmp/id-sequence-$shell.records")
  second_id=$(sed -n '7s/^id=//p' "$tmp/id-sequence-$shell.records")
  [[ -n $first_id && -n $second_id && $first_id != "$second_id" ]] ||
    fail "$shell stored duplicate IDs for two same-second records"
done
ok 'Bash and zsh suggestion IDs distinguish same-second records from one process'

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


mkdir "$tmp/no-fcntl"
printf '%s\n' 'die "Fcntl unavailable in fixture";' >"$tmp/no-fcntl/Fcntl.pm"

check_orphaned_append() (
  local shell=$1 dir=$tmp/orphaned-$1 caller='' locker=''
  trap 'for pid in "$caller" "$locker"; do
          [[ -z $pid ]] || { kill -KILL "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
        done' EXIT
  mkdir -m 700 "$dir"
  (
    HISTORY_FAULT=rename HISTORY_READY="$dir/ready" HISTORY_CALLER=$BASHPID \
      with_history_fault exec_history_writer "$shell" "$dir" record orphan "$dir/orphan.out"
  ) &
  caller=$!
  await_file "$dir/ready" || fail "$shell append did not reach the commit barrier"
  locker=$(<"$dir/ready")
  [[ $locker =~ ^[1-9][0-9]*$ && $locker != "$caller" ]] || fail "$shell has no separate history helper"
  kill -KILL "$caller"
  wait "$caller" 2>/dev/null || true
  caller=''
  await_file "$dir/ready.orphaned" || fail "$shell history helper did not survive its caller"
  for file in suggestions.log .suggestions.log.lock; do
    perl "$tmp/lock-contended" "$dir/$file" || fail "$shell orphaned append lost the $file lock"
  done
  [[ ! -e $dir/.suggestions.log.root ]] || fail "orphaned append became visible before commit"
  kill -KILL "$locker"
  locker=''
  (exec_history_writer "$shell" "$dir" record successor "$dir/successor.out") ||
    fail "$shell could not append after the orphaned helper was killed"
  if ! [[ $(history_perl tendencies "$dir") == $'total=1\ngenerate=1' ]] ||
     ! grep -Fxq candidate=successor-candidate <(history_perl show "$dir"); then
    fail "$shell exposed the orphaned uncommitted append"
  fi
  ok "$shell history helper retains both locks after its caller dies"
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
  (HISTORY_SKIP_LOCK_BACKOFF=1 with_history_fault \
    exec_history_writer "$shell" "$dir" "$branch" TIMEOUTSECRET "$dir/widget.out") ||
    fail "$shell widget did not keep the inserted line after contention"
  check_history_notice "$dir/widget.out" 'history lock timed out' TIMEOUTSECRET "$shell widget"
  [[ ! -s $dir/suggestions.log ]] || fail "$shell wrote to the log while its kernel lock was held"
  ok "$shell widget reports a history timeout without exposing text"

  kill -KILL "$holder" || fail "$shell timeout holder was no longer alive"
  wait "$holder" 2>/dev/null || true
  holder=
  (exec_history_writer "$shell" "$dir" record recovered "$dir/recovered.out") ||
    fail "$shell could not append after the kernel lock holder died"
  grep -Fxq 'candidate=recovered-candidate' <(committed_history "$dir") ||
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

  # A segment write failure is not a lock timeout.
  status=0
  (HISTORY_FAULT='write' with_history_fault \
    exec_history_writer "$shell" "$dir" record APPENDSECRET "$dir/direct.out") || status=$?
  [[ $status == 2 ]] || fail "$shell failed append returned $status; expected 2"
  ! grep -Fq APPENDSECRET "$dir/direct.out" || fail "$shell leaked failed append data"
  for branch in rewrite normal; do
    (HISTORY_FAULT='write' with_history_fault \
      exec_history_writer "$shell" "$dir" "$branch" APPENDSECRET "$dir/widget.out") ||
      fail "$shell $branch widget did not keep the inserted line after an append failure"
    check_history_notice "$dir/widget.out" 'history recording failed' APPENDSECRET "$shell $branch widget"
  done
  [[ ! -s $dir/suggestions.log && ! -e $dir/.suggestions.log.root ]] || fail "$shell committed a failed append"
  ok "$shell widgets report append failures without exposing text"

  status=0
  # This fixture intentionally changes Perl module search only in its child shell.
  (PERL5LIB="$tmp/no-fcntl${PERL5LIB:+:$PERL5LIB}" \
    exec_history_writer "$shell" "$dir" record LOCKSECRET "$dir/no-fcntl.out") || status=$?
  [[ $status == 2 && ! -s $dir/suggestions.log ]] || fail "$shell did not fail closed without Fcntl"
  ! grep -Fq LOCKSECRET "$dir/no-fcntl.out" || fail "$shell leaked data when Fcntl was unavailable"
  ok "$shell fails closed without Fcntl"
done

# Keep genuine kernel lock contention in both shells, but skip only the
# retry delay: timeout reporting and recovery matter, not a 30-second wait.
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
  '000410:410' '999999999999999:999999999999999' '1000000000000000:4194304'; do
  value=${pair%:*}
  expected=${pair#*:}
  described=$(LMLINE_HISTORY_MAX_BYTES=$value history_cli "$tmp" config describe LMLINE_HISTORY_MAX_BYTES) ||
    fail "could not describe history limit"
  grep -Fxq 'default=4194304' <<<"$described" || fail "history limit default not shown"
  grep -Fxq "value=$expected" <<<"$described" || fail "wrong effective history limit"
done
ok "the history limit accepts supported positive decimal bytes and defaults outside its format range"

# Create an exact-size record without a trailing extra newline.
sized_record() {
  local id=$1 size=$2 prefix padding
  printf -v prefix 'id=%s\ntimestamp=test-time\ncwd=/work\nmode=generate\noriginal=original-%s\ncandidate=' "$id" "$id"
  ((size > ${#prefix})) || fail 'fixture record size is too small'
  printf -v padding '%*s' "$((size - ${#prefix} - 1))" ''
  printf '%s%s\n' "$prefix" "${padding// /x}"
}

check_index_upgrade() (
  local dir=$tmp/index-upgrade stem=$tmp/index-upgrade/.suggestions.log
  mkdir -m 700 "$dir"
  : >"$dir/suggestions.log"
  append_history_record indexed fix >"$dir/before"
  cp "$dir/before" "$stem.seg.1"
  printf 'lmline-history-v1\n1 %s\n' "$(byte_count <"$stem.seg.1")" >"$stem.index"
  append_history_record unpublished rewrite >>"$stem.seg.1"
  if ! cmp "$dir/before" <(history_cli "$dir" history show); then
    fail 'history show did not use the committed prefix of the old index'
  fi
  if [[ $(history_cli "$dir" history tendencies) != $'total=1\nfix=1' || -e $stem.root ]]; then
    fail 'history tendencies did not use the committed prefix of the old index'
  fi
  local lock_inode log_inode
  lock_inode=$(private_inode "$stem.lock")
  log_inode=$(private_inode "$dir/suggestions.log")
  append_history_record first generate >"$dir/input"
  save_fixture "$dir" "$dir/input" || fail 'could not upgrade indexed history'
  cat "$dir/before" "$dir/input" >"$dir/expected"
  if ! cmp "$dir/expected" <(committed_history "$dir"); then
    fail 'indexed upgrade lost a committed record or included an uncommitted record'
  fi
  if [[ $(history_cli "$dir" history tendencies) != $'total=2\nfix=1\ngenerate=1' ]]; then
    fail 'indexed upgrade lost a committed record or included an uncommitted record'
  fi
  [[ ! -e $stem.index && ! -e $stem.seg.1 && ! -e $stem.upgrade && ! -s $dir/suggestions.log &&
     $(private_inode "$stem.lock") == "$lock_inode" && $(private_inode "$dir/suggestions.log") == "$log_inode" &&
     $(private_mode "$stem.root") == 600 && $(private_mode "$stem.seg.2") == 600 ]] ||
    fail 'indexed upgrade did not clean up privately without replacing the locks'
  ok 'an empty legacy log reads and then upgrades the committed index without losing history'
)
check_index_upgrade

check_index_upgrade_restart() (
  local dir=$tmp/index-restart stem=$tmp/index-restart/.suggestions.log writer='' id fault remaining
  trap '[[ -z $writer ]] || { kill -KILL "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true; }' EXIT
  mkdir -m 700 "$dir"
  : >"$dir/suggestions.log"
  sized_record oldest 9000 >"$stem.seg.9"
  { sized_record expired 6000; sized_record kept 6000; } >"$stem.seg.4"
  sized_record latest 9000 >"$stem.seg.1"
  sized_record orphan 9000 >"$stem.seg.300"
  printf 'abandoned index publication' >"$stem.index.stage"
  printf 'lmline-history-v1\n9 9000\n4 12000\n1 9000\n' >"$stem.index"
  cat "$stem.seg.9" "$stem.seg.4" "$stem.seg.1" >"$dir/before"
  sized_record staged 6000 >"$dir/input"
  for fault in rename retiring; do
    HISTORY_FAULT=$fault HISTORY_READY="$dir/$fault" with_history_fault \
      exec perl "$repo_dir/lmline/history.pl" write "$dir" 6000 22000 <"$dir/input" &
    writer=$!
    await_file "$dir/$fault" || fail "could not pause indexed upgrade ($fault)"
    if [[ $fault == rename ]]; then
      if [[ -e $stem.root || ! -s $stem.root.stage || ! -s $stem.upgrade ||
            ! -s $stem.seg.300 || ! -s $stem.index.stage ]]; then
        fail 'indexed upgrade did not preserve its pre-publication stages'
      fi
      if ! cat "$stem.seg.9" "$stem.seg.4" "$stem.seg.1" | cmp -s "$dir/before" -; then
        fail 'indexed upgrade changed old data before publication'
      fi
    else
      remaining=0
      for id in 9 4 1 300; do if [[ -e $stem.seg.$id ]]; then remaining=$((remaining + 1)); fi; done
      [[ -s $stem.root && -s $stem.upgrade && -s $stem.index && $remaining -eq 3 ]] ||
        fail 'interrupted retirement did not preserve enough metadata for retry'
    fi
    kill -KILL "$writer"
    wait "$writer" 2>/dev/null && fail 'interrupted indexed writer reported success'
    writer=''
    if [[ $fault == rename ]]; then
      cmp "$dir/before" <(history_cli "$dir" history show) || fail 'pre-commit indexed restart hid old records'
      sized_record committed 6000 >"$dir/input"
    fi
  done
  { sized_record kept 6000; sized_record latest 9000; cat "$dir/input"; } >"$dir/expected"
  if ! cmp "$dir/expected" <(history_cli "$dir" history show); then
    fail 'published root did not retain the newest suffix in index order'
  fi
  if ! cmp "$dir/expected" <(committed_history "$dir"); then
    fail 'published root did not retain the newest suffix in index order'
  fi
  sized_record next 500 >"$dir/input"
  save_fixture "$dir" "$dir/input" 22000 || fail 'could not append after interrupted index retirement'
  cat "$dir/input" >>"$dir/expected"
  cmp "$dir/expected" <(committed_history "$dir") || fail 'restarting index cleanup changed committed records'
  for id in 9 4 1 300; do [[ ! -e $stem.seg.$id ]] || fail 'old segments survived retirement'; done
  [[ ! -e $stem.index && ! -e $stem.index.stage && ! -e $stem.upgrade ]] || fail 'index retirement was not retried'
  ok 'indexed upgrade retains a capped suffix in index order and restarts before publish or during retirement'
)
check_index_upgrade_restart

check_invalid_index() (
  local dir=$tmp/index-invalid stem=$tmp/index-invalid/.suggestions.log kind size
  mkdir -m 700 "$dir"
  append_history_record fallback generate >"$dir/suggestions.log"
  append_history_record sample fix >"$dir/before"
  size=$(byte_count <"$dir/before")
  for kind in duplicate short malformed unsafe; do
    cp "$dir/before" "$stem.seg.1"
    printf 'lmline-history-v1\n1 %s\n' "$size" >"$stem.index"
    case $kind in
      duplicate) printf '1 %s\n' "$size" >>"$stem.index" ;;
      short) printf 'lmline-history-v1\n1 %s\n' "$((size + 1))" >"$stem.index" ;;
      malformed) printf 'bad framing\n' >>"$stem.seg.1"
                 printf 'lmline-history-v1\n1 %s\n' "$(byte_count <"$stem.seg.1")" >"$stem.index" ;;
      unsafe) rm "$stem.seg.1"; ln -s "$dir/before" "$stem.seg.1" ;;
    esac
    cp "$stem.index" "$dir/index"
    cp "$stem.seg.1" "$dir/segment"
    if ! history_cli "$dir" history show >"$dir/out" 2>"$dir/show.err"; then
      : # Either a nonzero failure or empty fail-closed output is acceptable.
    fi
    if [[ -s $dir/out ]]; then
      fail "history reader exposed data through an invalid old index ($kind)"
    fi
    if save_fixture "$dir" "$dir/before" "$size"; then
      fail "writer accepted an invalid old index ($kind)"
    fi
    if [[ -e $stem.root || -e $stem.upgrade ]]; then
      fail "invalid old index changed publication state ($kind)"
    fi
    if ! cmp "$dir/index" "$stem.index"; then
      fail "invalid old index changed its manifest ($kind)"
    fi
    if ! cmp "$dir/segment" "$stem.seg.1"; then
      fail "invalid old index changed its segment ($kind)"
    fi
    if [[ ! -s $dir/suggestions.log ]]; then
      fail "invalid old index changed the legacy log ($kind)"
    fi
    rm "$stem.seg.1"
  done
  ok 'invalid old index or segment metadata fails closed even when no old record fits the cap'
)
check_invalid_index

check_segment_transaction() (
  local dir=$tmp/segment-transaction writer='' reader_show='' reader_tendencies='' size i old_head
  trap 'for pid in "$writer" "$reader_show" "$reader_tendencies"; do
          [[ -z $pid ]] || { kill -KILL "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
        done' EXIT
  mkdir -m 700 "$dir"
  local stem=$dir/.suggestions.log root=$dir/.suggestions.log.root
  for i in {1..5}; do
    sized_record "$i" 4000 >"$dir/input"
    save_fixture "$dir" "$dir/input" 20000 || fail 'could not fill the segmented store'
  done
  cp "$root" "$dir/old-root"
  old_head=$stem.seg.1
  [[ $(byte_count <"$old_head") -eq 16015 ]] || fail 'expected one full head and a shorter tail'
  cp "$old_head" "$dir/old-head"
  history_cli "$dir" history show >"$dir/before" || fail 'could not read seeded segments'
  sized_record new 500 >"$dir/input"
  size=$(byte_count <"$dir/input")
  if HISTORY_FAULT=partial with_history_fault save_fixture "$dir" "$dir/input" 20000; then
    fail 'partial head staging reported a successful save'
  fi
  if ! cmp "$root" "$dir/old-root" || ! cmp "$old_head" "$dir/old-head" ||
     ! cmp "$dir/before" <(history_perl show "$dir"); then
    fail 'failed staging changed committed history'
  fi

  # The input gate must refuse even a record with all fields but no final LF.
  head -c "$((size - 1))" "$dir/input" >"$dir/no-lf"
  if save_fixture "$dir" "$dir/no-lf" 20000; then fail 'writer accepted an unterminated record'; fi
  cmp "$dir/before" <(history_perl show "$dir") || fail 'unterminated input changed history'

  # A failure at rename has staged a trimmed head and appended a whole
  # uncommitted record to the old tail. Hold both readers at the stable lock.
  HISTORY_FAULT=rename HISTORY_READY="$dir/pause" with_history_fault \
    exec perl "$repo_dir/lmline/history.pl" write "$dir" "$size" 20000 <"$dir/input" &
  writer=$!
  await_file "$dir/pause" || fail 'could not pause before root publication'
  [[ $(private_mode "$root.stage") == 600 && $(private_mode "$stem.lock") == 600 ]] ||
    fail 'staged root or stable lock is not private'
  local staged_head=$stem.head.1
  [[ $(byte_count <"$staged_head") -eq 12015 && $(private_mode "$staged_head") == 600 ]] ||
    fail 'head trimming did not create a new private segment'
  cmp "$root" "$dir/old-root" || fail 'staging changed the committed root'
  cmp "$old_head" "$dir/old-head" || fail 'staging changed the original head segment'
  size=4000
  local tail_file=$stem.seg.2 lock_inode
  [[ $(byte_count <"$tail_file") -eq $((size + 500)) ]] || fail 'expected a complete uncommitted append'
  lock_inode=$(private_inode "$stem.lock")
  HISTORY_WAIT="$dir/show.wait" with_history_fault history_cli "$dir" history show >"$dir/show" 2>"$dir/show.err" &
  reader_show=$!
  HISTORY_WAIT="$dir/tendencies.wait" with_history_fault history_cli "$dir" history tendencies >"$dir/tendencies" 2>"$dir/tendencies.err" &
  reader_tendencies=$!
  for i in show tendencies; do
    await_file "$dir/$i.wait" && [[ $(<"$dir/$i.wait") == "$lock_inode" && ! -s $dir/$i ]] ||
      fail "history $i did not wait on the stable lock first"
  done
  kill -KILL "$writer"
  wait "$writer" 2>/dev/null && fail 'killed writer reported success'
  writer=''
  if ! wait "$reader_show" || ! wait "$reader_tendencies"; then
    fail 'readers failed after writer death'
  fi
  reader_show='' reader_tendencies=''
  [[ -s $root.stage && -s $staged_head && ! -s $dir/show.err && ! -s $dir/tendencies.err ]] ||
    fail 'expected an ignored staged root and segment, with silent readers'
  cmp "$dir/show" "$dir/before" && [[ $(<"$dir/tendencies") == $'total=5\ngenerate=5' ]] ||
    fail 'history readers exposed part of an uncommitted write'

  # The next writer must discard a short/torn append, too. A failed root
  # rename must return failure with the same committed bytes as before.
  if HISTORY_FAULT=partial with_history_fault save_fixture "$dir" "$dir/input" 24000; then
    fail 'partial tail append reported success'
  fi
  [[ $(byte_count <"$tail_file") -eq $((size + 17)) && ! -e $root.stage && ! -e $staged_head ]] ||
    fail 'writer did not prune the staged data and replace the complete uncommitted tail'
  cmp "$dir/before" <(history_perl show "$dir") || fail 'reader exposed a torn segment tail'
  if HISTORY_FAULT=rename with_history_fault save_fixture "$dir" "$dir/input" 20000; then
    fail 'failed root rename reported success'
  fi
  cmp "$dir/before" <(history_perl show "$dir") || fail 'failed root rename changed history'

  size=$(byte_count <"$dir/input")
  HISTORY_FAULT=committed HISTORY_READY="$dir/after" with_history_fault \
    exec perl "$repo_dir/lmline/history.pl" write "$dir" "$size" 20000 <"$dir/input" &
  writer=$!
  await_file "$dir/after" || fail 'could not pause after root publication'
  [[ -e $old_head && ! -e $root.stage && $(private_inode "$stem.lock") == "$lock_inode" ]] ||
    fail 'retired segment did not survive until root commit or stable lock changed'
  kill -KILL "$writer"
  wait "$writer" 2>/dev/null && fail 'killed writer reported success'
  writer=''
  { tail -c +4001 "$dir/before"; cat "$dir/input"; } >"$dir/expected"
  cmp "$dir/expected" <(history_perl show "$dir") || fail 'post-commit interruption changed retention'
  # Also verify oversized saves do not evict data, but still finish cleanup.
  if save_fixture "$dir" "$dir/input" 1; then fail 'saved an oversized record'; fi
  [[ ! -e $old_head ]] || fail 'interrupted cleanup left the retired segment'
  cmp "$dir/expected" <(committed_history "$dir") ||
    fail 'oversized save evicted committed history'
  ok 'segment staging and root commit isolate readers and recover torn tails and interrupted cleanup'
)
check_segment_transaction

# Do not retire the original head when the committed alternate head is unsafe.
check_active_head_validation() (
  local dir=$tmp/active-head writer='' i
  trap '[[ -z $writer ]] || { kill -KILL "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true; }' EXIT
  mkdir -m 700 "$dir"
  for i in {1..5}; do
    sized_record "$i" 4000 >"$dir/input"
    save_fixture "$dir" "$dir/input" 20000 || fail 'could not seed active-head validation fixture'
  done
  sized_record trim 500 >"$dir/input"
  HISTORY_FAULT=committed HISTORY_READY="$dir/committed" with_history_fault \
    exec perl "$repo_dir/lmline/history.pl" write "$dir" "$(byte_count <"$dir/input")" 20000 <"$dir/input" &
  writer=$!
  await_file "$dir/committed" || fail 'could not pause after active-head root commit'
  [[ -s $dir/.suggestions.log.head.1 && -s $dir/.suggestions.log.seg.1 ]] ||
    fail 'expected the retired original head to remain before cleanup'
  kill -KILL "$writer"
  wait "$writer" 2>/dev/null || true
  writer=''
  chmod 644 "$dir/.suggestions.log.head.1"
  if save_fixture "$dir" "$dir/input" 20000; then
    fail 'writer accepted an unsafe committed head'
  fi
  [[ -e $dir/.suggestions.log.seg.1 ]] || fail 'writer deleted the original head before validating its replacement'
  ok 'writer validates a committed alternate head before deleting its original'
)
check_active_head_validation

# Rollover seals the old tail and stages a new numbered file. Both must be
# invisible prior to publication, including a multi-file first migration.
check_rollover_recovery() (
  local dir=$tmp/rollover-recovery i stem=$tmp/rollover-recovery/.suggestions.log
  mkdir -m 700 "$dir"
  for i in {1..8}; do sized_record "$i" 9000; done >"$dir/suggestions.log"
  cp "$dir/suggestions.log" "$dir/legacy"
  sized_record 9 9000 >"$dir/input"
  if HISTORY_FAULT=rename with_history_fault save_fixture "$dir" "$dir/input"; then fail 'failed migration published a root'; fi
  if ! [[ ! -e $stem.root && -s $stem.seg.9 && -s $stem.root.stage ]] ||
     ! cmp "$dir/legacy" "$dir/suggestions.log"; then
    fail 'migration did not leave just uncommitted segments'
  fi
  if save_fixture "$dir" "$dir/input" 1; then fail 'oversized migration was saved'; fi
  if ! [[ ! -e $stem.seg.1 && ! -e $stem.seg.9 && ! -e $stem.root.stage ]] ||
     ! cmp "$dir/legacy" "$dir/suggestions.log"; then
    fail 'writer did not clear abandoned migration stages'
  fi
  save_fixture "$dir" "$dir/input" || fail 'migration failed after stage cleanup'
  cp "$stem.root" "$dir/root-before"
  history_perl show "$dir" >"$dir/recent" || fail 'could not read migrated segments'

  sized_record uncommitted 9000 >"$dir/input"
  if HISTORY_FAULT=rename with_history_fault save_fixture "$dir" "$dir/input"; then fail 'failed rollover published a root'; fi
  if ! [[ $(byte_count <"$stem.seg.9") -eq 9015 && -s $stem.seg.10 ]] ||
     ! cmp "$dir/root-before" "$stem.root" || ! cmp "$dir/recent" <(history_perl show "$dir"); then
    fail 'failed rollover exposed a new segment or a seal'
  fi
  sized_record committed 500 >"$dir/input"
  save_fixture "$dir" "$dir/input" || fail 'could not append after interrupted rollover'
  [[ ! -e $stem.seg.10 && $(byte_count <"$stem.seg.9") -eq 9500 ]] || fail 'interrupted rollover left physical stages'
  { cat "$dir/legacy"; sized_record 9 9000; cat "$dir/input"; } >"$dir/expected"
  cmp "$dir/expected" <(committed_history "$dir") || fail 'rollover recovery changed committed records'

  # Removing the seal from an older segment leaves a complete record, but
  # not a valid segment. Recent show must not touch it; full reads and
  # retention that reaches it must not proceed.
  history_perl show "$dir" >"$dir/recent" || fail 'could not read committed rollover'
  sized_record 1 9000 >"$stem.seg.1"
  cmp "$dir/recent" <(history_perl show "$dir") || fail 'recent show touched an older sealed segment'
  if history_perl tendencies "$dir" >"$dir/out" || [[ -s $dir/out ]]; then
    fail 'full scan read history through a truncated sealed segment'
  fi
  if save_fixture "$dir" "$dir/input" 500; then fail 'retention accepted a truncated sealed segment'; fi
  ok 'migration and rollover recover staged segments; only operations that reach an old segment validate it'
)
check_rollover_recovery

# Test every save against an independent suffix calculation, with exact fits,
# changing caps, rollover, partial trimming, and records larger than a segment.
check_exact_cap() (
  local dir=$tmp/exact-cap i total cap size used j
  local -a sizes=( 8200 7000 769 16384 100 20001 731 15980 302 9000 31001 512 260 4096 181 133 172 )
  local -a caps=( 60000 60000 60000 60000 32353 36385 36385 37000 37000 40000 40000 35500 35500 35500 35500 35500 35500 )
  mkdir -m 700 "$dir"
  local first=0
  for i in "${!sizes[@]}"; do
    size=${sizes[i]} cap=${caps[i]}
    sized_record "$i" "$size" >"$dir/record-$i"
    save_fixture "$dir" "$dir/record-$i" "$cap" || fail 'mixed-size save failed'
    used=0
    for ((j=i; j>=first; --j)); do
      total=$((used + sizes[j]))
      ((total <= cap)) || break
      used=$total
    done
    first=$((j + 1))
    : >"$dir/expected"
    for ((j=first; j<=i; ++j)); do cat "$dir/record-$j" >>"$dir/expected"; done
    cmp "$dir/expected" <(committed_history "$dir") || fail 'did not keep the exact newest fitting suffix'
    [[ $(history_perl tendencies "$dir") == "$(printf 'total=%d\ngenerate=%d' "$((i-first+1))" "$((i-first+1))")" ]] ||
      fail 'mixed-size tendencies disagreed with retention'
    tail -n 42 "$dir/expected" >"$dir/expected-show"
    cmp "$dir/expected-show" <(history_perl show "$dir") || fail 'history show crossed a committed record boundary'
  done
  ok 'exact newest-complete-record byte retention across mixed sizes and segment boundaries'
)
check_exact_cap

check_write_volume() (
  local dir=$tmp/write-volume i root=$tmp/write-volume/.suggestions.log.root
  mkdir -m 700 "$dir"
  perl -e 'for (1..16384) {
    my $record = "id=$_\ntimestamp=t\ncwd=/work\nmode=generate\noriginal=o\ncandidate=";
    print $record, "x" x (255 - length($record)), "\n";
  }' >"$dir/suggestions.log"
  sized_record initial 256 >"$dir/input"
  save_fixture "$dir" "$dir/input" || fail 'could not migrate a full 4 MiB fixture'
  for i in {1..64}; do
    sized_record "small-$i" 256 >"$dir/input"
    PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault HISTORY_MEASURE="$dir/writes" \
      save_fixture "$dir" "$dir/input" || fail 'small save at the history cap failed'
  done
  [[ $(byte_count <"$root") -eq 88 && $(awk 'NR==2 {print $4+0}' "$root") == 4194304 ]] ||
    fail 'unexpected root size or cap'
  [[ $(history_perl tendencies "$dir") == $'total=16384\ngenerate=16384' ]] || fail 'incorrect capped history count'
  awk '{total+=$1; if ($1>max) max=$1} END {
    printf "# 64 capped saves: %d bytes written (largest write: %d bytes)\n", total, max
    exit (!NR || total > 64*20000 || max > 16384+15)
  }' "$dir/writes" || fail 'small saves rewrote too much history'
  ok 'writes at the 4 MiB cap are limited to a segment, new record and compact root'
)
check_write_volume

# Seed a sparse-packing store directly: one short record per segment tests
# the number of files visited without a large payload or 10,000 Perl startups.
check_history_scaling() (
  local n dir metric opens stats dirs reads written
  local -A baseline=()
  for n in 100 10000; do
    dir=$tmp/scaling-$n
    mkdir -m 700 "$dir"
    : >"$dir/suggestions.log"
    perl -e '
      my ($dir, $n) = @ARGV;
      for my $id (1..$n) {
        my $record = "id=$id\ntimestamp=test-time\ncwd=/work\nmode=generate\noriginal=original-$id\ncandidate=";
        open my $part, ">", "$dir/.suggestions.log.seg.$id" or die "fixture segment";
        print {$part} $record, "x" x (127 - length($record)), "\n", ($id < $n ? "\x00lmline-sealed\n" : "");
        close($part) or die "fixture segment close";
      }
      open my $root, ">", "$dir/.suggestions.log.root" or die "fixture root";
      printf {$root} "lmline-history-root-1\n%015d %015d %015d %015d 0\n", 1, $n, 128, 128 * $n;
      close($root) or die "fixture root close";
    ' "$dir" "$n" || fail 'could not seed scaling fixture'
    HISTORY_IO="$dir/show.io" with_history_fault history_perl show "$dir" >"$dir/show" || fail 'bounded show failed'
    seq "$((n-6))" "$n" >"$dir/expected"
    sed -n 's/^id=//p' "$dir/show" | cmp -s "$dir/expected" - || fail 'bounded show selected the wrong records'
    sized_record small 128 >"$dir/input"
    HISTORY_IO="$dir/append.io" with_history_fault save_fixture "$dir" "$dir/input" || fail 'bounded append failed'
    sized_record capped 128 >"$dir/input"
    HISTORY_IO="$dir/capped.io" with_history_fault save_fixture "$dir" "$dir/input" "$((128*(n+1)))" || fail 'bounded capped save failed'
    [[ ! -e $dir/.suggestions.log.seg.1 && $(byte_count <"$dir/.suggestions.log.root") -eq 88 ]] ||
      fail 'bounded capped save did not evict exactly the oldest segment'
    for metric in show append capped; do
      read -r opens stats dirs reads written <"$dir/$metric.io"
      printf '# %s segments %s: %s opens, %s stats, %s directory opens, %s reads, %s bytes written\n' \
        "$n" "$metric" "$opens" "$stats" "$dirs" "$reads" "$written"
      ((opens > 0 && opens <= 12 && stats <= 32 && dirs == 0 && reads > 0 && reads <= 32)) ||
        fail 'recent history work exceeded its file-operation budget'
      if [[ $metric == show ]]; then
        ((written == 0)) || fail 'show wrote history'
      else
        ((written == 128 + 88)) || fail 'small save rewrote more than its record and root'
      fi
      if [[ $n == 100 ]]; then
        baseline[$metric]="$opens $stats $dirs $reads $written"
      else
        [[ ${baseline[$metric]} == "$opens $stats $dirs $reads $written" ]] ||
          fail 'recent history work grew with retained segment count'
      fi
    done
  done
  ok 'recent show and small saves perform the same bounded work at 100 and 10,000 segments'
)
check_history_scaling

# An unsafe root or referenced segment must not silently fall back to old
# history. Exercise no-follow, the private mode boundary and a short segment.
check_unsafe_store() (
  local dir=$tmp/unsafe-store file status mode
  mkdir -m 700 "$dir"
  sized_record private 4000 >"$dir/input"
  save_fixture "$dir" "$dir/input" || fail 'could not seed privacy fixture'
  append_history_record legacy generate >"$dir/suggestions.log"
  local -a files=("$dir/.suggestions.log.root" "$dir"/.suggestions.log.seg.*)
  refuse_store() {
    for mode in show show-all; do
      status=0
      history_perl "$mode" "$dir" >"$dir/out" 2>"$dir/err" || status=$?
      [[ $status == 2 && ! -s $dir/out && ! -s $dir/err ]] || fail 'unsafe store exposed history or fell back to legacy'
    done
    assert_forget_status "$dir" private 2
    if save_fixture "$dir" "$dir/input"; then fail 'writer accepted unsafe committed state'; fi
    cmp "$dir/legacy" "$dir/suggestions.log" || fail 'writer modified the legacy fallback on an unsafe store'
  }
  cp "$dir/suggestions.log" "$dir/legacy"
  for file in "${files[@]}"; do
    chmod 644 "$file"
    refuse_store
    chmod 600 "$file"
    mv "$file" "$dir/canary"
    cp "$dir/canary" "$dir/canary-before"
    ln -s "$dir/canary" "$file"
    refuse_store
    cmp "$dir/canary" "$dir/canary-before" || fail 'writer modified a symlink target'
    mv -f "$dir/canary" "$file"
  done
  # Keep the committed byte count and final LF valid but break record framing.
  cp "${files[0]}" "$dir/original-root"
  LC_ALL=C sed 's/^mode=/oops=/' "${files[1]}" >"$dir/malformed"
  cp "$dir/malformed" "${files[1]}"
  status=0
  history_perl show-all "$dir" >"$dir/out" || status=$?
  [[ $status == 2 && ! -s $dir/out ]] || fail 'show-all accepted corrupt committed record framing'
  assert_forget_status "$dir" private 2
  if ! cmp "$dir/original-root" "${files[0]}" || ! cmp "$dir/malformed" "${files[1]}"; then
    fail 'forget altered a corrupt committed segment'
  fi
  : >"${files[1]}"
  refuse_store
  ok 'unsafe, malformed or truncated root targets fail closed without revealing legacy data'
)
check_unsafe_store

# Test both real shell recorders migrating complete and owned-backup logs.
check_migration() (
  local shell=$1 base="$tmp/migrate-$1" dir log backup owner root stage inode kind mode status
  mkdir -m 700 "$base"
  cd /
  { append_history_record one generate; append_history_record two fix; } >"$base/before"
  for kind in complete owned replaced legacy unsafe invalid incomplete missing; do
    dir=$base/$kind log=$base/$kind/suggestions.log
    backup=$dir/.suggestions.log.backup owner=$dir/.suggestions.log.backup.owner
    root=$dir/.suggestions.log.root stage=$dir/.suggestions.log.stage
    mkdir -m 700 "$dir"
    if [[ $kind != missing ]]; then cp "$base/before" "$backup"; fi
    append_history_record replacement rewrite >"$dir/current"
    cp "$dir/current" "$log"
    case $kind in
      complete|owned|unsafe|invalid|incomplete|missing) ln "$log" "$owner" ;;
      replaced) ln "$log" "$owner"; rm "$log"; cp "$dir/current" "$log" ;;
    esac
    if [[ $kind != complete ]]; then printf torn >>"$log"; fi
    if [[ $kind == unsafe ]]; then chmod 644 "$backup"; fi
    if [[ $kind == invalid ]]; then printf torn >>"$backup"; fi
    if [[ $kind == incomplete ]]; then
      printf 'id=orphan-id\ntimestamp=orphan-time\n' >>"$backup"
      cp "$backup" "$dir/backup-original"
    fi
    printf stale >"$stage"
    inode=$(private_inode "$log")
    cp "$log" "$dir/original"
    local want=$dir/current counts=$'total=1\nrewrite=1'
    if [[ $kind == owned ]]; then want=$base/before counts=$'total=2\nfix=1\ngenerate=1'; fi
    if [[ $kind == unsafe || $kind == invalid || $kind == incomplete || $kind == missing ]]; then
      for mode in show tendencies; do
        status=0
        history_cli "$dir" history "$mode" >"$dir/out" 2>&1 || status=$?
        [[ $status == 2 && ! -s $dir/out ]] || fail "legacy reader accepted or exposed an unsafe/invalid/incomplete/missing owned backup ($mode, $kind)"
      done
    else
      [[ $(history_cli "$dir" history show) == "$(<"$want")" &&
         $(history_cli "$dir" history tendencies) == "$counts" ]] || fail "incorrect legacy reader result ($kind)"
    fi
    if [[ $kind == incomplete ]] && ! cmp "$dir/backup-original" "$backup"; then
      fail 'reader altered an incomplete owned backup'
    fi

    if [[ $kind == complete || $kind == owned ]]; then
      (HISTORY_FAULT=rename with_history_fault \
        exec_history_writer "$shell" "$dir" normal MIGRATIONSECRET "$dir/fail.out") ||
        fail "$shell did not insert the candidate after migration publication failed"
      check_history_notice "$dir/fail.out" 'history recording failed' MIGRATIONSECRET "$shell failed migration"
      if ! [[ ! -e $root && -s $root.stage && -e $owner && ! -e $stage && $(private_inode "$log") == "$inode" ]] ||
         ! cmp "$dir/original" "$log" || ! cmp "$base/before" "$backup" ||
         ! cmp "$want" <(history_cli "$dir" history show); then
        fail 'failed migration changed legacy history'
      fi
      (exec_history_writer "$shell" "$dir" record migrated "$dir/save.out") || fail "$shell migration retry failed"
      [[ ! -s $log && $(private_inode "$log") == "$inode" && ! -e $backup && ! -e $owner && ! -e $root.stage ]] ||
        fail 'migration did not discard obsolete data after committing'
      local lines
      lines=$(wc -l <"$want")
      [[ $(committed_history "$dir" | head -n "$lines") == "$(<"$want")" &&
         $(committed_history "$dir" | tail -n 1) == candidate=migrated-candidate &&
         $(committed_history "$dir" | wc -l) -eq $((lines+6)) ]] || fail 'migration did not keep the validated source and new record'
    else
      if (exec_history_writer "$shell" "$dir" record PRIVATEUNSAFE "$dir/unsafe.out"); then
        fail "$shell saved a torn legacy log with a $kind backup"
      fi
      if ! [[ ! -e $root ]] || ! cmp "$dir/original" "$log"; then
        fail 'rejected migration altered legacy data'
      fi
      if [[ $kind == incomplete ]] && ! cmp "$dir/backup-original" "$backup"; then
        fail 'rejected migration altered the incomplete owned backup'
      fi
      if [[ $kind != missing && ! -e $backup ]]; then fail 'rejected migration lost its backup'; fi
      if [[ $kind == missing && -e $backup ]]; then fail 'rejected migration created a missing backup'; fi
      if [[ $kind == unsafe ]]; then
        rm -rf -- "$dir"
      else
        : >"$log"
        [[ -z $(history_cli "$dir" history show) && $(history_cli "$dir" history tendencies) == total=0 ]] ||
          fail 'empty legacy log exposed a stale backup'
      fi
      (exec_history_writer "$shell" "$dir" record fresh "$base/fresh.out") || fail 'could not start fresh'
      if ! [[ ! -e $backup && ! -e $owner && $(history_cli "$dir" history tendencies) == $'total=1\ngenerate=1' ]] ||
         ! grep -Fxq candidate=fresh-candidate <(history_cli "$dir" history show); then
        fail 'fresh history included stale records'
      fi
    fi
  done
  ok "$shell migrates validated legacy history and rejects detached, unsafe, invalid, incomplete, or missing owned recovery"
)
for shell in bash zsh; do
  if command -v "$shell" >/dev/null; then check_migration "$shell"; fi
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
  PERL5LIB="$tmp/history-fault" PERL5OPT=-MHistoryFault HISTORY_WAIT="$dir/waiting" \
    perl "$repo_dir/lmline/history.pl" "$mode" "$dir" "$(byte_count <"$dir/input")" 4194304 \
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
  if ! [[ $status == 2 && ! -s $dir/out && ! -s $dir/err ]] ||
     ! cmp -s "$dir/before" "$dir/old-log" || ! cmp -s "$dir/replacement" "$log"; then
    fail "$mode used a replaced log inode"
  fi
  ok "history $mode rejects a log replaced while waiting on the inode lock"
)
check_replaced_inode show
check_replaced_inode write

check_forget_exact() (
  local dir=$tmp/forget-exact stem=$tmp/forget-exact/.suggestions.log id lock_inode log_inode
  local target='target.[x]'
  mkdir -m 700 "$dir"
  for id in evicted duplicate 03 target "$target" "${target}-more" 07 08 09 duplicate; do
    sized_record "$id" 3000
  done >"$dir/legacy"
  head -c 27000 "$dir/legacy" >"$dir/before"
  cp "$dir/before" "$dir/suggestions.log"
  assert_history_all "$dir" "$dir/before" 'flat legacy'
  tail -c 3000 "$dir/legacy" >"$dir/input"
  save_fixture "$dir" "$dir/input" 27000 || fail 'could not seed retained records for forget'
  tail -c 27000 "$dir/legacy" >"$dir/before"
  assert_history_all "$dir" "$dir/before" 'nine-record retained'
  lock_inode=$(private_inode "$stem.lock")
  log_inode=$(private_inode "$dir/suggestions.log")
  cp "$stem.root" "$dir/old-root"
  for id in evicted duplicate 'target.'; do assert_forget_status "$dir" "$id" 1; done
  cmp "$dir/old-root" "$stem.root" || fail 'stale or duplicate ID changed publication state'
  assert_history_all "$dir" "$dir/before" 'unchanged after stale and duplicate IDs'

  for id in duplicate 03 target "${target}-more" 07 08 09 duplicate; do sized_record "$id" 3000; done >"$dir/expected"
  assert_forget_status "$dir" "$target" 0
  assert_forget_status "$dir" "$target" 1
  assert_history_all "$dir" "$dir/expected" 'exactly filtered'
  cmp "$dir/expected" <(committed_history "$dir") || fail 'filtered segments changed retained record bytes'
  [[ $(private_inode "$stem.lock") == "$lock_inode" && $(private_inode "$dir/suggestions.log") == "$log_inode" &&
    ! -e $stem.seg.1 && ! -e $stem.seg.2 ]] || fail 'forget replaced a lock or left the retired segments'
  for id in "$stem.root" "$stem.lock" "$stem".seg.*; do
    [[ $(private_mode "$id") == 600 ]] || fail 'forget exposed history in a non-private file'
  done
  sized_record next 3000 >"$dir/input"
  save_fixture "$dir" "$dir/input" 24000 || fail 'could not save after forget'
  { tail -c 21000 "$dir/expected"; cat "$dir/input"; } >"$dir/after-append"
  assert_history_all "$dir" "$dir/after-append" 'capped after a later save'
  ok 'show-all includes every retained record; forget matches a unique ID literally without changing retention'
)
check_forget_exact

check_forget_migration() (
  local dir=$tmp/forget-legacy stem=$tmp/forget-legacy/.suggestions.log
  mkdir -m 700 "$dir"
  append_history_record keep fix >"$dir/expected"
  cat "$dir/expected" >"$dir/suggestions.log"
  printf 'id=fragment\ntimestamp=t\ncwd=/work\n\nmode=fix\noriginal=torn\ncandidate=torn\n' >>"$dir/suggestions.log"
  assert_history_all "$dir" "$dir/expected" 'complete records in flat legacy'
  assert_forget_status "$dir" fragment 1
  [[ ! -e $stem.root ]] || fail 'an incomplete record caused a legacy migration'
  { append_history_record remove generate; cat "$dir/expected"; } >"$stem.backup"
  printf 'id=keep\ntimestamp=t\ncwd=/work\nmode=fix\noriginal=torn\ncandidate=torn' >"$dir/suggestions.log"
  ln "$dir/suggestions.log" "$stem.backup.owner"
  assert_history_all "$dir" "$stem.backup" 'owned legacy backup'
  cp "$dir/suggestions.log" "$dir/torn"
  assert_forget_status "$dir" 'unrecorded' 1
  cmp "$dir/torn" "$dir/suggestions.log" || fail 'stale forget altered legacy recovery'
  assert_forget_status "$dir" 'remove' 0
  assert_history_all "$dir" "$dir/expected" 'migrated legacy'
  [[ ! -s $dir/suggestions.log && ! -e $stem.backup && ! -e $stem.backup.owner ]] || fail 'forget left legacy recovery data'

  dir=$tmp/forget-index stem=$tmp/forget-index/.suggestions.log
  mkdir -m 700 "$dir"
  sized_record oldest 9000 >"$stem.seg.9"
  sized_record remove 9000 >"$stem.seg.4"
  sized_record newest 9000 >"$stem.seg.1"
  cat "$stem.seg.9" "$stem.seg.4" "$stem.seg.1" >"$dir/before"
  cat "$stem.seg.9" "$stem.seg.1" >"$dir/expected"
  sized_record remove 9000 >>"$stem.seg.1" # This duplicate is outside the committed prefix.
  printf 'lmline-history-v1\n9 9000\n4 9000\n1 9000\n' >"$stem.index"
  assert_history_all "$dir" "$dir/before" 'indexed prefix'
  HISTORY_FAULT=rename with_history_fault assert_forget_status "$dir" 'remove' 2
  [[ -s $stem.upgrade && ! -e $stem.root ]] || fail 'index rewrite did not leave a recoverable pre-commit plan'
  assert_history_all "$dir" "$dir/before" 'indexed prefix after failed publication'
  assert_forget_status "$dir" 'remove' 0
  assert_history_all "$dir" "$dir/expected" 'migrated index order'
  [[ ! -e $stem.upgrade && ! -e $stem.root.stage && ! -e $stem.index && ! -e $stem.seg.9 &&
    ! -e $stem.seg.4 && ! -e $stem.seg.1 ]] || fail 'forget did not recover or retire indexed data'
  ok 'forget migrates the owned flat backup and retries an indexed rewrite in committed order'
)
check_forget_migration

check_delete_transaction() (
  local operation=$1 dir=$tmp/$1-transaction
  local stem=$dir/.suggestions.log
  shift
  local deleter='' reader='' writer='' fault lock_inode
  trap 'for pid in "$deleter" "$reader" "$writer"; do
          [[ -z $pid ]] || { kill -KILL "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
        done' EXIT
  mkdir -m 700 "$dir"
  { sized_record keep-first 9000; sized_record remove 9000; } >"$dir/suggestions.log"
  sized_record keep-last 9000 >"$dir/input"
  save_fixture "$dir" "$dir/input" || fail 'could not seed a multi-segment deletion transaction'
  history_perl show-all "$dir" >"$dir/before" || fail 'could not read the seeded history'
  : >"$dir/filtered"
  if [[ $operation == forget ]]; then
    { sized_record keep-first 9000; sized_record keep-last 9000; } >"$dir/filtered"
  fi
  sized_record appended 500 >"$dir/input"
  cat "$dir/filtered" "$dir/input" >"$dir/after-append"
  lock_inode=$(private_inode "$stem.lock")
  for fault in rename committed; do
    HISTORY_FAULT=$fault HISTORY_READY="$dir/$fault" with_history_fault \
      exec perl -- "$repo_dir/lmline/history.pl" "$operation" "$dir" "$@" >"$dir/delete.out" &
    deleter=$!
    await_file "$dir/$fault" || fail "$operation did not reach the $fault barrier"
    perl "$tmp/lock-contended" "$dir/suggestions.log" || fail "$operation did not hold the legacy inode lock"
    [[ ! -s $dir/delete.out ]] || fail "$operation exposed history text"
    HISTORY_WAIT="$dir/$fault.reader" with_history_fault \
      exec perl -- "$repo_dir/lmline/history.pl" show-all "$dir" >"$dir/read" &
    reader=$!
    await_file "$dir/$fault.reader" && [[ $(<"$dir/$fault.reader") == "$lock_inode" && ! -s $dir/read ]] ||
      fail "show-all did not wait for $operation"
    if [[ $fault == committed ]]; then
      HISTORY_WAIT="$dir/writer.wait" with_history_fault \
        exec perl -- "$repo_dir/lmline/history.pl" write "$dir" 500 27000 <"$dir/input" &
      writer=$!
      await_file "$dir/writer.wait" && [[ $(<"$dir/writer.wait") == "$lock_inode" ]] ||
        fail "append did not wait for $operation"
    fi
    kill -KILL "$deleter"
    wait "$deleter" 2>/dev/null && fail "interrupted $operation reported success"
    deleter=''
    wait "$reader" || fail "concurrent show-all failed after $operation interrupted"
    reader=''
    if [[ $fault == rename ]]; then
      cmp "$dir/before" "$dir/read" || fail 'reader saw a pre-publication deletion'
      [[ -s $stem.root.stage ]] || fail 'expected a staged root'
      if [[ $operation == forget ]]; then
        [[ -s $stem.seg.4 && -s $stem.seg.5 ]] || fail 'expected uncommitted rewrite segments'
      fi
    else
      wait "$writer" || fail "concurrent append failed after $operation interrupted"
      writer=''
      cmp -s "$dir/filtered" "$dir/read" || cmp "$dir/after-append" "$dir/read" ||
        fail 'reader saw deleted data or a partial append after publication'
    fi
  done
  assert_history_all "$dir" "$dir/after-append" "after concurrent $operation and append"
  [[ ! -e $stem.root.stage && ! -e $stem.seg.1 && ! -e $stem.seg.2 &&
    ( $operation == clear || ! -e $stem.seg.3 ) ]] || fail "$operation and append left retired files"
  ok "$operation serializes with readers and writers across pre- and post-commit interruptions"
)
check_delete_transaction forget remove
check_delete_transaction clear

check_forget_last() (
  local dir stem layout deleter=''
  trap '[[ -z $deleter ]] || { kill -KILL "$deleter" 2>/dev/null || true; wait "$deleter" 2>/dev/null || true; }' EXIT
  for layout in segment index; do
    dir=$tmp/forget-last-$layout stem=$tmp/forget-last-$layout/.suggestions.log
    mkdir -m 700 "$dir"
    sized_record only 500 >"$dir/input"
    # Nonempty fallback must never reappear, even before cleanup has run.
    sized_record fallback 500 >"$dir/suggestions.log"
    if [[ $layout == segment ]]; then
      save_fixture "$dir" "$dir/input" 500 || fail 'could not seed a sole record'
      sized_record fallback 500 >"$dir/suggestions.log"
    else
      cp "$dir/input" "$stem.seg.9"
      printf 'lmline-history-v1\n9 500\n' >"$stem.index"
    fi
    HISTORY_FAULT=committed HISTORY_READY="$dir/published" with_history_fault \
      exec perl -- "$repo_dir/lmline/history.pl" forget "$dir" only &
    deleter=$!
    await_file "$dir/published" || fail 'forget of final record did not publish an empty root'
    kill -KILL "$deleter"
    wait "$deleter" 2>/dev/null && fail 'interrupted final deletion reported success'
    deleter=''
    assert_history_all "$dir" /dev/null 'empty committed'
    [[ $(history_perl tendencies "$dir") == total=0 ]] || fail 'tendencies ignored the committed empty history'
    assert_forget_status "$dir" only 1
    sized_record fresh 500 >"$dir/input"
    if HISTORY_FAULT=rename with_history_fault save_fixture "$dir" "$dir/input" 500; then
      fail 'append to empty history succeeded without publication'
    fi
    assert_history_all "$dir" /dev/null 'empty after interrupted append'
    save_fixture "$dir" "$dir/input" 500 || fail 'could not reuse the empty store'
    assert_history_all "$dir" "$dir/input" 'fresh after deletion'
    [[ ! -s $dir/suggestions.log && ! -e $stem.index && ! -e $stem.upgrade && ! -e $stem.seg.9 &&
      ! -e $stem.root.stage ]] || fail 'writer did not finish cleanup after the final deletion'
  done
  ok 'deleting the sole record commits an empty root across interruption and later saves'
)
check_forget_last

check_clear_layouts() (
  local dir=$tmp/clear-missing stem layout inode i
  [[ $(history_cli "$dir" history clear) == 'history cleared' && ! -e $dir ]] ||
    fail 'clear did not leave a nonexistent history directory alone'
  for layout in empty legacy backup index root; do
    dir=$tmp/clear-$layout stem=$tmp/clear-$layout/.suggestions.log
    mkdir -m 700 "$dir"
    : >"$dir/suggestions.log"
    case $layout in
      legacy) append_history_record legacy fix >"$dir/suggestions.log" ;;
      backup)
        append_history_record recovered fix >"$stem.backup"
        printf 'torn' >"$dir/suggestions.log"
        ln "$dir/suggestions.log" "$stem.backup.owner"
        ;;
      index)
        sized_record indexed 500 >"$stem.seg.9"
        printf 'uncommitted' >>"$stem.seg.9"
        printf 'lmline-history-v1\n9 500\n' >"$stem.index"
        if HISTORY_FAULT=rename with_history_fault history_perl clear "$dir" >"$dir/out"; then
          fail 'indexed clear reported success without publishing a root'
        fi
        sized_record indexed 500 >"$dir/expected"
        assert_history_all "$dir" "$dir/expected" 'indexed after a failed clear'
        [[ ! -e $stem.root && -s $stem.upgrade && ! -s $dir/out ]] || fail 'clear lost the indexed recovery plan'
        ;;
      root)
        for i in {1..5}; do
          sized_record "$i" 4000 >"$dir/input"
          save_fixture "$dir" "$dir/input" 20000 || fail 'could not fill a segmented store'
        done
        sized_record trim 500 >"$dir/input"
        save_fixture "$dir" "$dir/input" 20000 || fail 'could not trim a populated head'
        [[ -s $stem.head.1 ]] || fail 'clear fixture has no alternate head'
        printf 'uncommitted' >>"$stem.seg.2"
        ;;
    esac
    inode=$(private_inode "$dir/suggestions.log")
    [[ $(LMLINE_RECORD_SUGGESTIONS=0 history_cli "$dir" history clear 2>"$dir/err") == 'history cleared' &&
       ! -s $dir/err ]] || fail "clear failed or exposed text in the $layout store"
    assert_history_all "$dir" /dev/null "$layout cleared"
    [[ $(history_cli "$dir" history tendencies) == total=0 && $(private_mode "$stem.root") == 600 &&
       ! -s $dir/suggestions.log && $(private_inode "$dir/suggestions.log") == "$inode" &&
       ! -e $stem.index && ! -e $stem.upgrade && ! -e $stem.backup && ! -e $stem.backup.owner ]] ||
      fail "clear did not publish an empty private root or clean up $layout"
    if compgen -G "$stem.seg.*" >/dev/null || compgen -G "$stem.head.*" >/dev/null; then
      fail "clear left retired $layout segments"
    fi
    inode=$(private_inode "$stem.root")
    [[ $(history_cli "$dir" history clear) == 'history cleared' && $(private_inode "$stem.root") == "$inode" ]] ||
      fail 'repeated clear did not leave the empty root in place'
    sized_record fresh 500 >"$dir/input"
    save_fixture "$dir" "$dir/input" 500 || fail "could not save after clearing $layout"
    assert_history_all "$dir" "$dir/input" "fresh after clearing $layout"
  done
  ok 'clear retires flat, backed-up, indexed and segmented data and permits later writes'
)
check_clear_layouts

check_clear_rejections() (
  local dir=$tmp/clear-rejections stem=$tmp/clear-rejections/.suggestions.log layout status
  mkdir -m 700 "$dir"
  [[ $(history_cli "$dir" history clear --help) == 'usage: lmline history clear'* &&
     $(history_cli "$dir" complete subcommands history) == $'show\ntendencies\nforget\nclear' ]] ||
    fail 'history clear missing from help or the completion catalog'
  for layout in extra empty-arg help-extra; do
    case $layout in
      extra) set -- synthetic-extra ;;
      empty-arg) set -- '' ;;
      help-extra) set -- --help synthetic-extra ;;
    esac
    status=0
    history_cli "$dir" history clear "$@" >"$tmp/clear.out" 2>&1 || status=$?
    [[ $status == 2 && ! -e $stem.lock ]] || fail 'clear accepted extra arguments or opened the store'
  done
  : >"$stem.lock"
  append_history_record fallback fix >"$dir/suggestions.log"
  for layout in malformed-legacy torn-legacy invalid-index corrupt-prefix corrupt-older-segment invalid-root; do
    status=0
    case $layout in
      malformed-legacy) printf 'unmatched\n' >>"$dir/suggestions.log" ;;
      torn-legacy) printf 'torn' >>"$dir/suggestions.log" ;;
      invalid-index) printf 'lmline-history-v1\ninvalid\n' >"$stem.index" ;;
      corrupt-prefix)
        printf 'lmline-history-v1\n1 500\n' >"$stem.index"
        sized_record bad 500 | sed 's/^mode=/oops=/' >"$stem.seg.1"
        ;;
      corrupt-older-segment)
        rm "$stem.index" "$stem.seg.1"
        append_history_record fallback fix >"$dir/suggestions.log"
        sized_record original 9000 >"$dir/input"
        save_fixture "$dir" "$dir/input"
        save_fixture "$dir" "$dir/input"
        append_history_record fallback fix >"$dir/suggestions.log"
        cp "$stem.seg.1" "$tmp/valid-segment"
        cp "$stem.root" "$tmp/valid-root"
        perl -pi -e 's/^mode=/oops=/' "$stem.seg.1"
        : >"$stem.root.stage"
        ;;
      invalid-root) printf 'invalid\n' >"$stem.root" ;;
    esac
    cp -R "$dir" "$dir.before-$layout"
    history_cli "$dir" history clear >"$tmp/clear.out" 2>"$tmp/clear.err" || status=$?
    if [[ $layout == torn-legacy ]]; then
      [[ $status == 76 && $(<"$tmp/clear.err") == 'lmline: cannot clear history with an unterminated log' ]] ||
        fail 'clear did not refuse an unrecoverable torn log'
    else
      [[ $status == 2 && $(<"$tmp/clear.err") == 'lmline: could not update suggestion history' ]] ||
        fail "clear did not reject $layout with a static diagnostic"
    fi
    [[ ! -s $tmp/clear.out ]] || fail "clear printed records for $layout"
    diff -qr "$dir.before-$layout" "$dir" || fail "clear changed $layout"
  done
  cp "$tmp/valid-root" "$stem.root"
  cp "$tmp/valid-segment" "$stem.seg.1"
  cp -R "$dir" "$dir.before"
  ln -s "$dir" "$dir.link"
  status=0
  history_cli "$dir.link/" history clear >"$tmp/clear.out" 2>"$tmp/clear.err" || status=$?
  [[ $status == 2 && ! -s $tmp/clear.out ]] ||
    fail 'clear followed a symlink at the final directory component'
  diff -qr "$dir.before" "$dir" || fail 'clear changed the symlinked history store'
  ok 'clear rejects extra arguments and damaged or unsafe stores without publishing or printing records'
)
check_clear_rejections
