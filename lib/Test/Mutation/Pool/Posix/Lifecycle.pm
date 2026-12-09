package Test::Mutation::Pool::Posix::Lifecycle;
use v5.36;
use Types::Standard qw(Bool Dict Enum Maybe Optional Str);
use Type::Params    qw(signature_for);

our $VERSION = '0.001';

my @PHASE = qw(partitioning ready running cleaning terminal closed failed);
my @EVENT =
  qw(partitioned start command-reaped cleanup-retry cleanup-drained cleanup-failed cleanup-unavailable reply-sent failure);

my $STATE = Dict [
    phase            => Enum [@PHASE],
    custody          => Maybe [Bool],
    direct_reaped    => Bool,
    terminal_replies => Bool,
];
my $EVENT  = Dict [ type => Enum [@EVENT], custody => Optional [Bool] ];
my $RESULT = Dict [ kind => Enum ['invalid-transition'], phase => Str, event => Str ] | Dict [
    kind   => Enum ['transition'],
    action => Enum [qw(send-ready abort-startup start-command begin-cleanup retry-cleanup send-terminal exit)],
    state  => $STATE,
];

my %TRANSITION = (
    partitioning => {
        partitioned => [ ready  => 'send-ready' ],
        failure     => [ failed => 'abort-startup' ],
    },
    ready => {
        start   => [ running => 'start-command' ],
        failure => [ failed  => 'abort-startup' ],
    },
    running => {
        'command-reaped' => [ cleaning => 'begin-cleanup' ],
        failure          => [ cleaning => 'begin-cleanup' ],
    },
    cleaning => {
        'cleanup-retry'       => [ cleaning => 'retry-cleanup' ],
        'cleanup-drained'     => [ terminal => 'send-terminal' ],
        'cleanup-failed'      => [ terminal => 'send-terminal' ],
        'cleanup-unavailable' => [ terminal => 'send-terminal' ],
    },
    terminal => { 'reply-sent' => [ closed => 'exit' ] },
);

signature_for initial => ( positional => [], returns => $STATE );

sub initial () {
    return {
        phase            => 'partitioning',
        custody          => undef,
        direct_reaped    => 0,
        terminal_replies => 0,
    };
}

signature_for transition => ( positional => [ $STATE, $EVENT ], returns => $RESULT );

sub transition ( $state, $event ) {
    my ( $phase, $type ) = ( $state->{phase}, $event->{type} );
    my $change = $TRANSITION{$phase}{$type};
    return { kind => 'invalid-transition', phase => $phase, event => $type } unless $change;
    return { kind => 'invalid-transition', phase => $phase, event => $type }
      if $type eq 'partitioned' && !exists $event->{custody};
    return { kind => 'invalid-transition', phase => $phase, event => $type }
      if $type eq 'cleanup-drained' && ( !$state->{custody} || !$state->{direct_reaped} );
    return { kind => 'invalid-transition', phase => $phase, event => $type }
      if $type eq 'cleanup-failed' && !$state->{custody};
    return { kind => 'invalid-transition', phase => $phase, event => $type }
      if $type eq 'cleanup-unavailable' && $state->{custody};
    return { kind => 'invalid-transition', phase => $phase, event => $type }
      if $type eq 'reply-sent' && $state->{terminal_replies};

    my %next = ( %$state, phase => $change->[0] );
    $next{custody}          = $event->{custody} if $type eq 'partitioned';
    $next{direct_reaped}    = 1                 if $type eq 'command-reaped';
    $next{terminal_replies} = 1                 if $type eq 'reply-sent';
    return { kind => 'transition', action => $change->[1], state => \%next };
}

1;

__END__

=head1 NAME

Test::Mutation::Pool::Posix::Lifecycle - pure POSIX supervision transitions

=head1 FUNCTIONS

=head2 initial

Returns the state before endpoint ownership is established.

=head2 transition

Returns the next typed state and action, or an explicit invalid transition.

=cut
