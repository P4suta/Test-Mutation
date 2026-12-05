package Test::Mutation::Report::Publication::Lock;
use v5.36;

our $VERSION = '0.001';

sub new ( $class, $handle, $identity, $exclusive ) {
    return bless { active => 1, exclusive => $exclusive, handle => $handle, identity => $identity }, $class;
}

## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
sub _active    ($self) { return $self->{active} }
sub _exclusive ($self) { return $self->{exclusive} }
sub _identity  ($self) { return $self->{identity} }

sub _release ($self) {
    return unless delete $self->{active};
    return close $self->{handle};
}
## use critic

sub CLONE_SKIP ($self) { return 1 }

sub DESTROY ($self) {
    local $! = $!;
    $self->_release if $self->_active;
    return;
}

1;
