package Discovery::Child;
use v5.36;
use Errno ();
use POSIX ();

sub observe ( $pid, $flags ) {
    die "invalid discovery child PID\n"
      unless defined $pid && $pid =~ /\A[1-9][0-9]*\z/ && $pid > 1 && $pid <= POSIX::INT_MAX();
    my $waited;
    do { $waited = waitpid( $pid, $flags ) } while $waited < 0 && $! == Errno::EINTR();
    return ( $waited, $? );
}

sub signal_if_running ( $signal, $pid, $group = 0 ) {
    my ( $waited, $status ) = observe( $pid, POSIX::WNOHANG() );
    kill $signal, ( $group ? ( -$pid, $pid ) : $pid ) if $waited == 0;
    return ( $waited, $status );
}

1;
