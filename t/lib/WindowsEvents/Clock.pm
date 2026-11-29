package WindowsEvents::Clock;
use v5.36;

sub now ($self) { return $self->{now} }

sub wait_for ( $self, $select, $seconds ) {
    $self->{selector} = $select;
    push @{ $self->{counts} }, $select->count;
    my @ready = $select->can_read($seconds);
    $self->{now} += $self->{step};
    return \@ready;
}

1;
