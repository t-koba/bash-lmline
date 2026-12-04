use strict;
use warnings;
use Fcntl qw(:flock O_RDONLY O_RDWR O_WRONLY O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK S_ISDIR S_ISREG);
use File::Copy qw(copy);
use Errno qw(ENOENT);

my ($action, $dir, $key, $ttl, $max_bytes, $max_entries) = @ARGV;
# The key is either SHA-256 or the decimal cksum fallback; never a path.
my $entry_name = qr/(?:[0-9a-f]{64}|[0-9]+)/;
# Fifteen decimal digits compare exactly even on Perls using double precision.
my $order_number = qr/[1-9][0-9]{0,14}/;
exit 1 unless defined($action) && defined($dir);
if ($action eq 'clear') {
    exit 1 unless @ARGV == 2;
} else {
    exit 1 unless ($action eq 'lookup' || $action eq 'store') && @ARGV == 6;
    exit 1 unless defined($key) && $key =~ /\A$entry_name\z/;
}
umask 077;

sub private_regular {
    my ($st) = @_;
    return @$st && S_ISREG($st->[2]) && ($st->[2] & 07777) == 0600 && $st->[4] == $>;
}

sub private_file {
    my ($name, $flags) = @_;
    sysopen(my $file, $name, $flags | O_NOFOLLOW | O_NONBLOCK, 0600) or return;
    my @st = stat($file);
    return unless private_regular(\@st);
    return $file;
}

# Check the cache directory itself again, then use paths relative to that
# directory so renaming it cannot redirect a pending read or publication.
my @dir = lstat($dir);
if (!@dir) {
    # A missing cache is an idempotent no-op; permission and other lookup
    # failures must not be mistaken for successful privacy cleanup.
    exit 0 if $action eq 'clear' && $! == ENOENT;
    exit 1;
}
exit 1 unless S_ISDIR($dir[2]) && ($dir[2] & 07777) == 0700 && $dir[4] == $>;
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
if ($action eq 'clear') {
    # Store writers hold this same stable inode while publishing and pruning.
    # Waiting makes clear linearize after any writer already in progress.
    my $lock = private_file('.lock', O_RDWR | O_CREAT) or exit 1;
    flock($lock, LOCK_EX) or exit 1;
    my $cache_artifact = qr/\A(?:$entry_name(?:\.tmp\.[0-9]+)?|\.stage|\.order\.$order_number\.[0-9]+\.[0-9]+\.$entry_name)\z/;
    opendir(my $entries, '.') or exit 1;
    my @remove = grep { $_ ne '.lock' && $_ =~ $cache_artifact } readdir($entries);
    closedir($entries) or exit 1;
    for my $name (@remove) {
        my @st = lstat($name);
        next unless @st && S_ISREG($st[2]) && $st[4] == $>;
        unlink($name) or exit 1;
    }
    exit 0;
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
    my (%entries, @markers);
    opendir(my $entries, '.') or return;
    for my $name (readdir($entries)) {
        if ($name =~ /\A\.order\.($order_number)\.([0-9]+\.[0-9]+)\.($entry_name)\z/) {
            push @markers, [$name, $1, $2, $3];
            next;
        }
        next unless $name =~ /\A$entry_name(\.tmp\.[0-9]+)?\z/;
        my $legacy_stage = defined $1;
        my @st = lstat($name);
        next unless @st && S_ISREG($st[2]) && $st[4] == $>;
        # A pending replacement keeps the old response until rename succeeds.
        if (!($install && $name eq $key) &&
            ($legacy_stage || $st[7] > $max_bytes || !fresh($st[9], $now))) {
            unlink($name) or return;
        } else {
            $entries{$name} = {size => $st[7], mtime => $st[9], inode => "$st[0].$st[1]", order => 0};
        }
    }
    closedir($entries) or return;

    # Only a marker for the published inode counts. This also sweeps markers
    # left behind by interruption before rename or after an entry was removed.
    my $latest = 0;
    for my $record (@markers) {
        my ($marker, $order, $inode, $name) = @$record;
        my $entry = $entries{$name};
        my @st = lstat($marker);
        if (!$entry || $entry->{inode} ne $inode || $entry->{order} >= $order ||
            !private_regular(\@st) || $st[7] != 0) {
            unlink($marker) or return;
            next;
        }
        unlink($entry->{marker}) or return if defined $entry->{marker};
        $entry->{marker} = $marker;
        $entry->{order} = $order;
        $latest = $order if $order > $latest;
    }

    # Retain the newest prefix that fits both budgets, reserving room for
    # the response about to be installed. Unmarked entries sort last.
    my $previous = $install ? delete $entries{$key} : undef;
    my $remaining = $max_bytes - $bytes;
    my $slots = $max_entries - $install;
    for my $name (sort { $entries{$b}{order} <=> $entries{$a}{order} ||
                         $entries{$b}{mtime} <=> $entries{$a}{mtime} || $a cmp $b } keys %entries) {
        my $entry = $entries{$name};
        if ($slots > 0 && $entry->{size} <= $remaining) {
            --$slots;
            $remaining -= $entry->{size};
        } else {
            unlink($name) or return;
            unlink($entry->{marker}) or return if defined $entry->{marker};
            $slots = 0;
        }
    }
    return [$latest, $previous && $previous->{marker}];
}

sub publish {
    my ($device, $inode, $latest, $previous_marker) = @_;
    my $order = $latest + 1;
    return unless $order =~ /\A$order_number\z/;
    my $marker = ".order.$order.$device.$inode.$key";
    my $record = private_file($marker, O_WRONLY | O_CREAT | O_EXCL) or return;
    if (close($record) && rename($stage, $key)) {
        # At most one extra marker is needed while replacing an entry.
        unlink($previous_marker) if defined $previous_marker;
        return 1;
    }
    unlink($marker);
    return;
}

# STDIN is the completed engine output (already open, even with relative
# TMPDIR). Oversized responses need no staging but still trigger pruning.
my $bytes = -s STDIN;
exit 1 unless defined($bytes) && $bytes > 0;
exit(prune(0, 0) ? 0 : 1) if $bytes > $max_bytes;
my $out = private_file($stage, O_WRONLY | O_CREAT | O_EXCL) or exit 1;
my ($device, $inode) = stat($out);
my $order;
exit 0 if defined($inode) && binmode(STDIN) && copy(\*STDIN, $out) && close($out) &&
          ($order = prune(1, $bytes)) && publish($device, $inode, @$order);
unlink($stage);
exit 1;
