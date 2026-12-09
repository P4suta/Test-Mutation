use v5.36;
use lib 'lib', 't/lib';
use Test2::V0;
use ManualClock;
use Test::Mutation::Pool;

## no critic (Modules::RequireFilenameMatchesPackage)
{

    package Local::SchedulerClock;
    use v5.36;

    sub new ( $class, $now ) {
        return bless { now => $now }, $class;
    }

    sub now ($self) {
        return $self->{now};
    }
}
## use critic

my $flush = Test::Mutation::Pool->can('_flush');

subtest 'an empty checkpoint queue reports no transition' => sub {
    my @checkpoints;
    my $pool = { slots => {}, clock => Local::SchedulerClock->new(10) };

    is $flush->( $pool, \@checkpoints ), 0, 'no completed checkpoint is reported';
};

subtest 'one turn attempts only the checkpoints present at its start' => sub {
    my @checkpoints;
    my $attempts = 0;
    my $again;
    $again = sub ($may_wait) {
        $attempts++;
        push @checkpoints, $again if $attempts == 1;
        return 1;
    };
    push @checkpoints, $again;
    my $pool = { slots => {}, clock => Local::SchedulerClock->new(10) };

    is dies { $flush->( $pool, \@checkpoints ) }, undef, 'a replacement checkpoint waits for another turn';
    is $attempts,                                 1,     'the initial checkpoint was attempted once';
    is scalar @checkpoints,                       1,     'the replacement remains pending';
    is $flush->( $pool, \@checkpoints ),          1,     'completing work is reported as one transition';
};

subtest 'a blocked checkpoint stops the current turn' => sub {
    my @attempts;
    my @checkpoints = ( sub { push @attempts, 'blocked'; return 0 }, sub { push @attempts, 'later'; return 1 }, );
    my $pool        = { slots => {}, clock => Local::SchedulerClock->new(10) };

    is $flush->( $pool, \@checkpoints ), 0,           'the blocked checkpoint reports no transition';
    is \@attempts,                       ['blocked'], 'no later checkpoint is attempted in the same turn';
    is scalar @checkpoints,              2,           'the blocked checkpoint remains at the front';
};

subtest 'a completed checkpoint reopens an exhausted source' => sub {
    my @checkpoints;
    my $calls    = 0;
    my @expected = qw(retry stop);
    my $decide   = Test::Mutation::Pool->can('_idle_action');
    no warnings 'redefine';                                       ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Pool::_idle_action = sub (@state) {    ## no critic (Variables::ProtectPrivateVars)
        my $action = $decide->(@state);
        my $next   = shift @expected;
        bail_out("the pool reached an unexpected idle action $action") unless defined $next && $action eq $next;
        return $action;
    };

    my $count = Test::Mutation::Pool::run(
        jobs        => 1,
        clock       => ManualClock->new( limit => 0 ),
        checkpoints => \@checkpoints,
        next        => sub {
            $calls++;
            push @checkpoints, sub { return 1 }
              if $calls == 1;
            return;
        },
        done => sub { die 'unexpected task completion' },
    );

    is $count,     0,  'no task ran';
    is $calls,     2,  'the source is queried again after the checkpoint completes';
    is \@expected, [], 'the pool retries once and stops on the second turn';
};

subtest 'a finished slot releases its streams before it leaves the pool' => sub {
    my $slot = { task => {} };
    my ( $pending, $closed ) = ( $slot->{task}, 0 );

    no warnings 'redefine';                                                         ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Pool::_channels = sub { return ( 1, undef, undef ) };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::_start    = sub ( $pool, $task ) {                 ## no critic (Variables::ProtectPrivateVars)
        $pool->{slots}{ Scalar::Util::refaddr($slot) } = $slot;
        return;
    };
    local *Test::Mutation::Pool::_turn          = sub { return 0 };                 ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::_finished      = sub { return 1 };                 ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::_close_streams = sub { $closed++; return };        ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Pool::_result        = sub { return {} };                ## no critic (Variables::ProtectPrivateVars)

    is Test::Mutation::Pool::run(
        jobs => 1,
        next => sub { my $task = $pending; $pending = undef; return $task },
        done => sub { return },
      ),
      1,
      'the finished slot is reported';
    is $closed, 1, 'the finished slot releases its streams exactly once';
};

subtest 'a malformed task is rejected before a process starts' => sub {
    my $pool = {
        clock   => Local::SchedulerClock->new(10),
        work    => { spawns => 0 },
        windows => 0,
        slots   => {},
        owners  => {},
    };

    no warnings 'redefine';                                                    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Pool::_spawn = sub { return { handles => {} } };    ## no critic (Variables::ProtectPrivateVars)

    like dies { Test::Mutation::Pool->can('_start')->( $pool, {} ) }, qr/requires key "command"/,
      'task validation rejects the malformed command';
};

subtest 'a deferred checkpoint reports no progress before its retry instant' => sub {
    my $attempts    = 0;
    my @checkpoints = ( sub { $attempts++; return 1 } );
    my $pool        = {
        slots            => { active => {} },
        clock            => Local::SchedulerClock->new(10),
        checkpoint_retry => 11,
    };

    is $flush->( $pool, \@checkpoints ), 0, 'the deferred turn reports no transition';
    is $attempts,                        0, 'the checkpoint is not retried early';
};

subtest 'idle scheduler states have one explicit next action' => sub {
    my $action = Test::Mutation::Pool->can('_idle_action');
    ok $action, 'the scheduler exposes its idle transition';
    return unless $action;

    for my $case (
        [ 0, 0, 0, 'stop' ],
        [ 0, 1, 0, 'retry' ],
        [ 0, 1, 1, 'wait' ],
        [ 1, 0, 0, 'wait' ],
        [ 1, 1, 0, 'wait' ],
      )
    {
        my ( $active, $pending, $waiting, $expected ) = @$case;
        is $action->( $active, $pending, $waiting ), $expected,
          "active=$active pending=$pending waiting=$waiting reaches $expected";
    }
};

done_testing;
