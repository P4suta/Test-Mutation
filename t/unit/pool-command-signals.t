use v5.36;
use Test2::V0;
use Cwd   ();
use Errno ();
use POSIX ();
use lib 't/lib';
use Capability;
use FixtureProcess qw(deliver_signal);

our $interrupt_at_birth;    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::fork = sub {
        my $command = ( caller 0 )[0] eq 'Test::Mutation::Pool::Posix'
          && ( ( caller 1 )[3] || q{} ) eq 'Test::Mutation::Pool::Posix::_supervise';
        my $child = CORE::fork();
        return $child unless defined $child && $child == 0 && $command && $interrupt_at_birth;
        deliver_signal('TERM') or POSIX::_exit(126);
        return $child;
    };
}

use Test::Mutation::Pool;
use Test::Mutation::Try;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX command inherits a signal mask at fork' );

my $read_mask = <<'PERL';
use POSIX ();
my $mask = POSIX::SigSet->new;
defined POSIX::sigprocmask(POSIX::SIG_BLOCK(), POSIX::SigSet->new, $mask) or die "read signal mask: $!";
print join ',', map { $mask->ismember($_) } POSIX::SIGTERM(), POSIX::SIGUSR1();
PERL

sub capture () {
    return Test::Mutation::Pool::capture( [ $^X, '-e', $read_mask ], Cwd::getcwd() );
}

my $previous = POSIX::SigSet->new;
my $term     = POSIX::SigSet->new( POSIX::SIGTERM() );
my $other    = POSIX::SigSet->new( POSIX::SIGUSR1() );
defined POSIX::sigprocmask( POSIX::SIG_BLOCK(), $other, $previous ) or die "save signal mask: $!";

Test::Mutation::Try::with_cleanup(
    sub {
        defined POSIX::sigprocmask( POSIX::SIG_UNBLOCK(), $term ) or die "allow termination: $!";
        is capture()->{output}, '0,1', 'the command inherits the caller mask including an unrelated signal';
        local $interrupt_at_birth = 1;
        my $ended = capture();
        is [ $ended->{signal}, $ended->{output} ], [ POSIX::SIGTERM(), q{} ],
          'termination delivered at fork takes effect before the command starts';

        defined POSIX::sigprocmask( POSIX::SIG_BLOCK(), $term ) or die "block termination: $!";
        is capture()->{output}, '1,1', 'the command keeps termination blocked when its caller had blocked it';
        return 1;
    },
    sub { defined POSIX::sigprocmask( POSIX::SIG_SETMASK(), $previous ) or die "restore signal mask: $!"; return; },
);

subtest 'failed signal setup never runs the command' => sub {
    my $driver = $$;
    my $mask   = POSIX->can('sigprocmask');
    my $fail   = POSIX::SIG_BLOCK();
    no warnings 'redefine';
    local *POSIX::sigprocmask = sub (@args) {
        return $mask->(@args) if $$ == $driver || $args[0] != $fail;
        $! = Errno::EINVAL();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    };
    my $reason = do { local $! = Errno::EINVAL(); "$!" };
    my $error  = do {

        # The supervisor reports the failure before READY, so a driver that missed it would wait for a command that never starts.
        local $SIG{ALRM} = sub { die "the driver kept waiting after the failed signal setup\n" };
        alarm 1;
        my $caught = dies { capture() };
        alarm 0;
        $caught;
    };
    like $error, qr/\Acannot start a process: \Q$reason\E/,
      'the supervisor reports the reason when it cannot block termination';
    $fail = POSIX::SIG_SETMASK();
    my $failed = capture();
    is [ $failed->{exit}, $failed->{signal}, $failed->{output} ], [ 127, 0, q{} ],
      'the child ends before the command when it cannot restore the caller mask';
};

done_testing;
