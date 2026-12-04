package BoundedWindowsCaptureProcess;
use v5.36;

sub new ( $class, %arg ) {
    return bless {
        streams       => $arg{streams} || [ [], [] ],
        pending       => $arg{pending} || [],
        exit          => $arg{exit},
        read_error    => $arg{read_error},
        end_error     => $arg{end_error},
        release_error => $arg{release_error},
        ended         => 0,
        released      => 0,
    }, $class;
}

sub read_stream ( $self, $index ) {
    die $self->{read_error} if defined $self->{read_error};
    my $events = $self->{streams}[$index];
    return if !@$events;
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
    die $self->{end_error} if defined $self->{end_error};
    return;
}

sub ended ($self) {
    return $self->{ended};
}

sub release ($self) {
    ++$self->{released};
    die $self->{release_error} if defined $self->{release_error};
    return;
}

sub released ($self) {
    return $self->{released};
}

1;
