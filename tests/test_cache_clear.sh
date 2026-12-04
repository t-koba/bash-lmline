#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-cache-clear-test.XXXXXX")
lock_pid=
clear_pid=
restricted_config=
cleanup() {
  [[ -z "$restricted_config" ]] || chmod 700 "$restricted_config" 2>/dev/null || true
  [[ -z "$clear_pid" ]] || kill -KILL "$clear_pid" 2>/dev/null || true
  [[ -z "$lock_pid" ]] || kill -KILL "$lock_pid" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
cache_helper=(perl -- "$repo_dir/lmline/cache.pl")
clear_cache() {
  LMLINE_CONFIG_DIR=$1 "$repo_dir/lmline/lmline" cache clear
}
mode_of() {
  perl -e 'my @st = lstat($ARGV[0]); die $! unless @st; printf "%04o\n", $st[2] & 07777' "$1"
}
identity_of() {
  perl -e 'my @st = lstat($ARGV[0]); die $! unless @st; print "$st[0].$st[1]"' "$1"
}

cache_help=$(LMLINE_CONFIG_DIR="$work/help" "$repo_dir/lmline/lmline" cache clear --help) || fail "cache clear help"
grep -q '^usage: lmline cache clear$' <<<"$cache_help" || fail "cache clear help usage"
commands=$(LMLINE_CONFIG_DIR="$work/help" "$repo_dir/lmline/lmline" complete commands) || fail "complete commands"
grep -qx cache <<<"$commands" || fail "cache command completion"
subcommands=$(LMLINE_CONFIG_DIR="$work/help" "$repo_dir/lmline/lmline" complete subcommands cache) || fail "cache subcommand completion"
grep -qx clear <<<"$subcommands" || fail "cache clear completion"
if LMLINE_CONFIG_DIR="$work/help" "$repo_dir/lmline/lmline" cache clear extra >/dev/null 2>&1; then
  fail "cache clear accepted extra arguments"
fi

# Clearing a missing cache is idempotent without creating persistent state.
missing_config=$work/missing
[[ $(clear_cache "$missing_config") == 'response cache cleared' ]] || fail "missing cache clear output"
[[ ! -e "$missing_config/cache" ]] || fail "clearing a missing cache created state"

# Clearing an existing empty cache leaves a private stable lock in place.
empty_config=$work/empty
empty_dir=$empty_config/cache
mkdir -p "$empty_dir"
chmod 700 "$empty_config" "$empty_dir"
[[ $(clear_cache "$empty_config") == 'response cache cleared' ]] || fail "empty cache clear output"
[[ $(mode_of "$empty_dir") == 0700 && $(mode_of "$empty_dir/.lock") == 0600 ]] || fail "empty cache privacy"
empty_lock=$(identity_of "$empty_dir/.lock")
[[ $(clear_cache "$empty_config") == 'response cache cleared' ]] || fail "repeated empty cache clear"
[[ $(identity_of "$empty_dir/.lock") == "$empty_lock" ]] || fail "empty cache clear replaced the lock inode"

# Use the production writer to create completed entries and ordered markers,
# then add abandoned staging bytes and an unrelated file that must be retained.
config=$work/populated
cache_dir=$config/cache
mkdir -p "$cache_dir"
chmod 700 "$config" "$cache_dir"
printf 'synthetic cached prompt and answer\n' >"$work/payload"
printf 'synthetic partial response\n' >"$work/partial"
chmod 600 "$work/payload" "$work/partial"
"${cache_helper[@]}" store "$cache_dir" 1 600 4096 16 <"$work/payload" || fail "populate decimal-key entry"
sha_key=$(printf '%064x' 42)
"${cache_helper[@]}" store "$cache_dir" "$sha_key" 600 4096 16 <"$work/payload" || fail "populate SHA-key entry"
printf 'abandoned stage\n' >"$cache_dir/.stage"
printf 'old temporary entry\n' >"$cache_dir/1.tmp.123"
printf 'unrelated marker\n' >"$cache_dir/unrelated.txt"
chmod 600 "$cache_dir/.stage" "$cache_dir/1.tmp.123" "$cache_dir/unrelated.txt"
lock_before=$(identity_of "$cache_dir/.lock")
[[ $(clear_cache "$config") == 'response cache cleared' ]] || fail "populated cache clear output"
[[ $(identity_of "$cache_dir/.lock") == "$lock_before" ]] || fail "cache clear replaced the stable lock inode"
[[ -f "$cache_dir/.lock" && -f "$cache_dir/unrelated.txt" ]] || fail "cache clear removed lock or unrelated file"
[[ ! -e "$cache_dir/1" && ! -e "$cache_dir/$sha_key" && ! -e "$cache_dir/.stage" && ! -e "$cache_dir/1.tmp.123" ]] || fail "cache clear left entries or staging data"
markers=("$cache_dir"/.order.*)
[[ ! -e ${markers[0]} ]] || fail "cache clear left ordering markers"
if "${cache_helper[@]}" lookup "$cache_dir" 1 600 4096 16 >"$work/miss"; then
  fail "cleared cache entry remained readable"
fi
"${cache_helper[@]}" store "$cache_dir" 7 600 4096 16 <"$work/payload" || fail "cache store after clear"
"${cache_helper[@]}" lookup "$cache_dir" 7 600 4096 16 >"$work/lookup" || fail "cache lookup after clear"
cmp -s "$work/payload" "$work/lookup" || fail "cache payload changed after clear"
[[ $(identity_of "$cache_dir/.lock") == "$lock_before" ]] || fail "cache store after clear replaced the lock inode"
ok "cache clear removes private cache artifacts and preserves later writes"

# The CLI refuses a symlink at the cache boundary and leaves its target alone.
symlink_config=$work/symlink-config
target=$work/target
mkdir -p "$symlink_config" "$target"
chmod 700 "$symlink_config" "$target"
printf 'synthetic target data\n' >"$target/1"
chmod 600 "$target/1"
ln -s "$target" "$symlink_config/cache"
if LMLINE_CONFIG_DIR="$symlink_config" "$repo_dir/lmline/lmline" cache clear >"$work/symlink.out" 2>"$work/symlink.err"; then
  fail "cache clear followed a symlink"
fi
[[ -f "$target/1" ]] || fail "cache clear modified a symlink target"
ok "cache clear refuses a symlinked cache directory"

# An inaccessible parent is not an absent cache: report failure and keep the
# entry available once the user's access is restored.
if (( EUID != 0 )); then
  restricted_config=$work/restricted
  restricted_dir=$restricted_config/cache
  mkdir -p "$restricted_dir"
  chmod 700 "$restricted_config" "$restricted_dir"
  "${cache_helper[@]}" store "$restricted_dir" 55 600 4096 16 <"$work/payload" || fail "restricted-cache setup"
  chmod 000 "$restricted_config"
  if LMLINE_CONFIG_DIR="$restricted_config" "$repo_dir/lmline/lmline" cache clear >"$work/restricted.out" 2>"$work/restricted.err"; then
    fail "cache clear reported success for an inaccessible directory"
  fi
  chmod 700 "$restricted_config"
  restricted_config=
  "${cache_helper[@]}" lookup "$restricted_dir" 55 600 4096 16 >"$work/restricted-lookup" || fail "inaccessible cache entry was removed"
  cmp -s "$work/payload" "$work/restricted-lookup" || fail "inaccessible cache entry changed"
  ok "cache clear fails closed on an inaccessible cache parent"
else
  printf '%s\n' 'skip - inaccessible-cache permission regression (root bypasses mode checks)'
fi

# An explicit clear waits behind the stable writer lock; after it acquires the
# lock, it removes earlier entries and later writes remain possible.
held_config=$work/held
held_dir=$held_config/cache
mkdir -p "$held_dir"
chmod 700 "$held_config" "$held_dir"
"${cache_helper[@]}" store "$held_dir" 42 600 4096 16 <"$work/payload" || fail "held-lock cache setup"
held_lock=$(identity_of "$held_dir/.lock")
cat >"$work/hold-lock.pl" <<'PERL'
use strict;
use warnings;
use Fcntl qw(LOCK_EX);
open my $lock, "+<", $ARGV[0] or die $!;
flock($lock, LOCK_EX) or die $!;
open my $ready, ">", $ARGV[1] or die $!;
print {$ready} "ready\n";
close $ready or die $!;
sleep 30;
PERL
perl "$work/hold-lock.pl" "$held_dir/.lock" "$work/lock-ready" &
lock_pid=$!
for ((i = 0; i < 100; i++)); do
  [[ -e "$work/lock-ready" ]] && break
  sleep 0.05
done
[[ -e "$work/lock-ready" ]] || fail "cache clear lock fixture did not start"
# Perl loads this only for the CLI invocation below, before compiling cache.pl.
# Signal only after clear's own descriptor hits real contention; then forward
# the original blocking request. Silence alone could mean clear hasn't started.
cat >"$work/ObserveClearLock.pm" <<'PERL'
use strict;
use warnings;
use Errno qw(EWOULDBLOCK);
use Fcntl qw(LOCK_EX LOCK_NB);
*CORE::GLOBAL::flock = sub {
    my ($lock, $mode) = @_;
    return CORE::flock($lock, $mode) unless $0 =~ m{/cache\.pl\z} && ($ARGV[0] // '') eq 'clear';
    my ($dev, $ino) = stat($lock);
    die "clear did not request the held inode exclusively" unless
        defined($ino) && "$dev.$ino" eq $ENV{TEST_CLEAR_LOCK} && $mode == LOCK_EX;
    die "clear lock was not contended" if CORE::flock($lock, $mode | LOCK_NB) || $! != EWOULDBLOCK;
    open my $attempt, '>', $ENV{TEST_CLEAR_ATTEMPT} or die $!;
    close $attempt or die $!;
    return CORE::flock($lock, $mode);
};
1;
PERL
LMLINE_CONFIG_DIR="$held_config" PERL5LIB="$work" PERL5OPT=-MObserveClearLock \
  TEST_CLEAR_LOCK="$held_lock" TEST_CLEAR_ATTEMPT="$work/clear-attempt" \
  "$repo_dir/lmline/lmline" cache clear >"$work/held-clear.out" 2>"$work/held-clear.err" &
clear_pid=$!
for ((i = 0; i < 100; i++)); do
  [[ -e "$work/clear-attempt" || -s "$work/held-clear.out" || -s "$work/held-clear.err" ]] && break
  sleep 0.05
done
[[ -e "$work/clear-attempt" ]] || fail "cache clear did not contend on the held writer lock"
[[ ! -s "$work/held-clear.out" && ! -s "$work/held-clear.err" && -f "$held_dir/42" ]] ||
  fail "cache clear did not wait for the writer lock"
if "${cache_helper[@]}" store "$held_dir" 43 600 4096 16 <"$work/payload"; then
  fail "concurrent cache store bypassed the held lock"
fi
kill -KILL "$lock_pid" 2>/dev/null || true
wait "$lock_pid" 2>/dev/null || true
lock_pid=
wait "$clear_pid" || fail "cache clear failed after the lock was released"
clear_pid=
[[ $(cat "$work/held-clear.out") == 'response cache cleared' ]] || fail "held-lock cache clear output"
[[ ! -e "$held_dir/42" && $(identity_of "$held_dir/.lock") == "$held_lock" ]] || fail "held-lock clear did not remove the old entry safely"
"${cache_helper[@]}" store "$held_dir" 84 600 4096 16 <"$work/payload" || fail "cache store after held-lock clear"
"${cache_helper[@]}" lookup "$held_dir" 84 600 4096 16 >"$work/held-lookup" || fail "cache lookup after held-lock clear"
cmp -s "$work/payload" "$work/held-lookup" || fail "cache write after held-lock clear changed data"
ok "cache clear waits for an active writer and releases the lock for later writes"
