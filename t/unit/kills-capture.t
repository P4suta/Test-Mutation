use v5.36;
use Test2::V0;
use File::Temp ();
use lib 't/lib';
use Capability;
use Kills;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'owned process groups require POSIX' );

local $BoundedProcessCapture::DELIVER = sub {
    my ( $signal, $target ) = @_;
    return CORE::kill $signal, $target < 0 ? -$target : $target;
};

my $root = File::Temp::tempdir( CLEANUP => 1 );
my $run  = Kills::_bounded(                       ## no critic (Subroutines::ProtectPrivateSubs)
    $root, 2,
    sub {
        print STDOUT 'o' x 600;
        print STDERR 'e' x 600;
        return 0;
    },
    1024,
);

is $run->{status},           undef, 'an output flood has no successful status';
is $run->{timed_out},        1,     'the bounded oracle treats an output flood as inconclusive';
is $run->{overflowed},       1,     'the result identifies the output bound';
is length( $run->{output} ), 1024,  'the retained diagnostic ends at the shared limit';

done_testing;
