use strict;
use warnings;
use Test::More tests => 6;
use File::Temp ();

# A spec that does not close may be incomplete, so the shim stops the process.
# The override closes the handle and then reports a failure while the flag is set.
our $failing = 0;    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::close = sub (;*) {
        my $closed = @_ ? CORE::close( $_[0] ) : CORE::close();
        return $closed if !$failing;
        $! = 5;    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return !1;
    };
}

use Test::Mutation::Shim;

my ( $handle, $path ) = File::Temp::tempfile( UNLINK => 1 );
print {$handle} "trace\t1\nincludes\t1\n" or die "write: $!";
close $handle                             or die "close: $!";

my $expected = { trace => 1, includes => 1, targets => [] };
is_deeply Test::Mutation::Shim::read_spec($path), $expected, 'a spec that closes is read';

for my $separator ( \1, undef ) {
    local $/ = $separator;
    is_deeply Test::Mutation::Shim::read_spec($path), $expected, 'the spec uses newline delimiters';
    is $/, $separator, 'the application keeps its input record separator';
}

$failing = 1;
my $read = eval { Test::Mutation::Shim::read_spec($path) };
$failing = 0;
like $@, qr/\Amutation: cannot close spec \Q$path\E: \S/, 'a spec that does not close stops the process';
