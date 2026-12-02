use v5.36;
use Test2::V0;
use Config qw(%Config);
use Cwd    ();
use Devel::Cover::DB;
use File::Path ();
use File::Temp ();
use lib 't/e2e/lib', 't/shim/lib', 't/lib', 'xt/lib';
use Fixture qw(write_file);
use Gate;
use LibraryCoverage;
use ShimHarness qw(run_command);

sub raw_run ( $directory, $name, $digest, $statement, $branch ) {
    my $path = "$directory/runs/$name";
    my $run  = {
        collected => [qw(statement branch condition)],
        count     => { 'lib/One.pm' => { statement => $statement, branch => [$branch] } },
        digests   => { 'lib/One.pm' => $digest },
    };
    Devel::Cover::DB->new( db => $path, runs => { $name => $run } )->write;
    return;
}

subtest 'raw runs are reduced into one bounded coverage witness' => sub {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    File::Path::make_path("$directory/runs");
    raw_run( $directory, 'one', 'stable', [ 2, 0 ], [ 3, 0 ] );
    raw_run( $directory, 'two', 'stable', [ 0, 5 ], [ 0, 7 ] );

    my $database = LibraryCoverage::bounded_database($directory);
    is [ keys $database->{runs}->%* ], ['bounded'], 'the accumulator retains one synthetic run';
    is $database->{runs}{bounded}{count}{'lib/One.pm'},
      { statement => [ 2, 5 ], branch => [ [ 3, 7 ] ] },
      'statement and branch observations are combined point by point';
};

subtest 'coverage aggregation rejects a source change' => sub {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    File::Path::make_path("$directory/runs");
    raw_run( $directory, 'one', 'before', [1], [ 1, 0 ] );
    raw_run( $directory, 'two', 'after',  [1], [ 0, 1 ] );

    like dies { LibraryCoverage::bounded_database($directory) }, qr/source changed.*lib\/One[.]pm/,
      'coverage from another source revision is rejected';
};

my $project  = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $measure  = Cwd::abs_path('xt/bin/measure-coverage');
my $test_lib = "$project/test-lib";
my $paths    = join $Config{path_sep}, grep { defined && length } $test_lib, Cwd::abs_path('t/lib'),
  Cwd::abs_path('xt/lib'), $ENV{PERL5LIB};
File::Path::make_path( map { "$project/t/$_" } qw(shim assumptions contract discovery e2e) );
File::Path::make_path($test_lib);
write_file( "$project/xt/release/coverage.tsv",     "statement\t1\t1\nbranch\t1\t1\n" );
write_file( "$test_lib/RejectUnboundedCoverage.pm", <<'PERL' );
package RejectUnboundedCoverage;
use v5.36;
use Devel::Cover::DB ();
no warnings 'redefine';
*Devel::Cover::DB::merge_runs = sub { die "unbounded coverage merge called\n" };
1;
PERL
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

my @runs = map {
    run_command(
        root    => $project,
        command => [ $^X, $measure ],
        env     => {
            PERL5LIB => $paths,
            PERL5OPT => join( q{ }, grep { defined && length } '-MRejectUnboundedCoverage', $ENV{PERL5OPT} ),
            TEST_MUTATION_BRANCH_FIXTURE_ONE_SIDE => $_,
        },
    );
} 0, 1;
my ( $complete, $partial ) = @runs;
is $complete->{status}, 0, 'observing both sides of the guard passes the floor' or diag $complete->{stderr};
like $complete->{stdout},   qr/^branch coverage across 1 modules: 2\/2 /m, 'both outcomes count as branches';
unlike $complete->{stdout}, qr/^condition coverage /m,                     'the release result keeps its two criteria';

subtest 'the coverage gate rejects an unobserved outcome' => sub {
    isnt $partial->{status}, 0, 'observing one side of the guard fails the floor';
    like $partial->{stderr}, qr/^branch coverage 1\/2 is below 1\/1$/m, 'only one outcome was observed';
};
Gate::checked( 'instrumented runs', scalar @runs, at_least => 2 );
done_testing;
