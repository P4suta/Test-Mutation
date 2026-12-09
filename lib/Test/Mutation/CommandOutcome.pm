package Test::Mutation::CommandOutcome;
use v5.36;
use Types::Standard qw(Bool Dict Enum Int Maybe Str Tuple);
use Type::Params    qw(signature_for);

our $VERSION = '0.001';

my $WAIT = Tuple [ Int, Bool, Str ];
my $OUTCOME =
  Dict [ kind => Enum ['exited'], status => Int ] | Dict [ kind => Enum ['signaled'], signal => Int ] |
  Dict [ kind => Enum ['launch-failed'], missing => Bool, reason => Str ];

signature_for from_wait => ( positional => [$WAIT], returns => $OUTCOME );

sub from_wait ($wait) {
    my ( $status, $missing, $reason ) = @$wait;
    return { kind => 'launch-failed', missing => $missing, reason => $reason } if $status == -1;
    return { kind => 'signaled',      signal  => $status & 127 } if $status & 127;
    return { kind => 'exited',        status  => $status >> 8 };
}

signature_for public_status => ( positional => [$OUTCOME], returns => Maybe [Int] );

sub public_status ($outcome) {
    return $outcome->{status}       if $outcome->{kind} eq 'exited';
    return 128 + $outcome->{signal} if $outcome->{kind} eq 'signaled';
    return;
}

1;

__END__

=head1 NAME

Test::Mutation::CommandOutcome - normalize platform command completion

=head1 FUNCTIONS

=head2 from_wait

Converts a raw wait result into an exited, signaled, or launch-failed outcome.

=head2 public_status

Returns the public exit status for completed and signaled commands.
A launch failure has no status because the caller reports its typed error.

=cut
