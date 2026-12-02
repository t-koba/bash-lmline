use strict;
use warnings;
use Fcntl qw(:flock :seek O_RDONLY O_RDWR O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK F_SETFD S_ISDIR S_ISREG);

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

sub copy_bytes {
    my ($from, $to, $size) = @_;
    sysseek($from, 0, SEEK_SET) or return;
    while ($size) {
        my $data = read_bytes($from, $size < 65536 ? $size : 65536);
        defined($data) && write_bytes($to, $data) or return;
        $size -= length($data);
    }
    return 1;
}

sub write_at {
    my ($file, $offset, $data) = @_;
    return sysseek($file, $offset, SEEK_SET) && write_bytes($file, $data);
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

# Never leave an empty file or a trailing LF mid-rewrite: older writers see
# either as permission to append. Install a non-LF at both the old and new
# endpoints before shrinking; growing the file supplies a zero-filled end.
sub rewrite_log {
    my ($log, $size, $body) = @_;
    my $old = -s $log;
    return unless defined $old;
    return if $old && !write_at($log, $old - 1, "\0");
    return if $size < $old && !write_at($log, $size - 1, "\0");
    return truncate($log, $size) && sysseek($log, 0, SEEK_SET) && $body->() &&
           write_at($log, $size - 1, "\n");
}

sub restore_log {
    my ($log, $backup, $size) = @_;
    return rewrite_log($log, $size, sub { copy_bytes($backup, $log, $size - 1) });
}

# Discover whole records newest-first. Read backwards in blocks so show and
# compaction need only the relevant suffix, even on an unbounded legacy log.
# A record must have its six field markers in order, with each line LF-ended.
sub scan_records {
    my ($log, $end, $visit) = @_;
    my @fields = qw(candidate= original= mode= cwd= timestamp= id=);
    my (@fragments, @record);
    my $drop = 1; # After the last LF there is either nothing or an incomplete line.
    my $line = sub {
        my ($line) = @_;
        return 1 if $line eq '';
        if (index($line, $fields[@record]) != 0) {
            @record = ();
            return 1 if index($line, $fields[0]) != 0;
        }
        push @record, $line;
        return 1 if @record < @fields;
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

sub write_history {
    my ($lock, $log, $log_path, $sidecar, $bytes, $limit) = @_;
    my $stage_path = "$sidecar.stage";
    my $backup_path = "$sidecar.backup";
    my $owner_path = "$backup_path.owner";
    return 2 unless remove_files($stage_path);
    my $size = -s $log;
    return 2 unless defined $size;
    my $tail = last_byte($log, $size);
    return 2 unless defined $tail;
    if ($size && $tail ne "\n") {
        return 76 unless backup_owner_state($log, $owner_path);
        my $backup;
        ($backup, $size) = complete_backup($backup_path) or return 2;
        restore_log($log, $backup, $size) or return 2;
    }
    remove_files($backup_path, $owner_path) or return 2;
    return 2 unless fits($bytes, $limit);
    if (fits($size + $bytes, $limit)) {
        # The child inherits both locks even if the shell and Perl die.
        sysseek($log, 0, SEEK_END) && fcntl($log, F_SETFD, 0) &&
            fcntl($lock, F_SETFD, 0) or return 2;
        open STDOUT, '>&', $log or return 2;
        return (system { 'dd' } 'dd', "obs=$bytes") == 0 ? 0 : 2;
    }

    my $new = read_bytes(\*STDIN, $bytes);
    return 2 unless defined($new) && substr($new, -1) eq "\n";
    my @kept = ($new);
    my $retained_size = $bytes;
    scan_records($log, $size, sub {
        my $record = record_text($_[0]);
        return 0 unless fits($retained_size + length($record), $limit);
        push @kept, $record;
        $retained_size += length($record);
        return 1;
    }) or return 2;

    # Publish only a complete stage; until rename the old file is untouched.
    my $stage = private_file($stage_path, O_RDWR | O_CREAT | O_EXCL) or return 2;
    my $written = 1;
    my $buffer = '';
    for my $record (reverse @kept) {
        if (length($buffer) + length($record) > 65536) {
            $written = write_bytes($stage, $buffer) or last;
            $buffer = '';
        }
        if (length($record) > 65536) {
            $written = write_bytes($stage, $record) or last;
        } else {
            $buffer .= $record;
        }
    }
    $written = write_bytes($stage, $buffer) if $written && length($buffer);
    if ($written && names_file($stage_path, $stage) && close($stage) &&
            names_file($log_path, $log) && rename($stage_path, $log_path)) {
        return 0;
    }
    remove_files($stage_path);
    return 2;
}

sub read_history {
    my ($mode, $log, $sidecar) = @_;
    my $backup_path = "$sidecar.backup";
    my $owner_path = "$backup_path.owner";
    my $size = -s $log;
    return 2 unless defined $size;
    my $tail = last_byte($log, $size);
    return 2 unless defined $tail;
    if ($size && $tail ne "\n") {
        if (lstat($backup_path)) {
            # Use only a backup bound to this locked inode. A detached backup
            # must not hide the complete prefix of a replacement log.
            my $owned = backup_owner_state($log, $owner_path);
            return 2 unless defined $owned;
            if ($owned) {
                my ($backup, $backup_size) = complete_backup($backup_path) or return 2;
                return report_history($mode, $backup, $backup_size);
            }
        } else {
            return 2 unless $!{ENOENT};
        }
    }
    return report_history($mode, $log, $size);
}

sub report_history {
    my ($mode, $log, $size) = @_;
    my (@shown, %counts, $total);
    $total = 0;
    scan_records($log, $size, sub {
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
my $sidecar = "$dir/.suggestions.log";
# Serialize across a rename, then also lock the log for inode-based clients.
my $kind = $writing ? LOCK_EX : LOCK_SH;
my $remaining = 1200; # About 30 seconds across both locks.
my $lock_path = "$sidecar.lock";
my $lock = private_file($lock_path, ($writing ? O_RDWR : O_RDONLY) | O_CREAT) or exit 2;
my $status = lock_file($lock, $lock_path, $kind, \$remaining);
exit $status if $status;
my $log = private_file($log_path, $writing ? O_RDWR : O_RDONLY) or exit($writing ? 2 : 0);
$status = lock_file($log, $log_path, $kind, \$remaining);
exit $status if $status;
if ($writing) { exit write_history($lock, $log, $log_path, $sidecar, 0 + $bytes, byte_limit($setting)); }
exit read_history($mode, $log, $sidecar);
