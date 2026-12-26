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

sub save_wait_ms {
    my $ms = shift // '';
    $ms =~ s/\A0+(?=[0-9])//;
    return $ms =~ /\A[0-9]+\z/ && fits($ms, '30000') ? $ms : 250;
}

sub lock_file {
    my ($file, $path, $kind, $remaining) = @_;
    until (flock($file, $kind | LOCK_NB)) {
        next if $!{EINTR};
        return 2 unless $!{EWOULDBLOCK} || $!{EAGAIN};
        return 75 unless $$remaining;
        my $delay = $$remaining < 25 ? $$remaining : 25;
        $$remaining -= $delay;
        select undef, undef, undef, $delay / 1000;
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
    # An owned backup is trusted only when every byte belongs to a record.
    my $covered = 0;
    scan_records($backup, $size, sub {
        $covered += length($_) + 1 for @{$_[0]};
        return 1;
    }) or return;
    return unless $covered == $size;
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
# An empty root has zero bytes and anchors cleanup at the former tail.
sub root_text {
    my ($root) = @_;
    return $root_header . sprintf("%015d %015d %015d %015d %d\n",
                                  @{$root}{@root_fields}, $root->{slot});
}

sub read_root {
    my ($file) = @_;
    my $size = length(root_text({map { $_ => 0 } @root_fields, 'slot'}));
    return unless (-s $file) == $size;
    my $data = read_bytes($file, $size) // return;
    my ($first, $last, $tail_bytes, $total, $slot) =
        $data =~ /\A\Q$root_header\E([0-9]{15}) ([0-9]{15}) ([0-9]{15}) ([0-9]{15}) ([012])\n\z/;
    return unless defined $slot;
    ($first, $last, $tail_bytes, $total) = map { 0 + $_ } ($first, $last, $tail_bytes, $total);
    return unless $first && $first <= $last && ($tail_bytes ?
        $total >= $tail_bytes + $last - $first && ($first != $last || $total == $tail_bytes) :
        !$total && !$slot && $first == $last);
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

# The prior index orders committed prefixes oldest first; IDs were reused.
sub read_index {
    my ($stem) = @_;
    my $file = private_file("$stem.index", O_RDONLY) or return;
    my $size = -s $file;
    return unless defined $size;
    my $data = read_bytes($file, $size) // return;
    $data =~ s/\Almline-history-v1\n// or return;
    my (@entries, %seen);
    while ($data =~ /\G([1-9][0-9]*) ([1-9][0-9]*)\n/gc) {
        return if $seen{$1}++;
        push @entries, [$1, $2];
    }
    return unless @entries && pos($data) == length($data);
    return \@entries;
}

sub scan_complete {
    my ($file, $size, $visit, $more) = @_;
    my $unread = $size;
    return scan_records($file, $size, sub {
        $unread -= 1 + length($_) for @{$_[0]};
        $$more = $visit->($_[0]) if $$more;
        return 1;
    }) && $unread == 0;
}

sub scan_index {
    my ($stem, $index, $visit, $all) = @_;
    my $more = 1;
    for my $entry (reverse @$index) {
        my ($id, $size) = @$entry;
        my $file = private_file("$stem.seg.$id", O_RDONLY) or return;
        my $actual = -s $file;
        return unless defined($actual) && fits($size, $actual);
        $size = 0 + $size;
        return unless (last_byte($file, $size) // '') eq "\n";
        scan_complete($file, $size, $visit, \$more) or return;
        last unless $all || $more;
    }
    return 1;
}

sub in_range {
    my ($id, $root) = @_;
    return $root->{total} && fits($id, $format_max) && $id >= $root->{first} && $id <= $root->{last};
}

# Only an indexed upgrade inventories the directory. Validate the namespace
# before removing anything; the published range and old IDs must be disjoint.
sub upgrade_ids {
    my ($dir, $stem) = @_;
    opendir(my $files, $dir) or return;
    my @ids = map { /\A\.suggestions\.log\.seg\.([1-9][0-9]*)\z/ ? $1 : () } readdir $files;
    closedir($files) or return;
    for my $id (@ids) {
        return unless private_regular(lstat("$stem.seg.$id"));
    }
    for my $path (map { "$stem.$_" } qw(index.stage root.stage stage)) {
        my @st = lstat($path);
        return unless @st ? private_regular(@st) : $!{ENOENT};
    }
    return \@ids;
}

sub recover_upgrade {
    my ($stem, $index, $ids) = @_;
    my $pending = path_exists("$stem.upgrade") // return;
    if ($pending) {
        my $mark = private_file("$stem.upgrade", O_RDONLY) or return;
        my $plan = read_root($mark) or return;
        return if $plan->{slot} || grep { in_range($_->[0], $plan) } @$index;
        remove_files(map { "$stem.seg.$_" } grep { in_range($_, $plan) } @$ids) or return;
        @$ids = grep { !in_range($_, $plan) } @$ids;
    }
    # The plan is linked here only after its complete contents are written,
    # and no segment is staged until that link exists.
    return remove_files("$stem.root.stage", "$stem.upgrade");
}

sub finish_upgrade {
    my ($dir, $stem, $root) = @_;
    my $pending = path_exists("$stem.upgrade") // return;
    my $indexed = path_exists("$stem.index") // return;
    return !$indexed unless $pending;
    my $mark = private_file("$stem.upgrade", O_RDONLY) or return;
    return unless names_file("$stem.root", $mark) && !$root->{slot};
    if ($indexed) {
        my $index = read_index($stem) or return;
        return if grep { in_range($_->[0], $root) } @$index;
        my $ids = upgrade_ids($dir, $stem) or return;
        # A missing or unsafe replacement must not retire the old data.
        my @live = grep { in_range($_, $root) } @$ids;
        return unless @live == ($root->{total} ? $root->{last} - $root->{first} + 1 : 0);
        my $total = 0;
        for my $id (@live) {
            my ($file, $size) = open_segment($stem, $root, $id, O_RDONLY);
            return unless $file;
            $total += $size;
            return if $total > $root->{total};
        }
        return unless $total == $root->{total};
        remove_files((map { "$stem.seg.$_" } grep { !in_range($_, $root) } @$ids),
                     "$stem.stage", "$stem.index.stage", "$stem.index") or return;
    }
    return remove_files("$stem.upgrade");
}

# Staged IDs above the tail are created in ascending order and removed in
# descending order. Retired IDs below the head are removed in ascending order.
# Both runs stay contiguous even if cleanup dies, so the first gap bounds work.
# An alternate old head is cleaned separately and cannot hide a retired run.
sub cleanup_stages {
    my ($stem, $root) = @_;
    # The empty root owns no segment, including the one at its anchor.
    my $last = $root ? $root->{last} - ($root->{total} ? 0 : 1) : 0;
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
        return (2) if !$writing && !lstat($backup_path) && !$!{ENOENT};
        my $owned = backup_owner_state($log, "$backup_path.owner");
        return ($writing ? 76 : 2) unless defined $owned;
        if ($owned) {
            my @backup = complete_backup($backup_path) or return (2);
            return (0, @backup);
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
    my ($dir, $stem, $index, $scan, $new, $limit) = @_;
    my @kept;
    my $total = length($new);
    $scan->(sub {
        my $text = record_text($_[0]);
        return 0 unless fits($total + length($text), $limit);
        $total += length($text);
        push @kept, $text;
        return 1;
    }) or return;
    unshift @kept, $new;
    return stage_history($dir, $stem, undef, $index, \@kept, $total);
}

sub stage_history {
    my ($dir, $stem, $root, $index, $kept, $total) = @_;
    return if $total > $format_max;
    my @parts;
    my $pending = '';
    while (@$kept) {
        my $text = pop @$kept;
        if (length($pending) && length($pending) + length($text) > $target) {
            push @parts, $pending . $sealed;
            $pending = '';
        }
        $pending .= $text;
    }
    push @parts, $pending if length $pending;

    # Never overwrite a live file. An empty root can start at its anchor.
    my $first = $root ? $root->{last} + ($root->{total} && $total ? 1 : 0) : 1;
    if ($index) {
        my $ids = upgrade_ids($dir, $stem) or return;
        recover_upgrade($stem, $index, $ids) or return;
        # Find a gap wide enough to keep the old files in place until commit.
        if (@parts) {
            for my $id (sort { $a <=> $b } grep { fits($_, $format_max) } @$ids) {
                last if $id >= $first + @parts;
                $first = $id + 1;
            }
        }
    }
    my $last = $first + (@parts ? $#parts : 0);
    return if $last > $format_max;
    my $next = { first => $first, last => $last, tail_bytes => length($pending), total => $total, slot => 0 };
    if ($index) {
        my $stage = "$stem.root.stage";
        # Before commit this link records which uncommitted IDs can be removed.
        # After rename it identifies the exact root that authorizes retirement.
        stage_file($stage, root_text($next)) && link($stage, "$stem.upgrade") or return;
    }
    for my $offset (0 .. $#parts) {
        stage_file("$stem.seg." . ($first + $offset), $parts[$offset]) or return;
    }
    return $next;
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
    my ($dir, $stem, $log, $log_path, $root, $index, $bytes, $limit) = @_;
    my ($tail, $size, $scan);
    if ($root) {
        if ($root->{total}) {
            ($tail, $size) = open_segment($stem, $root, $root->{last}, O_RDWR);
            return 2 unless $tail;
        }
        finish_upgrade($dir, $stem, $root) or return 2;
        return 2 if $tail && (-s $tail) > $size && !truncate($tail, $size);
    }
    if ($index) {
        $scan = sub { scan_index($stem, $index, $_[0], 1) };
    } else {
        cleanup_stages($stem, $root) or return 2;
        if (!$root) {
            my ($status, $source, $size) = legacy_source($log, $stem, 1);
            return $status if $status;
            $scan = sub { scan_records($source, $size, $_[0]) };
        }
    }
    return 2 unless $bytes <= $format_max && fits($bytes, $limit);
    my $new = read_bytes(\*STDIN, $bytes);
    return 2 unless defined($new) && $new =~ /\A$record_pattern\z/;
    my $next = $tail ? extend_history($stem, $root, $tail, $new, $limit) :
               $root ? stage_history($dir, $stem, $root, undef, [$new], $bytes) :
                       migrate_history($dir, $stem, $index, $scan, $new, $limit);
    return publish_history($dir, $stem, $log, $log_path, $root, $index, $next);
}

sub forget_history {
    my ($dir, $stem, $log, $log_path, $root, $index, $id, $scan) = @_;
    my @kept;
    my ($matches, $total) = (0, 0);
    my $key = "id=$id";
    $scan->(sub {
        if ($_[0]->[-1] eq $key) {
            ++$matches;
        } else {
            my $text = record_text($_[0]);
            $total += length($text);
            push @kept, $text;
        }
        return 1;
    }) or return 2;
    # A missing or ambiguous ID must not prepare or publish a change.
    return 1 unless $matches == 1;
    # Do not reapply the write cap: forget removes only the requested record.
    return replace_history($dir, $stem, $log, $log_path, $root, $index, \@kept, $total);
}

sub replace_history {
    my ($dir, $stem, $log, $log_path, $root, $index, $kept, $total) = @_;
    return 2 if $root && !finish_upgrade($dir, $stem, $root);
    return 2 if !$index && !cleanup_stages($stem, $root);
    # Clearing a committed empty root only retries interrupted cleanup.
    return discard_legacy($log, $log_path, $stem) ? 0 : 2 if $root && !$root->{total} && !$total;
    my $next = stage_history($dir, $stem, $root, $index, $kept, $total);
    return publish_history($dir, $stem, $log, $log_path, $root, $index, $next);
}

sub publish_history {
    my ($dir, $stem, $log, $log_path, $root, $index, $next) = @_;
    return 2 unless $next;
    my $path = "$stem.root.stage";
    ($index || stage_file($path, root_text($next))) && (!$log || names_file($log_path, $log)) &&
        rename($path, "$stem.root") or return 2;

    # Only now may retired data or the flat log be removed. After a successful
    # rename, cleanup failures are retried by the next writer, not reported as
    # a failed mutation of already visible history.
    finish_upgrade($dir, $stem, $next) if $index;
    cleanup_stages($stem, $next) if $root &&
        (!$next->{total} || $next->{first} != $root->{first} || $next->{slot} != $root->{slot});
    discard_legacy($log, $log_path, $stem);
    return 0;
}

sub report_history {
    my ($mode, $scan) = @_;
    my (@shown, %counts);
    my $total = 0;
    my $show = $mode ne 'tendencies';
    $scan->(sub {
        if ($show) {
            push @shown, record_text($_[0]);
            return $mode eq 'show-all' || @shown < 7;
        }
        my $mode_name = substr($_[0]->[2], length('mode='));
        if (length $mode_name) { ++$counts{$mode_name}; ++$total; }
        return 1;
    }) or return 2;
    if ($show) {
        print reverse @shown;
    } else {
        print "total=$total\n", map { "$_=$counts{$_}\n" } sort keys %counts;
    }
    return 0;
}

sub scan_root {
    my ($stem, $root, $visit, $all) = @_;
    return 1 unless $root->{total};
    my $more = 1;
    my $total = 0;
    for (my $id = $root->{last}; $id >= $root->{first}; --$id) {
        my ($file, $size) = open_segment($stem, $root, $id, O_RDONLY);
        return unless $file;
        $total += $size;
        return if $total > $root->{total};
        if ($all) {
            scan_complete($file, $size, $visit, \$more) or return;
        } else {
            scan_records($file, $size, sub { $more = $visit->($_[0]) }) or return;
            return 1 if !$more && $id != $root->{first};
        }
    }
    return $total == $root->{total};
}

my ($mode, $dir, $argument, $setting) = @ARGV;
exit 2 unless defined($mode) && defined($dir);
if ($mode eq 'save-wait') { print save_wait_ms($dir); exit 0; }
if ($mode eq 'limit') { print byte_limit($dir); exit 0; }
exit 2 unless $mode =~ /\A(?:write|forget|clear|show|show-all|tendencies)\z/;
my $forget = $mode eq 'forget';
my $clear = $mode eq 'clear';
exit 2 if $forget && @ARGV != 3;
exit 2 if $clear && @ARGV != 2;
my $writing = $mode eq 'write' || $forget || $clear;
my @st = lstat($dir);
exit 0 if $clear && !@st && $!{ENOENT};
exit($writing ? 2 : 0) unless @st && S_ISDIR($st[2]) && ($st[2] & 07777) == 0700 && $st[4] == $>;
umask 0077;
my $log_path = "$dir/suggestions.log";
my $stem = "$dir/.suggestions.log";
my $flags = $writing ? O_RDWR : O_RDONLY;
my $kind = $writing ? LOCK_EX : LOCK_SH;
# One retry budget across both locks; optional widget saves favor responsiveness.
my $remaining = $mode eq 'write' ? save_wait_ms($ARGV[4]) : 30000;
my $lock_path = "$stem.lock";
my $lock = private_file($lock_path, $flags | O_CREAT) or exit 2;
my $status = lock_file($lock, $lock_path, $kind, \$remaining);
exit $status if $status;
my ($log, $root, $index);
if (lstat($log_path)) {
    $log = private_file($log_path, $flags) or exit($writing ? 2 : 0);
    $status = lock_file($log, $log_path, $kind, \$remaining);
    exit $status if $status;
} else {
    exit 2 unless $!{ENOENT};
}
if (path_exists("$stem.root") // exit 2) {
    my $file = private_file("$stem.root", O_RDONLY) or exit 2;
    $root = read_root($file) or exit 2;
} elsif (path_exists("$stem.index") // exit 2) {
    $index = read_index($stem) or exit 2;
} else {
    exit 2 if path_exists("$stem.upgrade") // 1;
}
if ($mode eq 'write') {
    exit save_history($dir, $stem, $log, $log_path, $root, $index, 0 + $argument, byte_limit($setting));
}
my $all = $mode ne 'show';
my $scan;
if ($index) {
    $scan = sub { scan_index($stem, $index, $_[0], $all) };
} elsif ($root) {
    $scan = sub { scan_root($stem, $root, $_[0], $all) };
} else {
    exit($forget ? 1 : 0) unless $log || $clear;
    my ($result, $source, $size) = legacy_source($log, $stem, $writing);
    exit $result if $result;
    if ($clear) {
        my $more = 1;
        $scan = sub { scan_complete($source, $size, $_[0], \$more) };
    } else {
        $scan = sub { scan_records($source, $size, $_[0]) };
    }
}
exit forget_history($dir, $stem, $log, $log_path, $root, $index, $argument, $scan) if $forget;
if ($clear) {
    $scan->(sub { 0 }) or exit 2;
    exit replace_history($dir, $stem, $log, $log_path, $root, $index, [], 0);
}
exit report_history($mode, $scan);
