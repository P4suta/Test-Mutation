package Test::Mutation::Pool::Linux;
use v5.36;
use Config          qw(%Config);
use Errno           ();
use Types::Standard qw(ArrayRef Bool Dict Enum Int);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Types qw(PosixChildPid);

our $VERSION = '0.001';

my %CALLS               = ( x86_64 => [ 157, 247 ], aarch64 => [ 167, 95 ] );
my $SET_CHILD_SUBREAPER = 36;
my $GET_CHILD_SUBREAPER = 37;
my $POLL_EXIT           = 0x01000000 | 4 | 1;                                   # WNOWAIT, WEXITED and WNOHANG.
my $CHILD_PRESENCE =
  Dict [ kind => Enum [qw(present empty)] ] | Dict [ kind => Enum ['failed'], error => Int ];
my $CHILD_SNAPSHOT = Dict [ kind => Enum ['snapshot'], children => ArrayRef [PosixChildPid] ] |
  Dict [ kind => Enum ['failed'], error => Int ];

sub _calls () {
    return unless $^O eq 'linux' && $Config{ptrsize} == 8 && $Config{longsize} == 8 && $Config{intsize} == 4;
    my ($cpu) = split /-/, $Config{archname};
    return $CALLS{$cpu};
}

sub _read_proc ($path) {
    open my $handle, '<:raw', $path or return;
    my $text = q{};
    while (1) {
        my $count = sysread $handle, my $chunk, 8192;
        next if !defined $count && $! == Errno::EINTR();
        return unless defined $count;
        last   unless $count;
        $text .= $chunk;
    }
    return unless close $handle;
    return $text;
}

sub _children () {
    my $status = _read_proc('/proc/self/status');
    if ( !defined $status ) {
        $! ||= Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    }
    if ( $status !~ /^NStgid:[ \t]+\Q$$\E[ \t]*$/m ) {
        $! = Errno::EIO();      ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    }
    my $raw = _read_proc("/proc/self/task/$$/children");
    if ( !defined $raw ) {
        $! ||= Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    }
    my @pids = split ' ', $raw;
    for my $pid (@pids) {
        if ( $pid !~ /\A[1-9][0-9]*\z/ || !PosixChildPid->check($pid) || $pid == $$ ) {
            $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        }
    }
    return \@pids;
}

sub _waitid ( $kind, $pid, $calls = _calls() ) {
    return ( 0, Errno::ENOSYS() ) unless $calls;
    while (1) {

        # Linux LP64 places si_pid after the aligned signal header in siginfo_t.
        my $info = "\0" x 128;
        return ( unpack( 'x16l', $info ), 0 ) if syscall( $calls->[1], $kind, 0 + $pid, $info, $POLL_EXIT, 0 ) == 0;
        my $error = 0 + $!;
        return ( 0, $error ) unless $error == Errno::EINTR();
    }
    return;
}

signature_for adopt => ( positional => [], returns => Bool );

sub adopt () {
    my $calls = _calls();
    return 0 unless $calls && defined _children();
    my $prctl = $calls->[0];
    my ( undef, $error ) = _waitid( 0, 0, $calls );
    return 0 if $error && $error != Errno::ECHILD();
    return 0 if syscall( $prctl, $SET_CHILD_SUBREAPER, 1, 0, 0, 0 ) != 0;
    my $active = pack 'i', 0;
    return 1 if syscall( $prctl, $GET_CHILD_SUBREAPER, $active, 0, 0, 0 ) == 0 && unpack( 'i', $active ) == 1;
    syscall( $prctl, $SET_CHILD_SUBREAPER, 0, 0, 0, 0 ) == 0
      or Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" );
    return 0;
}

sub _wait_error ($error) {
    local $! = $error;
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$!" );
}

signature_for exited => ( positional => [PosixChildPid], returns => Bool );

sub exited ($pid) {
    my ( $reported, $error ) = _waitid( 1, $pid );
    return _wait_error($error) if $error;
    return 0 unless $reported;
    return 1 if $reported == $pid;
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => 'the kernel returned a different child PID' );
}

signature_for has_children => ( positional => [], returns => Bool );

sub has_children () {
    my $presence = child_presence();
    return 1 if $presence->{kind} eq 'present';
    return 0 if $presence->{kind} eq 'empty';
    return _wait_error( $presence->{error} );
}

signature_for child_presence => ( positional => [], returns => $CHILD_PRESENCE );

sub child_presence () {
    my ( undef, $error ) = _waitid( 0, 0 );
    return { kind => 'present' } unless $error;
    return { kind => 'empty' } if $error == Errno::ECHILD();
    return { kind => 'failed', error => $error };
}

signature_for children => ( positional => [], returns => ArrayRef [PosixChildPid] );

sub children () {
    my $snapshot = child_snapshot();
    return $snapshot->{children} if $snapshot->{kind} eq 'snapshot';
    return _wait_error( $snapshot->{error} );
}

signature_for child_snapshot => ( positional => [], returns => $CHILD_SNAPSHOT );

sub child_snapshot () {
    return { kind => 'failed', error => Errno::ENOSYS() } unless _calls();
    local $! = 0;
    my $local = _children();
    return { kind => 'snapshot', children => $local } if ref $local eq 'ARRAY';
    return { kind => 'failed',   error    => 0 + $! || Errno::EIO() };
}

1;

__END__

=head1 NAME

Test::Mutation::Pool::Linux - observe children adopted by a Linux supervisor

=head1 FUNCTIONS

=head2 adopt

Enables and verifies child adoption in the calling supervisor on a supported Linux ABI.
Returns false if the kernel cannot supply the required observations.

=head2 exited

Returns true if the specified direct child has exited.
Leaves the child's exit status available for collection.
Raises a process wait error if the PID does not identify a child of the supervisor.

=head2 has_children

Returns true while the kernel reports a child of the supervisor, including an exited child awaiting collection.
Returns false when the kernel reports C<ECHILD>.

=head2 child_presence

Returns a typed observation that distinguishes a present child, an empty supervisor and a failed kernel query.

=head2 children

Returns an array reference of direct child PIDs visible in the supervisor's PID namespace.
A concurrent exit can omit a live child from the list.

=head2 child_snapshot

Returns one typed snapshot of the visible direct child PIDs or the error that prevented a complete snapshot.

=cut
