package WindowsEvents::Job;
use v5.36;
use parent -norequire, 'Test::Mutation::Pool::Windows::Process';

sub read_stream ( $self, $index ) {
    my $events = $self->{streams}[$index];
    return unless @$events;
    my $event = shift @$events;
    return @$event;
}

sub exit_code ($self) {
    return $self->{exit} if $self->{ended} || !@{ $self->{pending} };
    shift @{ $self->{pending} };
    return;
}

sub end_job ($self) {
    ++$self->{ended};
    return;
}

# A root marked deaf outlives the termination of its job, and each count in undrained keeps one more look at a nonempty job.
sub terminate_job ($self) {
    ++$self->{terminations};
    $self->{ended} = 1 unless $self->{deaf};
    return;
}

sub drained ($self) {
    return 0 unless defined $self->exit_code;
    return 0 if $self->{undrained} && $self->{undrained}--;
    return 1;
}

1;
