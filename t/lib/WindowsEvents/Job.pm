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

1;
