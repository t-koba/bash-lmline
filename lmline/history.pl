use strict;
use warnings;
use Fcntl qw(:flock SEEK_SET O_RDONLY O_RDWR O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK S_ISDIR S_ISREG);

my $format_max = '999999999999999';

sub byte_limit {
    my ($value) = @_;
    $value =~ s/\A0+//;
    return $value =~ /\A[1-9][0-9]*\z/ && fits($value, $format_max) ? $value : '4194304';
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
my $root_header = "lmline-history-root-1\n";
my @root_fields = qw(first last tail_bytes total);
# Fixed-width on disk, and exactly representable even with double arithmetic.
my $sealed = "\0lmline-sealed\n";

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

# The root commits an inclusive range of IDs and the tail's visible length.
# Only the current head may live outside that range's ordinary filenames.
sub root_text {
    my ($root) = @_;
    return $root_header . sprintf("%015d %015d %015d %015d %d\n",
                                  @{$root}{@root_fields}, $root->{slot});
}

sub read_root {
    my ($stem) = @_;
    my $file = private_file("$stem.root", O_RDONLY) or return;
    my $size = length(root_text({map { $_ => 0 } @root_fields, 'slot'}));
    return unless (-s $file) == $size;
    my $data = read_bytes($file, $size) // return;
    my ($first, $last, $tail_bytes, $total, $slot) =
        $data =~ /\A\Q$root_header\E([0-9]{15}) ([0-9]{15}) ([0-9]{15}) ([0-9]{15}) ([012])\n\z/;
    return unless defined $slot;
    ($first, $last, $tail_bytes, $total) = map { 0 + $_ } ($first, $last, $tail_bytes, $total);
    return unless $first && $first <= $last && $tail_bytes &&
        $total >= $tail_bytes + $last - $first && ($first != $last || $total == $tail_bytes);
    return { first => $first, last => $last, tail_bytes => $tail_bytes, total => $total, slot => $slot };
}

sub open_segment {
    my ($stem, $root, $id, $flags) = @_;
    my $path = $id == $root->{first} && $root->{slot} ? "$stem.head.$root->{slot}" : "$stem.seg.$id";
    my $file = private_file($path, $flags) or return;
    my $size = -s $file;
    return unless defined $size;
    if ($id == $root->{last}) {
        return unless $size >= $root->{tail_bytes};
        $size = $root->{tail_bytes};
        return unless (last_byte($file, $size) // '') eq "\n";
    } else {
        $size -= length($sealed);
        return unless $size > 0 && $size <= $format_max &&
            (read_at($file, $size - 1, 1 + length($sealed)) // '') eq "\n$sealed";
    }
    return ($file, $size);
}

sub path_exists {
    return 1 if lstat($_[0]);
    return 0 if $!{ENOENT};
    return;
}

# Staged IDs above the tail are created in ascending order and removed in
# descending order. Retired IDs below the head are removed in ascending order.
# Both runs stay contiguous even if cleanup dies, so the first gap bounds work.
# An alternate old head is cleaned separately and cannot hide a retired run.
sub cleanup_stages {
    my ($stem, $root) = @_;
    my $last = $root ? $root->{last} : 0;
    my $high = $last;
    ++$high while $high < $format_max && (path_exists("$stem.seg." . ($high + 1)) // return);
    for (my $id = $high; $id > $last; --$id) {
        remove_files("$stem.seg.$id") or return;
    }
    if ($root) {
        my $lo = $root->{first};
        --$lo while $lo > 1 && (path_exists("$stem.seg." . ($lo - 1)) // return);
        for (my $id = $lo; $id < $root->{first}; ++$id) {
            remove_files("$stem.seg.$id") or return;
        }
        if ($root->{slot}) {
            my ($head) = open_segment($stem, $root, $root->{first}, O_RDONLY);
            return unless $head && close($head);
            remove_files("$stem.seg.$root->{first}") or return;
        }
    }
    return remove_files("$stem.stage", "$stem.root.stage",
                        map { "$stem.head.$_" } grep { !$root || $_ != $root->{slot} } (1, 2));
}

sub stage_file {
    my ($path, $data) = @_;
    my $file = private_file($path, O_RDWR | O_CREAT | O_EXCL) or return;
    return write_bytes($file, $data) && names_file($path, $file) && close($file);
}

# Legacy recovery is read-only until the new root has committed. A detached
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

sub migrate_history {
    my ($stem, $source, $size, $new, $limit) = @_;
    my @kept;
    my $total = length($new);
    scan_records($source, $size, sub {
        my $text = record_text($_[0]);
        return 0 unless fits($total + length($text), $limit);
        $total += length($text);
        push @kept, $text;
        return 1;
    }) or return;
    return if $total > $format_max;
    my ($last, $pending) = (1, '');
    for my $text (reverse(@kept), $new) {
        if (length($pending) && length($pending) + length($text) > $target) {
            stage_file("$stem.seg.$last", $pending . $sealed) or return;
            ++$last;
            $pending = '';
        }
        $pending .= $text;
    }
    stage_file("$stem.seg.$last", $pending) or return;
    return {first => 1, last => $last, tail_bytes => length($pending), total => $total, slot => 0};
}

sub extend_history {
    my ($stem, $old, $tail, $new, $limit) = @_;
    my %root = %$old;
    my $bytes = length($new);
    my $total = $root{total} + $bytes;
    my $trim;
    while (!fits($total, $limit)) {
        return if $root{first} > $old->{last};
        my ($file, $size) = $root{first} == $old->{last} ? ($tail, $old->{tail_bytes}) :
            open_segment($stem, $old, $root{first}, O_RDONLY);
        return unless $file && $size <= $total - $bytes;
        my $rest = $total - $size;
        # Only a segment with a potentially fitting suffix needs record reads.
        # Oversized records occupy a segment alone.
        if (fits($rest + 1, $limit) && $size <= $target) {
            my $data = read_at($file, 0, $size) // return;
            while (!fits($total, $limit)) {
                my $start = pos($data) // 0;
                $data =~ /\G$record_pattern/gc or return;
                $total -= pos($data) - $start;
            }
            $trim = substr($data, pos($data));
            last if length $trim;
        }
        $total = $rest;
        ++$root{first};
        $root{slot} = 0;
    }
    return if $total > $format_max;
    my $trim_tail = length($trim // '') && $root{first} == $old->{last};
    my $tail_size = $trim_tail ? length($trim) : $old->{tail_bytes};
    my $keep_tail = $root{first} <= $old->{last};
    my $append = $keep_tail && $tail_size + $bytes <= $target;
    return if !$append && $old->{last} == $format_max;
    if (length($trim // '')) {
        # Use the inactive slot even when trimming past the old head. Recovery
        # knows both slot names without opening or walking the live range.
        $root{slot} = $old->{slot} == 1 ? 2 : 1;
        stage_file("$stem.head.$root{slot}", $trim . ($trim_tail && $append ? $new : $sealed)) or return;
    }
    if ($keep_tail && !$trim_tail) {
        # Neither an append nor a seal overwrites a committed byte. Until the
        # root is replaced readers still stop at the previous tail length.
        sysseek($tail, $tail_size, SEEK_SET) && write_bytes($tail, $append ? $new : $sealed) or return;
    }
    close($tail) or return;
    if ($append) {
        $root{tail_bytes} = $tail_size + $bytes;
    } else {
        ++$root{last};
        stage_file("$stem.seg.$root{last}", $new) or return;
        $root{tail_bytes} = $bytes;
    }
    $root{total} = $total;
    return \%root;
}

sub save_history {
    my ($stem, $log, $log_path, $root, $bytes, $limit) = @_;
    my ($tail, $source, $size);
    if ($root) {
        ($tail, $size) = open_segment($stem, $root, $root->{last}, O_RDWR);
        return 2 unless $tail;
        return 2 if (-s $tail) > $size && !truncate($tail, $size);
    }
    cleanup_stages($stem, $root) or return 2;
    if (!$root) {
        my $status;
        ($status, $source, $size) = legacy_source($log, $stem, 1);
        return $status if $status;
    }
    return 2 unless $bytes <= $format_max && fits($bytes, $limit);
    my $new = read_bytes(\*STDIN, $bytes);
    return 2 unless defined($new) && $new =~ /\A$record_pattern\z/;
    my $next = $root ? extend_history($stem, $root, $tail, $new, $limit) :
                      migrate_history($stem, $source, $size, $new, $limit);
    return 2 unless $next;
    my $path = "$stem.root.stage";
    stage_file($path, root_text($next)) && (!$log || names_file($log_path, $log)) &&
        rename($path, "$stem.root") or return 2;

    # Only now may retired data or the flat log be removed. After a successful
    # rename, cleanup failures are retried by the next writer, not reported as
    # a failed save of an already visible record.
    cleanup_stages($stem, $next) if $root &&
        ($next->{first} != $root->{first} || $next->{slot} != $root->{slot});
    discard_legacy($log, $log_path, $stem);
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
my ($log, $root);
if (lstat($log_path)) {
    $log = private_file($log_path, $flags) or exit($writing ? 2 : 0);
    $status = lock_file($log, $log_path, $kind, \$remaining);
    exit $status if $status;
} else {
    exit 2 unless $!{ENOENT};
}
if (lstat("$stem.root")) {
    $root = read_root($stem) or exit 2;
} else {
    exit 2 unless $!{ENOENT};
}
if ($writing) { exit save_history($stem, $log, $log_path, $root, 0 + $bytes, byte_limit($setting)); }
if (!$root) {
    exit 0 unless $log;
    my ($result, $source, $size) = legacy_source($log, $stem, 0);
    exit $result if $result;
    exit report_history($mode, sub { scan_records($source, $size, $_[0]) });
}
exit report_history($mode, sub {
    my ($visit) = @_;
    my $more = 1;
    my $total = 0;
    for (my $id = $root->{last}; $id >= $root->{first}; --$id) {
        my ($file, $size) = open_segment($stem, $root, $id, O_RDONLY);
        return unless $file;
        $total += $size;
        return if $total > $root->{total};
        scan_records($file, $size, sub { $more = $visit->($_[0]) }) or return;
        return $total == $root->{total} if $id == $root->{first};
        return 1 unless $more;
    }
    return;
});
