package Test::Mutation::Witness::MarkerLease;
use v5.36;
use Moo;
use Types::Standard qw(Bool HashRef InstanceOf Int Str Undef);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;

our $VERSION = '0.001';

with 'Test::Mutation::Value';

has path      => ( is => 'ro', isa => Str, required => 1 );
has owners    => ( is => 'ro', isa => HashRef [Int], required => 1 );
has _released => ( is => 'rw', isa => Bool, default => 0 );

sub BUILD ( $self, $args ) {
    ++$self->owners->{ $self->path };
    return;
}

signature_for release => ( method => InstanceOf [__PACKAGE__], positional => [], returns => Undef );

sub release ($self) {
    $self->_release(1);
    return;
}

sub _release ( $self, $checked ) {
    return if $self->_released;
    my $owners = $self->owners;
    my $path   = $self->path;
    if ( !exists $owners->{$path} ) {
        $self->_released(1);
        return;
    }
    if ( $owners->{$path} > 1 ) {
        --$owners->{$path};
        $self->_released(1);
        return;
    }
    my $removed = unlink $path;
    my $reason  = "$!";
    if ( $removed || !-e $path ) {
        delete $owners->{$path};
        $self->_released(1);
        return;
    }
    Test::Mutation::Error::raise( 'file-unremovable', path => $path, reason => $reason ) if $checked;
    delete $owners->{$path};
    $self->_released(1);
    return;
}

signature_for DESTROY => ( method => InstanceOf [__PACKAGE__], positional => [], returns => Undef );

sub DESTROY ($self) {
    local ( $., $@, $!, $^E, $? ) = ( $., $@, $!, $^E, $? );
    $self->_release(0);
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

=head2 release

Removes the marker when the last checked owner is released.
An unsuccessful removal retains the lease for a later checked retry.

=head2 DESTROY

Makes a best-effort removal when checked cleanup did not release the marker.

=cut
