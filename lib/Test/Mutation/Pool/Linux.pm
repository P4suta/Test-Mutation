package Test::Mutation::Pool::Linux;
use v5.36;
use Config          qw(%Config);
use Errno           ();
use IO::Handle      ();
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
    return unless $^O eq 'linux' && $Config{ptrsize} == 8 && $Config{longsize} == 8;
    my ($cpu) = split /-/, $Config{archname};
    return $CALLS{$cpu};
}

sub _read_proc ($path) {
    open my $handle, '<:raw', $path or return;
    local $/ = undef;
    my $text = readline $handle;
    return if $handle->error;
    return unless close $handle;
    return $text // q{};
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

sub _waitid ( $number, $kind, $pid ) {
    while (1) {

        # Linux LP64 places si_pid after the aligned signal header in siginfo_t.
        my $info = "\0" x 128;
        return ( unpack( 'x16l', $info ), 0 ) if syscall( $number, $kind, $pid, $info, $POLL_EXIT, 0 ) == 0;
        my $error = 0 + $!;
        return ( 0, $error ) unless $error == Errno::EINTR();
    }
    return;
}

signature_for adopt => ( positional => [], returns => Bool );

sub adopt () {
    my $calls = _calls();
    return 0 unless $calls && defined _children();
    my ( $prctl, $waitid ) = @$calls;
    my ( undef,  $error )  = _waitid( $waitid, 0, 0 );
    return 0 if $error && $error != Errno::ECHILD();
    return 0 if syscall( $prctl, $SET_CHILD_SUBREAPER, 1, 0, 0, 0 ) != 0;
    my $active = pack 'i', 0;
    return 1 if syscall( $prctl, $GET_CHILD_SUBREAPER, $active, 0, 0, 0 ) == 0 && unpack( 'i', $active ) == 1;
    syscall( $prctl, $SET_CHILD_SUBREAPER, 0, 0, 0, 0 ) == 0
      or Test::Mutation::Error::raise( 'process-unstartable', reason => "$!" );
    return 0;
}

signature_for children => ( positional => [], returns => ArrayRef [PosixChildPid] );

sub children () {
    return _children()
      // Test::Mutation::Error::raise( 'process-wait-failed', reason => 'cannot read local child process identifiers' );
}

1;

__END__

=head1 NAME

Test::Mutation::Pool::Linux - observe children adopted by a Linux supervisor

=head1 FUNCTIONS

=head2 adopt

Enables and verifies child adoption in the calling supervisor on a supported Linux ABI.
Returns false if the kernel cannot supply the required observations.

=head2 children

Returns an array reference of direct child PIDs visible in the supervisor's PID namespace.
A concurrent exit can omit a live child from the list.

=cut
