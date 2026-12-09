use v5.36;
use Test2::V0;
use File::Path ();
use File::Temp ();
use Test::Mutation::NativePath;
use Test::Mutation::Runner;
use Test::Mutation::Source;
use Test::Mutation::Syntax::PPI;
use Test::Mutation::Witness;

# The run copies the source of the shim from the first entry of @INC that supplies it.
# An entry is a directory or a hook, and an outer run serves the file through its own hook.

my $SHIM  = "package Test::Mutation::Shim;\nmy \$GENERATION = 0;\n1;\n";
my $THIRD = "package Test::Mutation::Shim::G3;\nmy \$GENERATION = 3;\n1;\n";

sub handle_of ($text) {
    open my $handle, '<', \$text or die "open: $!";
    return $handle;
}

sub directory_with ($text) {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    File::Path::make_path("$directory/Test/Mutation");
    open my $handle, '>:raw', "$directory/Test/Mutation/Shim.pm" or die "write: $!";
    print {$handle} $text or die "write: $!";
    close $handle         or die "close: $!";
    return $directory;
}

# A test function may load a module on its first use, so the changed search path lasts for the one call.
# A hook of the tests answers for the shim alone, as the hook of an outer run answers for its targets alone.
sub shim_through (@entries) {
    local @INC = @entries;
    my $text = eval { Test::Mutation::Runner::shim_text(3) };
    return defined $text ? $text : "died: $@";
}

sub hook ($answer) {
    return sub ( $self, $file ) { return $file eq 'Test/Mutation/Shim.pm' ? $answer->() : () };
}

subtest 'the shim of the distribution is renamed for its generation' => sub {
    my $text = Test::Mutation::Runner::shim_text(3);
    like $text,   qr/^package Test::Mutation::Shim::G3;$/m, 'the package carries the generation';
    like $text,   qr/^my \$GENERATION = 3;$/m,              'the generation number is set';
    unlike $text, qr/^package Test::Mutation::Shim;$/m,     'the original package line is gone';
};

subtest 'the Windows driver supplies a code page to an older target' => sub {
    my $text;
    {
        no warnings qw(once redefine);
        local $^O              = 'MSWin32';
        local $INC{'Win32.pm'} = 'fixture';
        local *Win32::GetACP   = sub { return 932 };
        $text = Test::Mutation::Runner::shim_text(732);
    }
    like $text, qr/^my \$WINDOWS_CODE_PAGE = 932;$/m, 'the generated shim carries the driver code page';
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    my $path      = "$directory/older-target.pm";
    open my $file, '>:raw', $path or die "write the generated shim: $!";
    print {$file} $text or die "write the generated shim: $!";
    close $file         or die "close the generated shim: $!";
    {
        no warnings qw(once redefine);
        local $^O              = 'MSWin32';
        local $INC{'Win32.pm'} = 'fixture';
        local *Win32::GetACP   = sub { return };
        require $path;
        my $normalize = Test::Mutation::Shim::G732->can('_disk_path');
        my $native    = pack( 'H*', '835c' );
        is $normalize->("C:\\lib\\$native.pm"), "C:/lib/$native.pm", 'the older target uses the supplied code page';
    }
};

subtest 'the generated shim receives the driver through the native path boundary' => sub {
    my @paths;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::NativePath::bytes = sub ($path) {
        push @paths, $path;
        return pack 'H*', '835c';
    };
    my $text = Test::Mutation::Runner::shim_text(733);
    like $text, qr/^my \$IDENTITY_PERL = pack 'H[*]', '835c';$/m,
      'the generated identity contains the native driver bytes';
    is \@paths, [$^X], 'the boundary receives the driver path once';
};

subtest 'a traced distribution shim supplies the next generation' => sub {
    my $path = 'lib/Test/Mutation/Shim.pm';
    my $source =
      Test::Mutation::Source->from_bytes( path => $path, bytes => Test::Mutation::Source::read_bytes($path) );
    my $offset = Test::Mutation::Syntax::PPI::witness_offsets($source)->[0];
    my $traced = Test::Mutation::Witness::trace(
        text       => $source->text,
        offset     => $offset,
        line       => $source->position_of($offset)->[0],
        generation => 2,
        index      => 0,
        target     => $path,
        work       => '/work',
        descriptor => 3,
    );
    my $tracer = substr $traced, $offset, length($traced) - length( $source->text );
    my $nested = shim_through( hook( sub { return handle_of($traced) } ), @INC );
    is index( $nested, $tracer ), $offset, 'the outer tracer keeps its source position';
    $nested =~ s/\Q$tracer\E//;
    ok $nested eq Test::Mutation::Runner::shim_text(3), 'all source lines match the untraced next generation';
};

subtest 'a directory supplies the text, and the text gets the generation' => sub {
    is shim_through( directory_with($SHIM), @INC ), $THIRD, 'the package and the generation carry the number';
};

subtest 'generation declarations preserve the source line endings' => sub {
    my $fixture = $SHIM =~ s/1;\n/my \$IDENTITY_PERL;\n1;\n/r;
    my $driver  = $^X;
    utf8::encode($driver) if utf8::is_utf8($driver);
    my $hex      = unpack 'H*', $driver;
    my $expected = $THIRD =~ s/1;\n/my \$IDENTITY_PERL = pack 'H*', '$hex';\n1;\n/r;
    for my $ending ( "\n", "\r\n" ) {
        my $bytes = $fixture =~ s/\n/$ending/gr;
        is shim_through( directory_with($bytes), @INC ), $expected =~ s/\n/$ending/gr,
          'the directory supplies the driver identity and all original line endings';
    }
};

subtest 'entries without the file are passed over' => sub {
    my @asked;
    my $text = shim_through(
        sub ( $self, $file ) { push @asked, $file; return },
        [ sub { die "an array entry is no source for the run\n" } ],
        hook(
            sub {
                return sub { return 0 }
            }
        ),
        File::Temp::tempdir( CLEANUP => 1 ),
        directory_with($SHIM),
        @INC,
    );
    is $text,   $THIRD,                    'the text comes from the first directory that has the file';
    is \@asked, ['Test/Mutation/Shim.pm'], 'a hook is asked for the file by its name';
};

subtest 'a hook supplies the text through a file handle' => sub {
    my $before = "a line that perl would compile first\n";
    is shim_through( hook( sub { return ( \$before, handle_of($SHIM) ) } ), @INC ), $THIRD,
      'the text of the handle, without the text that comes before it';

    my @seen;
    my $filter = sub { push @seen, $_; return length $_ ? 1 : 0 };
    is shim_through( hook( sub { return ( handle_of($SHIM), $filter ) } ), @INC ), $THIRD,
      'the text of a handle with a filter';
    is \@seen, [ ( split /^/, $SHIM ), q{} ], 'the filter gets each line and then the end, as it does when perl reads';
};

subtest 'a missing file and an unexpected text stop the run' => sub {
    is shim_through( sub { return } ), "died: cannot find Test/Mutation/Shim.pm\n", 'no entry has the file';
    for my $text ( "package Test::Mutation::Shim;\n1;\n", "package Other;\nmy \$GENERATION = 0;\n1;\n" ) {
        is shim_through( directory_with($text), @INC ), "died: cannot prepare the shim for generation 3\n",
          'a text without ' . ( $text =~ /GENERATION/ ? 'the package line' : 'the generation line' );
    }
    my $quoted = "package Other;\nmy \$hint = q{package Test::Mutation::Shim;};\nmy \$GENERATION = 0;\n1;\n";
    is shim_through( hook( sub { return handle_of($quoted) } ), @INC ),
      "died: cannot prepare the shim for generation 3\n",
      'a package name inside a string does not declare the shim';
};

done_testing;
