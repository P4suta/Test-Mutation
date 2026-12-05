use v5.36;
use lib 'lib';
use Test2::V0;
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
