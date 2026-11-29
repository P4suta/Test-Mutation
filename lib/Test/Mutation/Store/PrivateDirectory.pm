package Test::Mutation::Store::PrivateDirectory;
use v5.36;
use Moo;
use Types::Standard qw(InstanceOf Int Str Undef);
use Type::Params    qw(signature_for);
use Test::Mutation::Tree;

our $VERSION = '0.001';

with 'Test::Mutation::Value';

has dirname => ( is => 'ro', isa => Str, required => 1 );
has _pid    => ( is => 'ro', isa => Int, default  => sub { return $$ } );

signature_for DESTROY => ( method => InstanceOf [__PACKAGE__], positional => [], returns => Undef );

sub DESTROY ($self) {
    local ( $., $@, $!, $^E, $? ) = ( $., $@, $!, $^E, $? );
    Test::Mutation::Tree::remove( $self->dirname ) if $$ == $self->_pid;
    return;
}

1;

__END__

=head1 NAME

Test::Mutation::Store::PrivateDirectory - keep a temporary cache for its configuration

=head1 DESCRIPTION

The process that created the directory removes it when the configuration releases it.

=head1 METHODS

=head2 dirname

Returns the native path of the directory.

=head2 DESTROY

Removes the directory in the process that created it.

=cut
