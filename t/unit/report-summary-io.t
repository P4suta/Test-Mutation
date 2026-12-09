use v5.36;
use Test2::V0;
use Errno      ();
use File::Temp ();

our $fail_summary_lock;    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::flock = sub : prototype(*$) ( $handle, $mode ) {
        return CORE::flock( $handle, $mode ) unless $fail_summary_lock && caller eq 'Test::Mutation::CLI';
        $! = Errno::EWOULDBLOCK();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
}

use lib 't/contract/lib', 't/e2e/lib';
use Fixture qw(write_file);
use Samples;
use Test::Mutation::CLI;
use Test::Mutation::Settings;
use Test::Mutation::Source;

my $root   = File::Temp::tempdir( CLEANUP => 1 );
my $path   = write_file( "$root/summary.md", "preceding summary\n" );
my $config = Test::Mutation::Settings::of_call( { root => $root, github => 1 } );
my $result = Samples::result( statuses => ['Killed'] );
my $errors = q{};
open my $err, '>', \$errors or die "open warnings: $!";

local $fail_summary_lock = 1;
like dies {
    Test::Mutation::CLI->can('_report_to_github')
      ->( $result, { env => { GITHUB_STEP_SUMMARY => $path }, err => $err }, $config );
}, qr/cannot write \Q$path\E/, 'a rejected summary lock reaches the caller';
is Test::Mutation::Source::read_bytes($path), "preceding summary\n", 'a rejected lock preserves the shared summary';

done_testing;
