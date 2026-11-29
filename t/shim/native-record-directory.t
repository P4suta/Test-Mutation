use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(project write_file);

my $reject_reply_close;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::close = sub (;*) {
        my $closed = @_ ? CORE::close( $_[0] ) : CORE::close();
        return 0 if $reject_reply_close && caller eq 'Test::Mutation::Shim';
        return $closed;
    };
}
use Test::Mutation::Shim ();

my $root    = project();
my $records = "$root/records";
my $helper  = write_file( "$root/identity helper.pl", <<'PERL' );
use strict;
use warnings;
my ( $operation, $records, $reply ) = @ARGV;
die "unexpected native lookup" unless $operation eq '--native-record-directory';
open my $output, '>:raw', $reply or die "open reply: $!";
print {$output} '12-34' or die "write reply: $!";
close $output or die "close reply: $!";
PERL

is Test::Mutation::Shim::native_record_directory( $records, $^X, $helper ), "$records/12-34",
  'the helper supplies the identity of the inherited record directory';
$reject_reply_close = 1;
is Test::Mutation::Shim::native_record_directory( $records, $^X, $helper ), q{},
  'a failed close of the reply invalidates its record directory';
done_testing;
