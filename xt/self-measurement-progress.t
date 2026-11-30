use v5.36;
use Test2::V0;
use Cwd        ();
use File::Temp ();
use lib 't/e2e/lib', 't/shim/lib', 'xt/lib';
use Fixture qw(write_file);
use SelfMeasurement;
use ShimHarness qw(run_command);

my $project = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $measure = Cwd::abs_path('xt/bin/confirm-self-measurement');
write_file( "$project/lib/Totals.pm", <<'PERL' );
package Totals;
sub sum { return $_[0] + $_[1] }
sub difference { return $_[0] - $_[1] }
1;
PERL
write_file( "$project/t/sum.t", <<'PERL' );
use Test::More tests => 1;
use Totals;
is Totals::sum(4, 0), 4;
PERL

my $libraries = $ENV{PERL5LIB} || q{};
my $run       = run_command( root => $project, command => [ $^X, $measure ], env => { PERL5LIB => $libraries } );
is $run->{status}, 1, 'the release measurement rejects the test gaps' or diag $run->{stderr};
my $result = SelfMeasurement::read_report("$project/mutation-report/mutation.json");
for my $status (qw(Survived NoCoverage)) {
    my ($entry) = grep { $_->{status} eq $status && $_->{mutant}->mutator eq 'arithmetic' } $result->entries->@*;
    ok $entry, "the report contains an arithmetic mutant with status $status" or next;
    my $id = $entry->{mutant}->id;
    like $run->{stderr}, qr/^Provisional \Q$status $id\E\n.*?^Conclude \|/ms,
      "the $status identifier is emitted before the final report";
}
unlike $run->{stderr}, qr/^Provisional Killed /m, 'detected mutants use the ordinary count';
done_testing;
