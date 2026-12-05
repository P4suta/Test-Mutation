package Test::Mutation::Report::Publication::Lock;
use v5.36;
use Type::Params    qw(signature_for);
use Types::Standard qw(Bool ClassName);

our $VERSION = '0.001';

signature_for CLONE_SKIP => ( positional => [ClassName], returns => Bool );

sub CLONE_SKIP ($self) { return 1 }

1;

__END__

=head1 NAME

Test::Mutation::Report::Publication::Lock - retain report directory lock authority in one Perl interpreter

=head1 METHODS

=head2 CLONE_SKIP

Keeps the lock capability in the Perl interpreter that acquired its native directory handle.

=cut
