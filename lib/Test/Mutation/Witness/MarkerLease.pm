package Test::Mutation::Witness::MarkerLease;
use v5.36;
use Moo;
use Types::Standard qw(HashRef Int Str);

our $VERSION = '0.001';

has path => ( is => 'ro', isa => Str, required => 1 );
has owners => ( is => 'ro', isa => HashRef [Int], required => 1 );

sub BUILD ( $self, $args ) {
    ++$self->owners->{ $self->path };
    return;
}

sub DESTROY ($self) {
    local ( $., $@, $!, $^E, $? ) = ( $., $@, $!, $^E, $? );
    my $owners = $self->owners;
    my $path   = $self->path;
    return unless exists $owners->{$path};
    return if --$owners->{$path};
    delete $owners->{$path};
    unlink $path;
    return;
}

1;

__END__

=head1 NAME

Test::Mutation::Witness::MarkerLease - keep a native observation marker while its handles remain owned

=head1 DESCRIPTION

Each lease shares the count for one native handle marker.
The last lease removes the marker so a reused handle number cannot inherit a completed observation.

=head1 METHODS

=head2 path

Returns the native handle marker path.

=head2 owners

Returns the shared marker owner counts.

=head2 DESTROY

Removes the marker when its last owner is released.

=cut
