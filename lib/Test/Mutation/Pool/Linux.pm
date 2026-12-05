package Test::Mutation::Pool::Linux;
use v5.36;
use Config          qw(%Config);
use Errno           ();
use Types::Standard qw(ArrayRef Bool);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Types qw(PosixChildPid);

our $VERSION = '0.001';

my %CALLS               = ( x86_64 => [ 157, 247 ], aarch64 => [ 167, 95 ] );
my $SET_CHILD_SUBREAPER = 36;
my $GET_CHILD_SUBREAPER = 37;
my $POLL_EXIT           = 0x01000000 | 4 | 1;                                   # WNOWAIT, WEXITED and WNOHANG.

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
    return unless defined $status && $status =~ /^NStgid:[ \t]+\Q$$\E[ \t]*$/m;
    my $raw = _read_proc("/proc/self/task/$$/children");
    return unless defined $raw;
    my @pids = split ' ', $raw;
    for my $pid (@pids) {
        return unless $pid =~ /\A[1-9][0-9]*\z/ && PosixChildPid->check($pid);
        return if $pid == $$;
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
    my ( undef, $error ) = _waitid( 0, 0 );
    return 1 unless $error;
    return 0 if $error == Errno::ECHILD();
    return _wait_error($error);
}

signature_for children => ( positional => [], returns => ArrayRef [PosixChildPid] );

sub children () {
    my $local = _calls() ? _children() : undef;
    return $local if ref $local eq 'ARRAY';
    return Test::Mutation::Error::raise( 'process-wait-failed',
        reason => 'cannot read local child process identifiers' );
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

=head2 children

Returns an array reference of direct child PIDs visible in the supervisor's PID namespace.
A concurrent exit can omit a live child from the list.

=cut
