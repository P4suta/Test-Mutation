use v5.36;
use Test2::V0;
use Cwd        ();
use File::Temp ();
use lib 't/e2e/lib', 't/lib', 't/shim/lib', 'xt/lib';
use Fixture qw(write_file);
use Gate;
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
subtest 'the release measurement rejects known test gaps' => sub {
    is $run->{status}, 1, 'the fixture fails the release measurement' or diag $run->{stderr};
    like $run->{stderr}, qr/score .* is below the gate of 100%/, 'the uncovered behavior triggers the score gate';
};
my $result = SelfMeasurement::read_report("$project/mutation-report/mutation.json");
my @ids    = sort map { $_->{mutant}->id } $result->entries->@*;
Gate::checked( 'fixture mutants', scalar @ids, at_least => 6 );
is [ sort $run->{stderr} =~ /^Started ([a-f0-9]{12})$/mg ], \@ids, 'the log identifies each scheduled mutant';
is [ sort $run->{stderr} =~ /^(?:Completed|Provisional \w+) ([a-f0-9]{12})$/mg ], \@ids,
  'the log identifies which mutants reached a verdict';

for my $status (qw(Survived NoCoverage)) {
    my ($entry) = grep { $_->{status} eq $status && $_->{mutant}->mutator eq 'arithmetic' } $result->entries->@*;
    ok $entry, "the report contains an arithmetic mutant with status $status" or next;
    my $id = $entry->{mutant}->id;
    like $run->{stderr}, qr/^Started \Q$id\E\n.*?^Provisional \Q$status $id\E$/ms,
      "the $status identifier is written before a verdict is available";
    like $run->{stderr}, qr/^Provisional \Q$status $id\E\n.*?^Conclude \|/ms,
      "the $status identifier is emitted before the final report";
}
unlike $run->{stderr}, qr/^Provisional Killed /m, 'detected mutants use the ordinary count';
done_testing;
