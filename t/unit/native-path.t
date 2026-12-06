use v5.36;
use Test2::V0;
use File::Spec::Win32 ();
use Test::Mutation::NativePath;
use Test::Mutation::Select;

subtest 'native path operations require one string argument' => sub {
    for my $name (qw(bytes literal)) {
        my $convert = Test::Mutation::NativePath->can($name);
        isa_ok dies { $convert->( 'path', 'extra' ) }, ['Error::TypeTiny::WrongNumberOfParameters'],
          "$name rejects a second path argument";
        isa_ok dies { $convert->(undef) }, ['Error::TypeTiny::Assertion'], "$name rejects an undefined path";
    }
};

subtest 'POSIX native bytes preserve byte paths and UTF-8 encode characters' => sub {
    local $^O = 'linux';
    my $bytes = pack 'H*', '66ff';
    is Test::Mutation::NativePath::bytes($bytes), $bytes, 'an invalid UTF-8 octet remains a filesystem byte';

    my $accent = chr 0xe9;
    utf8::upgrade($accent);
    is unpack( 'H*', Test::Mutation::NativePath::bytes($accent) ), 'c3a9', 'a character path has fixed UTF-8 bytes';

    my $ascii = 'plain';
    utf8::upgrade($ascii);
    is unpack( 'H*', Test::Mutation::NativePath::bytes($ascii) ), '706c61696e',
      'a flagged ASCII path becomes ordinary bytes';
};

subtest 'Windows native bytes use the active ANSI code page' => sub {
    local $^O = 'MSWin32';
    local $INC{'Win32.pm'} = __FILE__;
    no warnings qw(once redefine);

    for my $case ( [ 932, 0x30bd, '835c' ], [ 1252, 0xe9, 'e9' ], [ 65001, 0x1f4d7, 'f09f9397' ] ) {
        my ( $page, $codepoint, $hex ) = @$case;
        local *Win32::GetACP = sub { return $page };
        my $characters = chr $codepoint;
        utf8::upgrade($characters);
        my $native = Test::Mutation::NativePath::bytes($characters);
        is unpack( 'H*', $native ), $hex, "code page $page has the fixed native byte oracle";
        my $literal = Test::Mutation::NativePath::literal($characters);
        is $literal, "CORE::pack(q{H*},q{$hex})", "code page $page generates a byte literal";
        my $embedded = eval $literal;    ## no critic (BuiltinFunctions::ProhibitStringyEval)
        is $@,        q{},     "the code page $page literal compiles";
        is $embedded, $native, "the code page $page literal restores the native bytes";
    }

    local *Win32::GetACP = sub { return 932 };
    my $native = pack 'H*', '835c';
    is Test::Mutation::NativePath::bytes($native), $native, 'native CP932 bytes are not transcoded';

    local *Win32::GetACP = sub { return 1252 };
    my $unrepresentable = chr 0x30bd;
    utf8::upgrade($unrepresentable);
    like dies { Test::Mutation::NativePath::bytes($unrepresentable) }, qr/does not map|represent/,
      'an unrepresentable Windows path fails instead of selecting another file';
};

subtest 'Windows interpreter lookup decodes the command and its search path before splitting components' => sub {
    my $bytes     = pack 'H*', '835c';
    my $character = chr 0x30bd;
    my @locations;
    local $^O              = 'MSWin32';
    local @File::Spec::ISA = ('File::Spec::Win32');    ## no critic (Variables::ProtectPrivateVars)
    local $INC{'Win32.pm'} = __FILE__;
    no warnings qw(once redefine);
    local *Win32::GetACP                  = sub { return 932 };
    local *File::Spec::path               = sub { return "Q:/tools-$bytes" };
    local *Test::Mutation::Tree::absolute = sub ( $path, $root ) {
        push @locations, $path;
        return $^X;
    };
    my @interpreter = Test::Mutation::Select->can('_interpreter')->( 'Q:/project', "perl-$bytes" );
    is \@interpreter, [ $^X, 0 + $] ], 'finding the running interpreter returns its executable and Perl version';
    is \@locations, ["Q:\\tools-$character\\perl-$character.exe"],
      'the backslash byte inside either CP932 character stays inside its path component';
};

done_testing;
