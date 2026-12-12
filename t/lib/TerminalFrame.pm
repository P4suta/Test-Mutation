package TerminalFrame;
use v5.36;
use IO::Select ();

# A supervisor relays its terminal frame after the command and the cleanup of the session end.
# A test reads the frame once it arrives, as the pool does, so the terminal deadline of the driver covers only the read.
# The wait has a bound of its own, so a supervisor that never answers fails its test instead of holding it.
my $PATIENCE = 30;

sub arrived ($process) {
    IO::Select->new( $process->{channel} )->can_read($PATIENCE) or die "the supervisor sent no terminal frame\n";
    return $process;
}

1;
