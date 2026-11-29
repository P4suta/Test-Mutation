use v5.36;
use Test2::V0;
use Config     qw(%Config);
use Cwd        ();
use File::Path ();
use File::Temp ();
use lib 't/e2e/lib', 't/shim/lib';
use Fixture     qw(write_file);
use ShimHarness qw(run_command);

my $project = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $measure = Cwd::abs_path('xt/bin/measure-coverage');
my $paths   = join $Config{path_sep}, grep { defined && length } Cwd::abs_path('t/lib'), Cwd::abs_path('xt/lib'),
  $ENV{PERL5LIB};
File::Path::make_path( map { "$project/t/$_" } qw(shim assumptions contract discovery e2e) );
write_file( "$project/xt/release/coverage.tsv",            "statement\t1\t1\nbranch\t1\t1\n" );
write_file( "$project/lib/Test/Mutation/BranchFixture.pm", <<'PERL' );
package Test::Mutation::BranchFixture;
use v5.36;
sub value ($input) {
    $input = 0 unless defined $input;
    return $input;
}
1;
PERL
write_file( "$project/t/unit/branch.t", <<'PERL' );
use v5.36;
use Test::More;
use Test::Mutation::BranchFixture ();
is Test::Mutation::BranchFixture::value(undef), 0, 'an absent value uses the default';
is Test::Mutation::BranchFixture::value(4), 4, 'a supplied value stays intact'
  unless $ENV{TEST_MUTATION_BRANCH_FIXTURE_ONE_SIDE};
done_testing;
PERL

for my $one_side ( 0, 1 ) {
    my $result = run_command(
        root    => $project,
        command => [ $^X, $measure ],
        env     => { PERL5LIB => $paths, TEST_MUTATION_BRANCH_FIXTURE_ONE_SIDE => $one_side },
    );
    if ($one_side) {
        isnt $result->{status}, 0, 'observing one side of the guard fails the floor';
        like $result->{stderr}, qr/^branch coverage 1\/2 is below 1\/1$/m, 'only one outcome was observed';
    }
    else {
        is $result->{status}, 0, 'observing both sides of the guard passes the floor' or diag $result->{stderr};
        like $result->{stdout},   qr/^branch coverage across 1 modules: 2\/2 /m, 'both outcomes count as branches';
        unlike $result->{stdout}, qr/^condition coverage /m, 'the release result keeps its two criteria';
    }
}
done_testing;
