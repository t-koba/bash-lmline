use strict;
use warnings;
use Fcntl qw(:flock O_RDONLY O_RDWR O_WRONLY O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK S_ISDIR S_ISREG);
use File::Copy qw(copy);

my ($action, $dir, $key, $ttl, $max_bytes, $max_entries) = @ARGV;
# The key is either SHA-256 or the decimal cksum fallback; never a path.
my $entry_name = qr/(?:[0-9a-f]{64}|[0-9]+)/;
exit 1 unless $key =~ /\A$entry_name\z/;
umask 077;

sub private_file {
    my ($name, $flags) = @_;
    sysopen(my $file, $name, $flags | O_NOFOLLOW | O_NONBLOCK, 0600) or return;
    my @st = stat($file);
    return unless @st && S_ISREG($st[2]) && ($st[2] & 07777) == 0600 && $st[4] == $>;
    return $file;
}

# Check the cache directory itself again, then use paths relative to that
# directory so renaming it cannot redirect a pending read or publication.
my @dir = lstat($dir);
exit 1 unless @dir && S_ISDIR($dir[2]) && ($dir[2] & 07777) == 0700 && $dir[4] == $>;
chdir($dir) or exit 1;
my @cwd = stat('.');
exit 1 unless @cwd && $dir[0] == $cwd[0] && $dir[1] == $cwd[1];

sub fresh {
    my ($mtime, $now) = @_;
    return $mtime <= $now && $now - $mtime <= $ttl;
}

if ($action eq 'lookup') {
    # An open reader keeps its snapshot even if a writer unlinks or replaces
    # the entry. Check freshness and size on that same inode.
    my $entry = private_file($key, O_RDONLY) or exit 1;
    my @st = stat($entry);
    exit 1 unless @st && $st[7] > 0 && $st[7] <= $max_bytes && fresh($st[9], time);
    exit(binmode(STDOUT) && copy($entry, \*STDOUT) && close(STDOUT) ? 0 : 1);
}
exit 1 unless $action eq 'store';

# Keep this inode in place. The kernel releases the lock on process death;
# a busy or unsupported lock skips this optional write instead of waiting.
my $lock = private_file('.lock', O_RDWR | O_CREAT) or exit 1;
flock($lock, LOCK_EX | LOCK_NB) or exit 1;
my $stage = '.stage';
unlink($stage) or $!{ENOENT} or exit 1;

sub prune {
    my ($install, $bytes) = @_;
    my $now = time;
    my @entries;
    opendir(my $entries, '.') or return;
    for my $name (readdir($entries)) {
        # The pending rename replaces this entry without increasing the count.
        next if $install && $name eq $key;
        next unless $name =~ /\A$entry_name(\.tmp\.[0-9]+)?\z/;
        my $legacy_stage = defined $1;
        my @st = lstat($name);
        next unless @st && S_ISREG($st[2]) && $st[4] == $>;
        if ($legacy_stage || $st[7] > $max_bytes || !fresh($st[9], $now)) {
            unlink($name) or return;
        } else {
            push @entries, [$name, $st[7], $st[9]];
        }
    }
    closedir($entries) or return;

    # Retain the newest prefix that fits both budgets, reserving room for
    # the response about to be installed. Evict before publishing, so a
    # crash cannot create an extra completed entry.
    my $remaining = $max_bytes - $bytes;
    my $slots = $max_entries - $install;
    for my $entry (sort { $b->[2] <=> $a->[2] || $a->[0] cmp $b->[0] } @entries) {
        my ($name, $size) = @$entry;
        if ($slots > 0 && $size <= $remaining) {
            --$slots;
            $remaining -= $size;
        } else {
            unlink($name) or return;
            $slots = 0;
        }
    }
    return 1;
}

# STDIN is the completed engine output (already open, even with relative
# TMPDIR). Oversized responses need no staging but still trigger pruning.
my $bytes = -s STDIN;
exit 1 unless defined($bytes) && $bytes > 0;
exit(prune(0, 0) ? 0 : 1) if $bytes > $max_bytes;
my $out = private_file($stage, O_WRONLY | O_CREAT | O_EXCL) or exit 1;
exit 0 if binmode(STDIN) && copy(\*STDIN, $out) && close($out) &&
          prune(1, $bytes) && rename($stage, $key);
unlink($stage);
exit 1;
