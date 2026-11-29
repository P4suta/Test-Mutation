package Test::Mutation::Workspace::Processes;
use v5.36;
use Fcntl           qw(:DEFAULT :flock F_SETFD);
use Time::HiRes     ();
use Types::Standard qw(Bool FileHandle Maybe Str);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;

our $VERSION = '0.001';

my $MARKER = "Test::Mutation workspace\n";

signature_for marker => ( positional => [FileHandle], returns => Maybe [Str] );

sub marker ($file) {
    return $MARKER if $^O eq 'MSWin32';
    my @stat = stat $file;
    return unless @stat;
    return "$MARKER$stat[0]:$stat[1]\n";
}

signature_for inherit => ( positional => [Str], returns => FileHandle );

sub inherit ($path) {
    sysopen my $file, $path, O_RDONLY | O_NOFOLLOW
      or Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => "$!" );
    flock $file, LOCK_SH or Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => "$!" );
    fcntl $file, F_SETFD, 0 or Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => "$!" );
    return $file;
}

signature_for finish => ( positional => [ Str, Maybe [Str], { default => undef } ], returns => Bool );

sub finish ( $path, $expected = undef ) {
    return -f $path && !-l $path && ( !defined $expected || $expected eq $MARKER ) if $^O eq 'MSWin32';
    return 0 unless sysopen my $file, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK;
    return 0 unless -f $file;
    if ( defined $expected ) {
        my $actual = marker($file);
        return 0 if !defined $actual || $actual ne $expected;
    }
    return 0 unless _exclusive($file);
    my @named  = lstat $path;
    my @locked = stat $file;
    return @named && @locked && $named[0] == $locked[0] && $named[1] == $locked[1];
}

sub _exclusive ($file) {
    return 1 if flock $file, LOCK_EX | LOCK_NB;
    my $until = Time::HiRes::time() + 1;

    while ( Time::HiRes::time() < $until ) {
        return 1 if flock $file, LOCK_EX | LOCK_NB;
        Time::HiRes::sleep(0.01);
    }
    return 0;
}

1;

__END__

=head1 NAME

Test::Mutation::Workspace::Processes - wait for inherited workspace leases to close

=head1 SYNOPSIS

    my $lease = Test::Mutation::Workspace::Processes::inherit($path);
    Test::Mutation::Workspace::Processes::finish($path);

=head1 FUNCTIONS

=head2 marker

Returns the workspace owner marker for the opened lease.
On POSIX the marker identifies the lease by its device and inode.

=head2 inherit

Opens a shared lock for a test process and keeps its descriptor open across C<exec>.
Forked descendants inherit the descriptor even when they leave the test process group.

=head2 finish

On POSIX, returns true when the driver acquires an exclusive lock.
An optional owner marker must match the opened lease.
After the wait, the lease path must still name the locked file.
If a shared lease remains open after one second, returns false so the workspace can be reclaimed later.
On Windows, the Job Object controls process lifetime and C<finish> checks the lease file.

=cut
