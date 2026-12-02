use v5.36;
use Test2::V0;
use Devel::Cover::DB;
use File::Path ();
use File::Temp ();
use lib 'xt/lib';
use LibraryCoverage;

my $floors = { statement => [ 7,  9 ],  branch => [ 2, 3 ] };
my $counts = { statement => [ 14, 18 ], branch => [ 4, 6 ] };
is LibraryCoverage::findings( $counts, $floors ), [], 'both exact fractions can meet their floors';
is LibraryCoverage::findings( { %$counts, statement => [ 13, 17 ] }, $floors ),
  ['statement coverage 13/17 is below 7/9'], 'a statement regression cannot hide behind branch coverage';
is LibraryCoverage::findings( { %$counts, branch => [ 19999, 30000 ] }, $floors ),
  ['branch coverage 19999/30000 is below 2/3'], 'rounding the percentage cannot hide a branch regression';
is LibraryCoverage::findings( { statement => [ 0, 0 ], branch => [ 0, 0 ] }, $floors ),
  [ 'statement coverage has no observations', 'branch coverage has no observations' ],
  'an empty measurement cannot pass';

my @rows = ( "statement\t7\t9\n", "branch\t2\t3\n" );
is LibraryCoverage::floors( [ reverse @rows ] ), $floors,
  'the release table keeps separate exact fractions in any order';
is LibraryCoverage::floors( [ "branch\t0\t1", "statement\t9\t9" ] ),
  { branch => [ 0, 1 ], statement => [ 9, 9 ] }, 'committed floors can include zero or all observed locations';
for my $case (
    [ [],                  qr/missing statement/ ],
    [ [ $rows[0] ],        qr/missing branch/ ],
    [ [ @rows, $rows[0] ], qr/duplicate statement/ ],
    (
        map { [ [ @rows, $_ ], qr/invalid coverage floor/ ] } "line\t1\t2",
        "branch\t2\t1", "branch\t0\t0", "branch\t-1\t2", "branch\t1.0\t2", "statement\t1\t2\textra"
    )
  )
{
    like dies { LibraryCoverage::floors( $case->[0] ) }, $case->[1], 'malformed or incomplete release floors fail';
}

my $files = [qw(lib/One.pm lib/Deep/Two.pm)];
is LibraryCoverage::sources( $files, [qw(t/tests.t lib/Deep/Two.pm /repo/lib/One.pm)], '/repo' ),
  [qw(/repo/lib/One.pm lib/Deep/Two.pm)], 'the report counts each project module under its measured path';
like dies { LibraryCoverage::sources( $files, [ 'lib/One.pm', '/elsewhere/lib/Deep/Two.pm' ], '/repo' ) },
  qr/missing.*lib\/Deep\/Two[.]pm/, 'a measurement of another checkout cannot stand in for an unmeasured source';
like dies { LibraryCoverage::sources( $files, [ @$files, '/repo/lib/One.pm' ], '/repo' ) },
  qr/duplicate.*lib\/One[.]pm/,
  'two databases for the same source cannot inflate the total';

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

subtest 'a source change cannot be hidden by coverage aggregation' => sub {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    File::Path::make_path("$directory/runs");
    raw_run( $directory, 'one', 'before', [1], [ 1, 0 ] );
    raw_run( $directory, 'two', 'after',  [1], [ 0, 1 ] );

    like dies { LibraryCoverage::bounded_database($directory) }, qr/source changed.*lib\/One[.]pm/,
      'coverage from another source revision is rejected';
};
done_testing;
