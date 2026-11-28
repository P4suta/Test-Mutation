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

subtest 'the independent check detects the saboteur and the actual detached zoo processes' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the zoo includes POSIX process groups and sessions' )
      or return;
    require Discovery::Check;
    require Discovery::Known;
    require Discovery::Saboteur;
    require Discovery::Zoo;

    my $project = Discovery::Project->new;
    my $known   = Discovery::Known->new( seed => 1, cells => 1, idle => 0, tests => 1 );
    my $zoo     = Discovery::Zoo->new( known => $known );
    my @members = qw(child-leaves-group daemonize);
    my $built   = $zoo->build( $project, @members );
    my $root    = $project->root;
    for my $name (@members) {
        open my $output, '-|', $^X, "-I$root/lib", "$root/$built->{$name}{test}" or die "start $name: $!";
        my @tap = <$output>;
        close $output or die "$name failed: $?";
        ok scalar( grep { /\Aok / } @tap ), "$name executed its normal assertions";
    }
    my $saboteurs = Discovery::Saboteur::of('I2');
    my ($leak) = values %$saboteurs;
    my $damage;
    {
        no warnings qw(once redefine);
        local *Discovery::Engine::with = sub ( $class, %changes ) { return $changes{damage} };
        $damage = $leak->('Discovery::Engine');
    }
    $damage->( $project, undef, {} );
    is [ Discovery::Check::findings( ['I2'], run => { processes => $project->living } ) ],
      [
        'I2 a process outlives the run: the child of t/child-leaves-group.t that left the process group',
        'I2 a process outlives the run: the daemon of t/daemonize.t',
        'I2 a process outlives the run: the sleeper of the saboteur',
      ],
      'unmodified I2 rejects each independent leak';
    is $project->reap,   3,  'all three genuine registrations are released';
    is $project->living, [], 'a second observation sees the cleanup';
    is \@signals,        [], 'the observer issued no process signal';
    $project->discard;
};

done_testing;
