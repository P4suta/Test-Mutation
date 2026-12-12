use v5.36;
use Test2::V0;
use Cwd        ();
use File::Path ();
use File::Spec ();
use File::Temp ();

use lib 't/lib';
use Capability;
use Test::Mutation::Git;

# A property test of --since: random names, unique-line edits, and user diff settings against the edits the case made.
# Every line text is unique, so the edits fix the only longest common subsequence and the new-side changed lines.

my $null = File::Spec->devnull;
Capability::need( 'git', length qx{git --version 2>"$null"}, 'the test needs the git command' );

my $WHOLE_FILE = 2**31;
my $home       = File::Temp::tempdir( CLEANUP => 1 );

# Only the settings that a case writes apply, so the configuration of the machine can't change the expected lines.
local @ENV{qw(HOME XDG_CONFIG_HOME GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM)} = ( $home, $home, $null, 1 );
delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_EXTERNAL_DIFF GIT_DIFF_OPTS)};

my @NAMES = (
    'lib/Plain.pm',        'lib/With Space.pm',
    "lib/Caf\xc3\xa9.pm",  "lib/\xe6\x97\xa5\xe6\x9c\xac.pm",
    'lib/sub dir/Deep.pm', 'lib/b/Prefixed.pm',
    'a b/c d.pm',
);
push @NAMES, 'lib/Quote"d.pm', 'lib/Back\\slash.pm', "lib/Tab\tName.pm" if $^O ne 'MSWin32';

my @HEADER_LIKE =
  ( q{}, '++ b/lib/Plain.pm', '-- a/lib/Plain.pm', '@@ -1 +1 @@', 'diff --git a/x b/x', '\\ No newline', '+++ ' );

my $textconv = File::Temp->new( SUFFIX => '.pl' );
print {$textconv} "my \@lines = <>; shift \@lines; print \@lines;\n" or die "write the text conversion: $!";
close $textconv                                                      or die "close the text conversion: $!";

my @SETTINGS = (
    [ [ 'diff.noprefix',           'true' ] ],
    [ [ 'diff.mnemonicPrefix',     'true' ] ],
    [ [ 'diff.srcPrefix',          'SRC/' ], [ 'diff.dstPrefix', 'DST/' ] ],
    [ [ 'core.quotePath',          'false' ] ],
    [ [ 'diff.renames',            'false' ] ],
    [ [ 'diff.renames',            'copies' ] ],
    [ [ 'diff.interHunkContext',   '3' ] ],
    [ [ 'diff.context',            '5' ] ],
    [ [ 'color.ui',                'always' ], [ 'color.diff', 'always' ] ],
    [ [ 'diff.external',           'definitely-not-a-diff-program' ] ],
    [ [ 'diff.algorithm',          'patience' ] ],
    [ [ 'diff.algorithm',          'histogram' ] ],
    [ [ 'diff.indentHeuristic',    'false' ] ],
    [ [ 'diff.suppressBlankEmpty', 'true' ] ],
    [ [ 'diff.relative',           'false' ] ],
    [ [ 'diff.drop.textconv',      qq{"$^X" "} . $textconv->filename . q{"} ] ],
);

sub git ( $root, @arguments ) {
    system( 'git', '-C', $root, @arguments ) == 0 or die "git @arguments failed\n";
    return;
}

sub git_value ( $root, @arguments ) {
    open my $pipe, q{-|}, 'git', '-C', $root, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
      @arguments
      or die "start git @arguments: $!";
    chomp( my $value = readline $pipe );
    close $pipe or die "git @arguments failed";
    return $value;
}

sub write_bytes ( $path, $bytes ) {
    my ($directory) = $path =~ m{\A(.*)/};
    File::Path::make_path($directory);
    open my $handle, '>:raw', $path or die "write $path: $!";
    print {$handle} $bytes or die "write $path: $!";
    close $handle          or die "close $path: $!";
    return;
}

sub file_bytes ( $lines, $final_newline ) {
    return q{} if !@$lines;
    return join( "\n", @$lines ) . ( $final_newline ? "\n" : q{} );
}

sub full_lines ( $lines, $final_newline ) {
    return map { $_ < $#$lines || $final_newline ? "$lines->[$_]\n" : $lines->[$_] } 0 .. $#$lines;
}

sub ranges (@numbers) {
    my @ranges;
    for my $number (@numbers) {
        if ( @ranges && $ranges[-1][1] + 1 == $number ) { $ranges[-1][1] = $number }
        else                                            { push @ranges, [ $number, $number ] }
    }
    return \@ranges;
}

my $fresh = 0;

sub unique_line ($file) {
    my $prefix = $HEADER_LIKE[ int rand @HEADER_LIKE ];
    return join q{ }, grep { length } $prefix, 'new', $file, ++$fresh;
}

sub edit ( $file, $old, $budget ) {
    my @new;
    my $edits = 0;
    for my $line (@$old) {
        my $roll = $edits < $budget ? rand : 1;
        push @new, unique_line($file) if $roll < 0.1 && ++$edits;
        if    ( $roll < 0.25 && ++$edits ) { push @new, unique_line($file) }
        elsif ( $roll < 0.35 && ++$edits ) { }
        else                               { push @new, $line }
    }
    push @new, unique_line($file) if $edits < $budget && rand() < 0.2;
    return \@new;
}

sub expected_lines ( $old, $old_newline, $new, $new_newline ) {
    my %old  = map { $_ => 1 } full_lines( $old, $old_newline );
    my @full = full_lines( $new, $new_newline );
    return ranges( grep { !$old{ $full[ $_ - 1 ] } } 1 .. @full );
}

for my $case ( 1 .. 30 ) {
    my $root = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
    git( $root, 'init', '-q' );
    my @chosen   = ( sort { rand() <=> 0.5 } @NAMES )[ 0 .. 1 + int rand 3 ];
    my @settings = map { $SETTINGS[ int rand @SETTINGS ]->@* } 1 .. 1 + int rand 4;
    my ( %files, %expected );
    for my $index ( 0 .. $#chosen ) {
        my $kind    = (qw(modified modified modified deleted renamed copied added untracked))[ int rand 8 ];
        my $similar = $kind eq 'renamed' || $kind eq 'copied';

        # One edit adds at most two lines of under 50 bytes, so 30 lines of 8 bytes stay over 70 percent similar.
        $files{ $chosen[$index] } = {
            kind    => $kind,
            old     => [ map { "old $index $_" } 1 .. ( $similar ? 30 + int rand 10 : int rand 10 ) ],
            newline => $kind eq 'copied' || rand() < 0.8 ? 1 : 0,
        };
    }
    for my $name ( sort keys %files ) {
        my $file = $files{$name};
        next if $file->{kind} eq 'added' || $file->{kind} eq 'untracked';
        my $path = $file->{kind} eq 'copied' ? "$name.source" : $name;
        write_bytes( "$root/$path", file_bytes( $file->{old}, $file->{newline} ) );
    }
    git( $root, 'add', '-A' );
    git( $root, 'update-ref', 'HEAD',
        git_value( $root, 'commit-tree', git_value( $root, 'write-tree' ), '-m', 'base' ) );

    for my $name ( sort keys %files ) {
        my $file    = $files{$name};
        my $kind    = $file->{kind};
        my $newline = rand() < 0.8 ? 1 : 0;
        if ( $kind eq 'deleted' ) {
            unlink "$root/$name" or die "remove $name: $!";
            next;
        }
        if ( $kind eq 'added' || $kind eq 'untracked' ) {
            my $lines = [ map { unique_line($name) } 1 .. 1 + int rand 6 ];
            write_bytes( "$root/$name", file_bytes( $lines, $newline ) );
            git( $root, 'add', '--', $name ) if $kind eq 'added';
            $expected{$name} = $kind eq 'added' ? [ [ 1, scalar @$lines ] ] : [ [ 1, $WHOLE_FILE ] ];
            next;
        }

        # Copy detection would read a copy as a few changed lines, so --since must see a whole new file.
        if ( $kind eq 'copied' ) {
            my @source = ( $file->{old}->@*, unique_line($name) );
            write_bytes( "$root/$name.source", file_bytes( \@source, 1 ) );
            $expected{"$name.source"} = [ [ scalar @source, scalar @source ] ];
            my $copy = edit( $name, $file->{old}, 1 );
            write_bytes( "$root/$name", file_bytes( $copy, 1 ) );
            git( $root, 'add', '--', $name );
            $expected{$name} = [ [ 1, scalar @$copy ] ];
            next;
        }
        my $target = $name;
        if ( $kind eq 'renamed' ) {
            $target = "$name.moved";
            git( $root, 'mv', '--', $name, $target );
            $newline = $file->{newline};
        }
        my $new = edit( $name, $file->{old}, $kind eq 'renamed' ? 1 : 4 );
        write_bytes( "$root/$target", file_bytes( $new, $newline ) );
        my $lines = expected_lines( $file->{old}, $file->{newline}, $new, $newline );
        $expected{$target} = $lines if @$lines;
    }
    git( $root, 'config', @$_ ) for @settings;
    write_bytes( "$root/.git/info/attributes", "* diff=drop\n" );

    # Git lets the inherited context length of GIT_DIFF_OPTS override -U, so every other case sets one.
    my %environment = $case % 2 ? ( GIT_DIFF_OPTS => ( '--unified=3', '-u5' )[ int rand 2 ] ) : ();
    local @ENV{ keys %environment } = values %environment;

    my $shown = join q{, }, map { "$_->[0]=$_->[1]" } @settings,
      map { [ $_, $environment{$_} ] } sort keys %environment;
    is Test::Mutation::Git::changed( $root, 'HEAD' ), \%expected, "case $case reads every edit with $shown"
      or diag join "\n", map { "$_: $files{$_}{kind}" } sort keys %files;
}

done_testing;
