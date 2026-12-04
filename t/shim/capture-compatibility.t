use strict;
use warnings;
use Test::More;
use lib 't/lib';

require BoundedProcessCapture;

ok( BoundedProcessCapture->can('capture_owned_process'),
    'the test-owned capture boundary loads on every supported shim Perl' );

done_testing;
