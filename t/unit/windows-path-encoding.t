use v5.36;
use Test2::V0;
use Encode ();
use Test::Mutation::Tree;
use Test::Mutation::Windows::Path;

my $japanese = chr(0x6e2c) . chr(0x5b9a);
my $accented = "C:/caf" . chr(0xe9);
my $emoji    = "C:/" . chr(0x1f4d7);
for my $case ( [ 932, $japanese ], [ 1252, $accented ], [ 65001, $emoji ] ) {
    my ( $page, $name ) = @$case;
    my $bytes = Encode::encode( "cp$page", $name );
    local $INC{'Win32.pm'} = __FILE__;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Win32::GetACP = sub { return $page };
    is Test::Mutation::Windows::Path::characters($bytes), $name, "code page $page bytes become the original characters";
    is Test::Mutation::Windows::Path::wide($bytes), Encode::encode( 'UTF-16LE', "$name\0" ),
      "native bytes in code page $page identify the same Windows path";
}
{
    utf8::upgrade($emoji);
    local $INC{'Win32.pm'} = __FILE__;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Win32::GetACP = sub { die 'the Unicode name already contains characters' };
    is Test::Mutation::Windows::Path::characters($emoji), $emoji, 'an already decoded argument keeps its value';
    my $ascii = join q{}, map { chr } 0 .. 127;
    is Test::Mutation::Windows::Path::characters($ascii), $ascii, 'ASCII arguments need no native code-page lookup';
    is Test::Mutation::Windows::Path::wide($emoji), Encode::encode( 'UTF-16LE', "$emoji\0" ),
      'a Unicode scalar retains its supplementary character and receives one terminator';
}
subtest 'a CP932 trail byte identifies its filename during separator conversion' => sub {
    local $^O = 'MSWin32';
    local $INC{'Win32.pm'} = __FILE__;
    no warnings qw(once redefine);
    local *Win32::GetACP = sub { return 932 };
    my $native   = "Q:\\\x83\x5c\\lib";
    my $expected = "Q:/\x83\x5c/lib";
    is Test::Mutation::Tree::find_root($native), $expected,
      'the filesystem receives the original multibyte name with forward separators';
    my $text = 'Q:/' . chr(0x30bd) . '/lib';
    is Test::Mutation::Windows::Path::forward_slashes($native), $text, 'display paths contain decoded characters';
    is Test::Mutation::Windows::Path::forward_slashes( 'Q:\\' . chr(0x30bd) . '\\lib' ), $text,
      'a character path retains the same filename';
};
done_testing;
