package Discovery::Registration;
use strict;
use warnings;
use Fcntl       qw(LOCK_SH);
use File::Temp  ();
use IO::Handle  ();
use Time::HiRes ();

sub create {
    my ( $registry, $label ) = @_;
    my ( $handle,   $path )  = File::Temp::tempfile( 'fixture-XXXXXXXX', DIR => $registry, UNLINK => 0 );
    flock $handle, LOCK_SH or die "lock $path: $!";
    print {$handle} "$label\n" or die "write $path: $!";
    $handle->flush             or die "flush $path: $!";
    return $handle;
}

sub wait_for_release {
    my ( $handle, $seconds ) = @_;
    my $deadline = Time::HiRes::time() + $seconds;
    while (1) {
        my @state = stat $handle or die "stat fixture registration: $!";
        last unless $state[3];
        my $remaining = $deadline - Time::HiRes::time();
        last if $remaining <= 0;
        Time::HiRes::sleep( $remaining < 0.05 ? $remaining : 0.05 );
    }
    return;
}

1;
