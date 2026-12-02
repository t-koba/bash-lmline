use strict;
use warnings;
use Fcntl qw(:flock SEEK_SET O_RDONLY O_RDWR O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK S_ISDIR S_ISREG);

sub byte_limit {
    my ($value) = @_;
    $value =~ s/\A0+//;
    return $value =~ /\A[1-9][0-9]*\z/ ? $value : '4194304';
}

# Compare decimal strings so even a setting larger than a native integer is valid.
sub fits {
    my ($bytes, $limit) = @_;
    return length($bytes) < length($limit) ||
           (length($bytes) == length($limit) && $bytes le $limit);
}

sub private_regular {
    return @_ && S_ISREG($_[2]) && ($_[2] & 07777) == 0600 && $_[4] == $>;
}

sub private_file {
    my ($path, $flags) = @_;
    sysopen(my $file, $path, $flags | O_NOFOLLOW | O_NONBLOCK, 0600) or return;
    return $file if private_regular(stat($file));
    unlink($path) if $flags & O_EXCL;
    return;
}

sub names_file {
    my ($path, $file) = @_;
    my @path = lstat($path);
    return unless private_regular(@path);
    my @file = stat($file);
    return @file && $path[0] == $file[0] && $path[1] == $file[1];
}

sub lock_file {
    my ($file, $path, $kind, $remaining) = @_;
    until (flock($file, $kind | LOCK_NB)) {
        next if $!{EINTR};
        return 2 unless $!{EWOULDBLOCK} || $!{EAGAIN};
        return 75 unless $$remaining--;
        select undef, undef, undef, 0.025;
    }
    # A process waiting on an unlinked or replaced inode must not use it.
    return names_file($path, $file) ? 0 : 2;
}

sub read_bytes {
    my ($file, $size) = @_;
    my $data = '';
    while (length($data) < $size) {
        my $offset = length($data);
        my $got = sysread($file, $data, $size - $offset, $offset);
        next if !defined($got) && $!{EINTR};
        return unless $got;
    }
    return $data;
}

sub read_at {
    my ($file, $offset, $size) = @_;
    sysseek($file, $offset, SEEK_SET) or return;
    return read_bytes($file, $size);
}

sub write_bytes {
    my ($file, $data) = @_;
    my $offset = 0;
    while ($offset < length($data)) {
        my $wrote = syswrite($file, $data, length($data) - $offset, $offset);
        next if !defined($wrote) && $!{EINTR};
        return unless $wrote;
        $offset += $wrote;
    }
    return 1;
}

sub last_byte {
    my ($file, $size) = @_;
    return $size ? read_at($file, $size - 1, 1) : '';
}

sub backup_owner_state {
    my ($log, $owner_path) = @_;
    my @owner = lstat($owner_path);
    return 0 if !@owner && $!{ENOENT};
    return unless private_regular(@owner);
    my @log = stat($log);
    return unless @log;
    return $owner[0] == $log[0] && $owner[1] == $log[1] ? 1 : 0;
}

sub remove_files {
    for my $path (@_) {
        unlink($path) || $!{ENOENT} or return;
    }
    return 1;
}

sub complete_backup {
    my ($path) = @_;
    my $backup = private_file($path, O_RDONLY) or return;
    my $size = -s $backup;
    return unless defined($size) && (last_byte($backup, $size) // '') eq "\n";
    return ($backup, $size);
}

my @fields = qw(id= timestamp= cwd= mode= original= candidate=);
my $record_pattern = join '', map { "${_}[^\\n]*\\n" } @fields;
my $target = 16 * 1024;
my $index_header = "lmline-history-v1\n";

# Discover whole records newest-first. Read backwards in blocks so show and
# migration need only the relevant suffix, even on an unbounded legacy log.
# A record must have its six field markers in order, with each line LF-ended.
sub scan_records {
    my ($log, $end, $visit) = @_;
    my @reverse = reverse @fields;
    my (@fragments, @record);
    my $drop = 1; # After the last LF there is either nothing or an incomplete line.
    my $line = sub {
        my ($line) = @_;
        return 1 if $line eq '';
        if (index($line, $reverse[@record]) != 0) {
            @record = ();
            return 1 if index($line, $reverse[0]) != 0;
        }
        push @record, $line;
        return 1 if @record < @reverse;
        my $continue = $visit->(\@record);
        @record = ();
        return $continue;
    };
    while ($end) {
        my $size = $end < 8192 ? $end : 8192;
        my $chunk = read_at($log, $end -= $size, $size);
        return unless defined $chunk;
        my @lines = split /\n/, $chunk, -1;
        if (@lines == 1) {
            push @fragments, $chunk;
            next;
        }
        $lines[-1] = join '', $lines[-1], reverse @fragments;
        @fragments = (shift @lines);
        for my $part (reverse @lines) {
            if ($drop) { $drop = 0; next; }
            return 1 unless $line->($part);
        }
    }
    $line->(join '', reverse @fragments) unless $drop;
    return 1;
}

sub record_text { return join("\n", reverse @{$_[0]}) . "\n"; }

# The stable lock protects the index and segment names together. The index
# lists [segment id, committed length] oldest first. File sizes can be larger
# than those lengths, but never smaller.
sub read_index {
    my ($stem) = @_;
    my $file = private_file("$stem.index", O_RDONLY) or return;
    my $size = -s $file;
    return unless defined $size;
    my $data = read_bytes($file, $size) // return;
    $data =~ s/\A\Q$index_header\E// or return;
    my (@entries, %seen);
    while ($data =~ /\G([1-9][0-9]*) ([1-9][0-9]*)\n/gc) {
        my ($id, $size) = ($1, $2);
        return if $seen{$id}++;
        my @st = lstat("$stem.seg.$id");
        return unless private_regular(@st) && fits($size, $st[7]);
        push @entries, [$id, $size, $st[7]];
    }
    return unless @entries && pos($data) == length($data);
    return \@entries;
}

sub open_segment {
    my ($stem, $entry, $flags) = @_;
    my ($id, $size) = @$entry;
    my $file = private_file("$stem.seg.$id", $flags) or return;
    return $file if (last_byte($file, $size) // '') eq "\n";
    return;
}

sub prune_stages {
    my ($dir, $stem, $used) = @_;
    opendir(my $files, $dir) or return;
    my @orphans = map { "$stem.seg.$_" }
                  grep { !$used->{$_} }
                  map { /\A\.suggestions\.log\.seg\.([1-9][0-9]*)\z/ ? $1 : () }
                  readdir $files;
    return remove_files("$stem.stage", "$stem.index.stage", @orphans);
}

sub stage_segment {
    my ($stem, $data, $used, $next) = @_;
    ++$$next while $used->{$$next};
    my $id = $$next++;
    my $file = private_file("$stem.seg.$id", O_RDWR | O_CREAT | O_EXCL) or return;
    return [$id, length($data)] if write_bytes($file, $data) && close($file);
    return;
}

# Legacy recovery is read-only until the new index has committed. A detached
# backup must not hide the complete prefix of a replacement log.
sub legacy_source {
    my ($log, $stem, $writing) = @_;
    return (0, undef, 0) unless $log;
    my $size = -s $log;
    return (2) unless defined $size;
    my $tail = last_byte($log, $size) // return (2);
    if ($size && $tail ne "\n") {
        my $backup_path = "$stem.backup";
        if ($writing || lstat($backup_path)) {
            my $owned = backup_owner_state($log, "$backup_path.owner");
            return ($writing ? 76 : 2) unless defined $owned;
            if ($owned) {
                my @backup = complete_backup($backup_path) or return (2);
                return (0, @backup);
            }
        } elsif (!$!{ENOENT}) {
            return (2);
        }
        return (76) if $writing;
    }
    return (0, $log, $size);
}

sub discard_legacy {
    my ($log, $path, $stem) = @_;
    # The shell preflight still expects this pathname. Keep its empty inode
    # (and lock) rather than racing the preflight by unlinking or replacing it.
    return unless !$log || (names_file($path, $log) && (!(-s $log) || truncate($log, 0)));
    return remove_files("$stem.backup", "$stem.backup.owner");
}

sub save_history {
    my ($dir, $stem, $log, $log_path, $index, $bytes, $limit) = @_;
    my %used = map { $_->[0] => 1 } @{$index // []};
    prune_stages($dir, $stem, \%used) or return 2;

    my ($source, $size);
    if ($index) {
        discard_legacy($log, $log_path, $stem) or return 2;
        for my $entry (@$index) {
            next if $entry->[1] == $entry->[2];
            my $file = open_segment($stem, $entry, O_RDWR) or return 2;
            truncate($file, $entry->[1]) && close($file) or return 2;
        }
    } else {
        my $status;
        ($status, $source, $size) = legacy_source($log, $stem, 1);
        return $status if $status;
    }
    return 2 unless fits($bytes, $limit);
    my $new = read_bytes(\*STDIN, $bytes);
    return 2 unless defined($new) && $new =~ /\A$record_pattern\z/;

    my $next = 1;
    my $stage = sub { stage_segment($stem, $_[0], \%used, \$next) };
    my (@entries, $pending);
    if ($index) {
        @entries = @$index;
        my $total = $bytes;
        $total += $_->[1] for @entries;
        while (!fits($total, $limit)) {
            my $head = shift @entries;
            my $rest = $total - $head->[1];
            # Oversized records are isolated. Drop whole segments without
            # reading them if no suffix in this one could fit.
            if (!fits($rest + 1, $limit) || $head->[1] > $target) {
                $total = $rest;
                next;
            }
            my $file = open_segment($stem, $head, O_RDONLY) or return 2;
            my $data = read_at($file, 0, $head->[1]) // return 2;
            while (!fits($total, $limit)) {
                my $start = pos($data) // 0;
                $data =~ /\G$record_pattern/gc or return 2;
                $total -= pos($data) - $start;
            }
            $pending = substr($data, pos($data));
            if (@entries && length $pending) {
                my $entry = $stage->($pending) or return 2;
                unshift @entries, $entry;
                undef $pending;
            }
        }
        # An append never overwrites a committed byte. If this process dies,
        # the old index still bounds what readers can see.
        my $tail = $entries[-1];
        if ($tail && $tail->[1] + $bytes <= $target) {
            my $file = open_segment($stem, $tail, O_RDWR) or return 2;
            sysseek($file, $tail->[1], SEEK_SET) && write_bytes($file, $new) && close($file) or return 2;
            $entries[-1] = [$tail->[0], $tail->[1] + $bytes];
            undef $new;
        }
    } else {
        my @kept;
        my $total = $bytes;
        scan_records($source, $size, sub {
            my $text = record_text($_[0]);
            return 0 unless fits($total + length($text), $limit);
            $total += length($text);
            push @kept, $text;
            return 1;
        }) or return 2;
        for my $text (reverse @kept) {
            if (length($pending // '') && length($pending) + length($text) > $target) {
                push @entries, $stage->($pending) // return 2;
                undef $pending;
            }
            $pending .= $text;
        }
    }
    if (length($pending // '')) {
        if (defined($new) && length($pending) + length($new) <= $target) {
            $pending .= $new;
            undef $new;
        }
        push @entries, $stage->($pending) // return 2;
    }
    push @entries, $stage->($new) // return 2 if defined $new;

    my $path = "$stem.index.stage";
    my $file = private_file($path, O_RDWR | O_CREAT | O_EXCL) or return 2;
    my $data = $index_header . join('', map { "$_->[0] $_->[1]\n" } @entries);
    write_bytes($file, $data) && names_file($path, $file) && close($file) &&
        (!$log || names_file($log_path, $log)) && rename($path, "$stem.index") or return 2;

    # Only now may retired segments or the old flat log be removed. If cleanup
    # is interrupted, the next writer retries it before staging anything else.
    delete $used{$_->[0]} for @entries;
    remove_files(map { "$stem.seg.$_" } keys %used);
    discard_legacy($log, $log_path, $stem) unless $index;
    return 0;
}

sub report_history {
    my ($mode, $scan) = @_;
    my (@shown, %counts);
    my $total = 0;
    $scan->(sub {
        if ($mode eq 'show') {
            push @shown, record_text($_[0]);
            return @shown < 7;
        }
        my $mode_name = substr($_[0]->[2], length('mode='));
        if (length $mode_name) { ++$counts{$mode_name}; ++$total; }
        return 1;
    }) or return 2;
    if ($mode eq 'show') {
        print reverse @shown;
    } else {
        print "total=$total\n", map { "$_=$counts{$_}\n" } sort keys %counts;
    }
    return 0;
}

my ($mode, $dir, $bytes, $setting) = @ARGV;
if ($mode eq 'limit') { print byte_limit($dir); exit 0; }
my $writing = $mode eq 'write';
my @st = lstat($dir);
exit($writing ? 2 : 0) unless @st && S_ISDIR($st[2]) && ($st[2] & 07777) == 0700 && $st[4] == $>;
umask 0077;
my $log_path = "$dir/suggestions.log";
my $stem = "$dir/.suggestions.log";
my $flags = $writing ? O_RDWR : O_RDONLY;
my $kind = $writing ? LOCK_EX : LOCK_SH;
my $remaining = 1200; # About 30 seconds across both locks.
my $lock_path = "$stem.lock";
my $lock = private_file($lock_path, $flags | O_CREAT) or exit 2;
my $status = lock_file($lock, $lock_path, $kind, \$remaining);
exit $status if $status;
my ($log, $index);
if (lstat($log_path)) {
    $log = private_file($log_path, $flags) or exit($writing ? 2 : 0);
    $status = lock_file($log, $log_path, $kind, \$remaining);
    exit $status if $status;
} else {
    exit 2 unless $!{ENOENT};
}
if (lstat("$stem.index")) {
    $index = read_index($stem) or exit 2;
} else {
    exit 2 unless $!{ENOENT};
}
if ($writing) { exit save_history($dir, $stem, $log, $log_path, $index, 0 + $bytes, byte_limit($setting)); }
if (!$index) {
    exit 0 unless $log;
    my ($result, $source, $size) = legacy_source($log, $stem, 0);
    exit $result if $result;
    exit report_history($mode, sub { scan_records($source, $size, $_[0]) });
}
exit report_history($mode, sub {
    my ($visit) = @_;
    my $more = 1;
    for my $entry (reverse @$index) {
        my $file = open_segment($stem, $entry, O_RDONLY) or return;
        scan_records($file, $entry->[1], sub { $more = $visit->($_[0]) }) or return;
        last unless $more;
    }
    return 1;
});
