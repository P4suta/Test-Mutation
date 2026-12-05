package Test::Mutation::Report::Publication::Failure;
use v5.36;
use Moo;
use Types::Standard qw(Defined Enum Maybe);
use Type::Params    qw(signature_for);

use overload q{""} => sub ( $self, @ ) { return "$self->{primary}" }, fallback => 1;

our $VERSION = '0.001';

with 'Test::Mutation::Value';

has outcome  => ( is => 'ro', isa => Enum [qw(Committed Indeterminate Unchanged)], required => 1 );
has primary  => ( is => 'ro', isa => Defined, required => 1 );
has rollback => ( is => 'ro', isa => Maybe [Defined] );
has release  => ( is => 'ro', isa => Maybe [Defined] );

signature_for from_locked_operation =>
  ( method => 1, positional => [ Maybe [Defined], Maybe [Defined] ], returns => Maybe [Defined] );

sub from_locked_operation ( $class, $primary, $release ) {
    return $release if !defined $primary;
    return $primary if !defined $release;
    return $class->new( outcome => 'Unchanged', primary => $primary, release => $release );
}

1;

__END__

=head1 NAME

Test::Mutation::Report::Publication::Failure - a report transaction failure and its secondary context

=head1 DESCRIPTION

A value keeps the primary transaction or read failure separate from rollback and lock-release failures.
The command uses the primary failure for its headline and status, then reports the other failures as context.

=head1 ACCESSORS

=head2 outcome

Returns whether the public report generation is committed, indeterminate or unchanged.

=head2 primary

Returns the transaction or read failure that determines the command status and headline.

=head2 rollback

Returns the optional rollback failure that left the public report generation indeterminate.

=head2 release

Returns the optional lock-release failure that followed the primary operation.

=head1 METHODS

=head2 from_locked_operation

Returns the primary failure, the release failure or one value that preserves both failures in their semantic roles.

=cut
