use v5.36;
use Test2::V0;
use Cwd         ();
use Digest::SHA ();
use File::Path  ();
use File::Temp  ();
use lib 't/lib';
use Capability;
use Test::Mutation::Report::Publication;
use Test::Mutation::Store::Key;

my $root  = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $other = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $dir   = "$root/artifacts/reports";
File::Path::make_path( $dir, "$other/elsewhere" );
my $marker = '.test-mutation-outputs';
my $name   = 'mutation.json';
my $digest = Digest::SHA::sha256_hex('sample');

sub contents ($file) {
    open my $in, '<:raw', $file or die "open $file: $!";
    local $/ = undef;
    return scalar <$in>;
}

open my $report, '>:raw', "$dir/$name" or die "create $name: $!";
print {$report} 'sample';
close $report or die "close $name: $!";
Test::Mutation::Report::Publication::record( $root, $dir, { $name => $digest } );
is Test::Mutation::Report::Publication::outputs( $dir, 'artifacts/reports' ),
  { $name => $digest, $marker => undef }, 'nested publication uses the project-relative path';
ok grep( { $_ eq "artifacts/reports/$name" } Test::Mutation::Store::Key::published_outputs( $root, [], [] )->@* ),
  'the input reader recognizes the same directory as the publisher';
my $html = 'mutation.html';
Test::Mutation::Report::Publication::record( $root, $dir, { $html => $digest } );
is Test::Mutation::Report::Publication::outputs( $dir, 'artifacts/reports' ),
  { $name => $digest, $html => $digest, $marker => undef }, 'a later publication retains both digests';
Test::Mutation::Report::Publication::record( $root, "$other/elsewhere", { $name => $digest } );
ok !-e "$other/elsewhere/$marker", 'an external destination receives no metadata';

subtest 'metadata follows the physical project boundary' => sub {
    my $alias = "$root/relocated-reports";
    Capability::has(
        'directory-symlinks',
        symlink( "$other/elsewhere", $alias ),
        'the account cannot create a report link'
    ) or return;
    Test::Mutation::Report::Publication::record( $root, $alias, { $name => $digest } );
    ok !-e "$other/elsewhere/$marker", 'a link to an external destination receives no metadata';
};

my $original = contents("$dir/$marker");
link "$dir/$marker", "$root/ordinary" or die "link the metadata: $!";
is Test::Mutation::Report::Publication::outputs( $dir, 'artifacts/reports' ), {},
  'a second name for the record prevents publication from claiming it';
Test::Mutation::Report::Publication::record( $root, $dir, { $name => '0' x 64 } );
is contents("$root/ordinary"), $original, 'updating publication leaves a linked input untouched';

for my $existing ( 0, 1 ) {
    my $race = "$root/replace-$existing";
    mkdir $race or die "create report directory: $!";
    my $path = "$race/$marker";
    Test::Mutation::Report::Publication::record( $root, $race, { $name => $digest } ) if $existing;
    my $sha   = \&Digest::SHA::sha256_hex;
    my $moved = 0;
    {
        no warnings 'redefine';
        local *Digest::SHA::sha256_hex = sub (@bytes) {
            if ( !$moved++ ) {
                rename $path, "$race/previous" or die "move the open record: $!";
                open my $input, '>:raw', $path or die "create replacement: $!";
                print {$input} 'project input';
                close $input or die "close replacement: $!";
            }
            return $sha->(@bytes);
        };
        Test::Mutation::Report::Publication::record( $root, $race, { $html => $digest } );
    }
    is contents($path), 'project input', "the replacement retains its bytes with an existing record of $existing";
}

done_testing;
