use v5.36;
use Test2::V0;
use lib 't/lib';
use BoundedWindowsProcessCapture ();

sub Local::ReadyWindowsStreams::read_stream ( $self, $index ) {
    ++$self->{reads}[$index];
    return if $self->{reads}[$index] > 3;
    return 'x' x 64;
}

my $process = bless { reads => [ 0, 0 ] }, 'Local::ReadyWindowsStreams';
my $state   = {
    bytes      => [ q{}, q{} ],
    open       => [ 1,   1 ],
    remaining  => 64,
    overflowed => 0,
};
BoundedWindowsProcessCapture::_drain_streams( $process, $state );    ## no critic (Subroutines::ProtectPrivateSubs)
is $process->{reads},    [ 1, 1 ], 'one completion pass reads each ready stream once';
is $state->{overflowed}, 1,        'the second ready stream reports the shared limit';

done_testing;
