use v5.36;
use Test2::V0;
use Cwd            ();
use File::Basename ();
use File::Path     ();
use File::Spec     ();

use lib 't/lib';
use PhysicalPath;
use Bounded;
use Capability;
use Raised;
use Test::Mutation::Diff;
use Test::Mutation::Git;
use Test::Mutation::Pool;

my $null = File::Spec->devnull;
Capability::need( 'git', length qx{git --version 2>"$null"}, 'the test needs the git command' );

my $root = PhysicalPath::temporary();

sub git (@arguments) {
    my @command = ( 'git', '-C', $root, @arguments );
    system(@command) == 0 or die "git @arguments failed";
    return;
}

sub git_value (@arguments) {
    open my $pipe, q{-|}, 'git', '-C', $root, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
      @arguments
      or die "start git @arguments: $!";
    chomp( my $value = readline $pipe );
    close $pipe or die "git @arguments failed";
    return $value;
}

sub write_lines ( $path, @lines ) {
    my ($directory) = "$root/$path" =~ m{\A(.*)/};
    File::Path::make_path($directory);
    open my $handle, '>', "$root/$path" or die "write $path: $!";
    print {$handle} map { "$_\n" } @lines or die "write $path: $!";
    close $handle                         or die "close $path: $!";
    return;
}

sub changed ( $directory, $revision ) {
    my ( $ended, $paths ) = Bounded::ended( 3, sub { return Test::Mutation::Git::changed( $directory, $revision ) } );
    die "Git did not finish reading the changed paths\n" unless $ended;
    return $paths;
}

my @lines = map { "line $_" } 1 .. 80;
write_lines( 'lib/Kept.pm', @lines );
git( 'init',       '-q' );
git( 'add',        q{.} );
git( 'update-ref', 'HEAD', git_value( 'commit-tree', git_value('write-tree'), '-m', 'initial' ) );

is changed( $root, 'HEAD' ), {}, 'an unchanged tree has no changed line';

$lines[2]  = 'another third line';
$lines[69] = 'another line seventy';
write_lines( 'lib/Kept.pm',  @lines );
write_lines( 'lib/Added.pm', map { "new $_" } 1 .. 100 );
my $changed = changed( $root, 'HEAD' );
is $changed->{'lib/Kept.pm'}, [ [ 3, 3 ], [ 70, 70 ] ], 'the changed lines of a tracked file';
is [ sort keys $changed->%* ], [ 'lib/Added.pm', 'lib/Kept.pm' ], 'a file that git does not track is changed too';
ok Test::Mutation::Diff::touches( $changed->{'lib/Added.pm'}, 100_000, 100_000 ),
  'and every line of it counts as changed';

like Raised::error( sub { changed( $root, 'no-such-revision' ) } ),
  [ 'usage', 'revision-unknown', 'no commit matches revision "no-such-revision"' ],
  'an unknown revision names the input to fix';

# The temporary directory may lie inside a work tree, so the search of git for a repository stops at its parent.
my $plain = PhysicalPath::temporary();
{
    local $ENV{GIT_CEILING_DIRECTORIES} = File::Basename::dirname($plain);
    like Raised::message( sub { changed( $plain, 'HEAD' ) } ),
      qr/\Agit rev-parse failed: [^\n]+\z/,
      'a directory outside a repository gives the reason of git';
}

subtest 'all Git queries use the shared process supervisor' => sub {
    my @commands;
    no warnings 'redefine';
    local *Test::Mutation::Pool::capture = sub ( $command, $cwd ) {
        push @commands, $command;
        my %output = ( 'rev-parse' => "commit\n", diff => q{}, 'ls-files' => "fresh.pm\0" );
        return { exit => 0, signal => 0, output => $output{ $command->[4] }, errors => q{} };
    };
    my $fresh = changed( $root, 'HEAD' );
    is [ map { $_->[4] } @commands ], [qw(rev-parse diff ls-files)], 'the supervisor reads each query';
    is [ sort keys %$fresh ],         ['fresh.pm'],                  'Git discovery consumes the supervisor output';
};

subtest 'Git can enter an explicit root when the caller directory has no name' => sub {
    my @locations;
    no warnings 'redefine';
    local *Cwd::getcwd                   = sub { return };
    local *Test::Mutation::Pool::capture = sub ( $command, $cwd ) {
        push @locations, $cwd;
        my %output = ( 'rev-parse' => "commit\n", diff => q{}, 'ls-files' => "fresh.pm\0" );
        return { exit => 0, signal => 0, output => $output{ $command->[4] }, errors => q{} };
    };
    is [ sort keys changed( $root, 'HEAD' )->%* ], ['fresh.pm'],    'the absolute Git root remains usable';
    is \@locations,                                [ ($root) x 3 ], 'each query enters the available absolute root';
};

{
    local $ENV{PATH} = $plain;
    like Raised::message( sub { changed( $root, 'HEAD' ) } ),
      qr/\Agit rev-parse failed: cannot start git: [^\n]+\z/,
      'a machine without git gets a message that names the command';
}

{
    no warnings 'redefine';
    local *Test::Mutation::Pool::capture = sub (@) {
        Test::Mutation::Error::raise( 'process-unstartable', reason => 'temporary failure' );
    };
    like Raised::error( sub { changed( $root, 'HEAD' ) } ),
      [ 'environment', 'git-unstartable', qr/\Acannot start git: \S[^\n]*\z/ ],
      'a system that refuses a process gives its reason at once';
}

subtest 'Git reports a query that passed a bound of its probe' => sub {
    no warnings 'redefine';
    for my $case (
        [ timed_out  => 'git rev-parse failed: it passed the deadline of a probe' ],
        [ overflowed => 'git rev-parse failed: its output passed the bound of a probe' ]
      )
    {
        my ( $bound, $message ) = @$case;
        local *Test::Mutation::Pool::capture = sub (@) {
            return { exit => 0, signal => 0, output => "commit\n", errors => q{}, $bound => 1 };
        };
        is Raised::error( sub { changed( $root, 'HEAD' ) } ), [ 'environment', 'git-failed', $message ],
          "a query with $bound set fails with its reason";
    }
};

subtest 'Git distinguishes missing diagnostics from supervisor failures' => sub {
    no warnings 'redefine';
    local *Test::Mutation::Pool::capture = sub (@) {
        return { exit => 2, signal => 0, output => q{}, errors => q{} };
    };
    is Raised::error( sub { changed( $root, 'HEAD' ) } ),
      [ 'environment', 'git-silent', 'git rev-parse failed' ], 'an unsuccessful command can have no stderr';

    local *Test::Mutation::Pool::capture = sub (@) { die "unexpected supervisor failure\n" };
    is dies { changed( $root, 'HEAD' ) }, "unexpected supervisor failure\n", 'a plain exception propagates';

    my $error = bless {}, 'GitTest::Unexpected';
    local *Test::Mutation::Pool::capture = sub (@) { die $error };
    ok( ( dies { changed( $root, 'HEAD' ) } ) == $error, 'an unrelated exception keeps its identity' );
};

done_testing;
