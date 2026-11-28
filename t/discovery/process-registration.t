use v5.36;
use Test2::V0;
use POSIX ();
use lib 't/lib', 'xt/discovery/lib';
use Capability;

my @signals;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::kill = sub { push @signals, [@_]; return 1 };
}

use Discovery::Project;

subtest 'a stale PID record cannot identify a running fixture or receive cleanup signals' => sub {
    my $project = Discovery::Project->new;
    my $record  = $project->registry . '/34786';
    open my $handle, '>', $record or die "open $record: $!";
    print {$handle} "a stale process number\n" or die "write $record: $!";
    close $handle                              or die "close $record: $!";
    is $project->living, [], 'the recorded number is independent of any live process';
    $project->reap;
    is \@signals, [], 'registry observation and cleanup perform no PID operation';
    $project->discard;
};

subtest 'a fixture owns its liveness until cleanup requests release' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the fixture inherits a shared file lock across fork' )
      or return;
    require Discovery::Registration;
    my $project = Discovery::Project->new;
    my $lease   = Discovery::Registration::create( $project->registry, 'the cooperative fixture' );
    my $pid     = fork;
    die "fork: $!" unless defined $pid;
    if ( !$pid ) {
        Discovery::Registration::wait_for_release( $lease, 8 );
        POSIX::_exit(7);
    }
    close $lease or die "close registration: $!";
    is $project->living,   ['the cooperative fixture'], 'an independent observer still sees the holder';
    is $project->reap,     1,                           'cleanup releases the registration and waits for its holder';
    is waitpid( $pid, 0 ), $pid,                        'the known direct fixture exited';
    is $?,                 7 << 8,                      'the fixture handled the cooperative release';
    is $project->living,   [],                          'no registered holder remains';
    is \@signals,          [],                          'cleanup sent no signal to the fixture';
    $project->discard;
};

done_testing;
