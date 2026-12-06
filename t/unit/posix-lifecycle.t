use v5.36;
use Test2::V0;
use Test::Mutation::Pool::Posix::Lifecycle ();

my $initial = Test::Mutation::Pool::Posix::Lifecycle::initial();
is $initial,
  {
    phase            => 'partitioning',
    custody          => undef,
    direct_reaped    => 0,
    terminal_replies => 0,
  },
  'a supervisor begins before endpoint ownership is established';

sub step ( $state, $type, %fact ) {
    return Test::Mutation::Pool::Posix::Lifecycle::transition( $state, { type => $type, %fact } );
}

my $ready = step( $initial, 'partitioned', custody => 1 );
is $ready,
  {
    kind   => 'transition',
    action => 'send-ready',
    state  => {
        phase            => 'ready',
        custody          => 1,
        direct_reaped    => 0,
        terminal_replies => 0,
    },
  },
  'partitioned endpoints make readiness observable';
is $initial->{phase}, 'partitioning', 'a transition leaves its input state unchanged';

my $running = step( $ready->{state}, 'start' );
is [ $running->@{qw(kind action)}, $running->{state}{phase} ], [ 'transition', 'start-command', 'running' ],
  'START is the only event that releases the command';

my $cleaning = step( $running->{state}, 'command-reaped' );
is $cleaning->{state},
  {
    phase            => 'cleaning',
    custody          => 1,
    direct_reaped    => 1,
    terminal_replies => 0,
  },
  'exact direct-child reaping precedes descendant cleanup';

my $retrying = step( $cleaning->{state}, 'cleanup-retry' );
is [ $retrying->@{qw(kind action)}, $retrying->{state}{phase}, $retrying->{state}{terminal_replies} ],
  [ 'transition', 'retry-cleanup', 'cleaning', 0 ],
  'a cleanup retry retains custody without publishing a terminal reply';

my $terminal = step( $retrying->{state}, 'cleanup-drained' );
is [ $terminal->@{qw(kind action)}, $terminal->{state}{phase}, $terminal->{state}{terminal_replies} ],
  [ 'transition', 'send-terminal', 'terminal', 0 ],
  'verified drainage permits a terminal reply';

my $closed = step( $terminal->{state}, 'reply-sent' );
is [ $closed->@{qw(kind action)}, $closed->{state}{phase}, $closed->{state}{terminal_replies} ],
  [ 'transition', 'exit', 'closed', 1 ],
  'the successful terminal effect records one reply and closes the lifecycle';

my $failed_cleaning = step( $running->{state}, 'failure' );
is [ $failed_cleaning->@{qw(kind action)}, $failed_cleaning->{state}->@{qw(phase direct_reaped)} ],
  [ 'transition', 'begin-cleanup', 'cleaning', 0 ],
  'a primary failure enters cleanup without claiming an exact reap';
is step( $failed_cleaning->{state}, 'cleanup-drained' ),
  { kind => 'invalid-transition', phase => 'cleaning', event => 'cleanup-drained' },
  'drainage cannot hide an unconfirmed direct reap';
my $failed_terminal = step( $failed_cleaning->{state}, 'cleanup-failed' );
is [ $failed_terminal->@{qw(kind action)}, $failed_terminal->{state}->@{qw(phase terminal_replies)} ],
  [ 'transition', 'send-terminal', 'terminal', 0 ],
  'a cleanup failure permits one typed terminal error';

my $unowned_ready    = step( $initial,          'partitioned', custody => 0 )->{state};
my $unowned_running  = step( $unowned_ready,    'start' )->{state};
my $unowned_cleaning = step( $unowned_running,  'command-reaped' )->{state};
my $unowned_terminal = step( $unowned_cleaning, 'cleanup-unavailable' );
is [ $unowned_terminal->@{qw(kind action)}, $unowned_terminal->{state}{terminal_replies} ],
  [ 'transition', 'send-terminal', 0 ],
  'a platform without verified custody permits one unavailable-cleanup reply';

is step( $initial, 'partitioned' ),
  { kind => 'invalid-transition', phase => 'partitioning', event => 'partitioned' },
  'endpoint partitioning must report whether the supervisor obtained custody';
for my $event (qw(cleanup-drained cleanup-failed)) {
    is step( $unowned_cleaning, $event ),
      { kind => 'invalid-transition', phase => 'cleaning', event => $event },
      "a supervisor without custody cannot report $event";
}
is step( $cleaning->{state}, 'cleanup-unavailable' ),
  { kind => 'invalid-transition', phase => 'cleaning', event => 'cleanup-unavailable' },
  'a supervisor with custody must report the outcome of its cleanup';

my @phase = qw(partitioning ready running cleaning terminal closed failed);
my @event =
  qw(partitioned start command-reaped cleanup-retry cleanup-drained cleanup-failed cleanup-unavailable reply-sent failure);
my %legal = map { $_ => 1 } qw(
  partitioning/partitioned partitioning/failure ready/start ready/failure
  running/command-reaped running/failure cleaning/cleanup-retry cleaning/cleanup-drained
  cleaning/cleanup-failed cleaning/cleanup-unavailable terminal/reply-sent
);

for my $phase (@phase) {
    for my $event (@event) {
        my $state = { $initial->%*, phase => $phase };
        $state->{custody}          = $event eq 'cleanup-unavailable' ? 0 : 1 if $phase ne 'partitioning';
        $state->{direct_reaped}    = 1 if $phase =~ /\A(?:cleaning|terminal|closed)\z/;
        $state->{terminal_replies} = 1 if $phase eq 'closed';
        my %fact = $event eq 'partitioned' ? ( custody => 1 ) : ();
        my $got  = step( $state, $event, %fact );
        is $got->{kind}, $legal{"$phase/$event"} ? 'transition' : 'invalid-transition',
          "$event from $phase has an explicit outcome";
    }
}

is step( $initial, 'start' ),
  { kind => 'invalid-transition', phase => 'partitioning', event => 'start' },
  'START cannot bypass endpoint partitioning';
is step( $terminal->{state}, 'cleanup-drained' ),
  { kind => 'invalid-transition', phase => 'terminal', event => 'cleanup-drained' },
  'a second cleanup completion cannot emit another reply';
is step( { $terminal->{state}->%*, terminal_replies => 1 }, 'reply-sent' ),
  { kind => 'invalid-transition', phase => 'terminal', event => 'reply-sent' },
  'a recorded terminal effect cannot be counted twice';

done_testing;
