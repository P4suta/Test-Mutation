use v5.36;
use Test2::V0;
use Errno      ();
use File::Temp ();
use lib 'xt/lib';

our $close_error;    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::closedir = sub : prototype(*) ($directory) {
        my $closed = CORE::closedir($directory);
        return $closed unless $close_error && caller eq 'LibraryCoverage';
        $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
}
use LibraryCoverage;

subtest 'raw coverage runs must identify the same source and criteria before aggregation' => sub {
    my $directory = File::Temp->newdir;
    my $runs      = "$directory/runs";
    my $file      = 'lib/One.pm';
    my $first_run =
      { collected => [qw(statement branch)], count => { $file => { statement => [1] } }, digests => { $file => '0' } };
    my $next_run =
      { collected => [qw(branch statement)], count => { $file => { statement => [2] } }, digests => { $file => '0' } };
    my %raw = ( "$runs/one" => { one => $first_run }, "$runs/two" => { two => $next_run } );
    my ( @merged, $after_merge );
    no warnings qw(once redefine);
    local $INC{'Devel/Cover/DB.pm'} = __FILE__;
    local *Devel::Cover::DB::new = sub ( $class, %fields ) {
        return bless( exists $fields{db} ? { runs => $raw{ $fields{db} } } : \%fields, $class );
    };
    local *Devel::Cover::DB::merge = sub ( $database, $normalized ) {
        push @merged, $normalized->{runs};
        $database->{runs} = $normalized->{runs};
        $after_merge->($database) if $after_merge;
        return;
    };
    my $collect = sub { return LibraryCoverage::bounded_database("$directory") };
    like dies { $collect->() }, qr/read coverage runs:/, 'an unreadable run directory cannot produce totals';
    mkdir $runs or die "create coverage runs: $!";
    like dies { $collect->() }, qr/no coverage runs found/, 'an empty directory cannot produce totals';
    for my $path ( sort keys %raw ) {
        open my $handle, '>', $path or die "create $path: $!";
        close $handle or die "close $path: $!";
    }
    {
        local $close_error = 1;
        like dies { $collect->() }, qr/close coverage runs:/, 'a failed directory close rejects the listing';
    }
    my $result = $collect->();
    isa_ok $result, ['Devel::Cover::DB'], 'the caller receives the completed database';
    is \@merged, [ map { { bounded => { %$_, collected => [qw(branch statement)] } } } $first_run, $next_run ],
      'each run reaches the same accumulator with its own counts, digests and sorted criteria';
    {
        local $raw{"$runs/two"} = { one => $first_run, two => $next_run };
        like dies { $collect->() }, qr/must contain one witness/, 'one file cannot supply two coverage runs';
    }
    for my $case (
        [ collected => {},                       qr/no collected criteria/ ],
        [ count     => [],                       qr/no counts/ ],
        [ digests   => [],                       qr/no source digests/ ],
        [ collected => [qw(branch branch)],      qr/repeats a criterion/ ],
        [ collected => ['statement'],            qr/criteria changed/ ],
        [ digests   => { $file => undef },       qr/no digest for lib\/One[.]pm/ ],
        [ digests   => { $file => q{} },         qr/no digest for lib\/One[.]pm/ ],
        [ digests   => { $file => 'different' }, qr/source changed for lib\/One[.]pm/ ],
      )
    {
        my ( $field, $value, $error ) = @$case;
        local $next_run->{$field} = $value;
        like dies { $collect->() }, $error, "invalid $field data prevents aggregation";
    }
    $after_merge = sub ($database) { $database->{changed_files}{$file} = 1 };
    like dies { $collect->() }, qr/source changed while merging/,
      'source changes reported by the merger reject the run';
    $after_merge = sub ($database) { $database->{runs}{extra} = {} };
    like dies { $collect->() }, qr/aggregation exceeded one witness/, 'the merged result must have exactly one witness';
};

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
done_testing;
