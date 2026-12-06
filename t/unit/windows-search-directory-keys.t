use v5.36;
use Test2::V0;
use Cwd               ();
use Encode            ();
use File::Basename    ();
use File::Spec::Win32 ();
use File::Temp        ();
use Test::Mutation::Store::Key;
use Test::Mutation::Windows::Path;

my $base = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my %targets;
my @projects;
for my $site (qw(first second)) {
    my $root = "$base/$site";
    mkdir $root or die "create checkout: $!";
    push @projects, $root;
    $targets{$root}          = "D:/$site/repo";
    $targets{"$root/lib"}    = "D:/$site/repo/lib";
    $targets{"$root/alias"}  = "D:/$site/external";
    $targets{"$root/common"} = 'D:/shared';
}
local $^O = 'MSWin32';
no warnings 'redefine';
local *Test::Mutation::Windows::Path::_final_path = sub ($buffer) {    ## no critic (Variables::ProtectPrivateVars)
    my $request = Encode::decode( 'UTF-16LE', $buffer );
    $request =~ s/\0\z// or die 'the requested Windows path lacked a terminator';
    $request =~ tr{\\}{/};
    return unless exists $targets{$request};
    my $answer = $targets{$request} =~ tr{/}{\\}r;
    return Encode::encode( 'UTF-16LE', "\\\\?\\$answer" );
};
my $key = sub ( $root, $relative ) {
    return Test::Mutation::Store::Key::environment( { PERL5LIB => "$root/$relative" }, $root );
};
my ( $first_root, $other_root ) = @projects;
is $key->( $first_root, 'lib' ), $key->( $other_root, 'lib' ), 'ordinary project libraries can move with a checkout';
is $key->( $first_root, 'lib' ), '7db3e51c744ef23390d35f375428ecf0e9b99254bf401c9ed854356180e79e12',
  'an ordinary directory keeps the stored project-relative fingerprint';
isnt $key->( $first_root, 'alias' ), $key->( $other_root, 'alias' ),
  'a link into a different external directory changes the key';
is $key->( $first_root, 'common' ), $key->( $other_root, 'common' ),
  'the same external directory is shared by both checkouts';
is $key->( $first_root, 'missing/lib' ), $key->( $other_root, 'missing/lib' ),
  'the last existing ancestor identifies a missing local suffix';
isnt $key->( $first_root, 'alias/missing/lib' ), $key->( $other_root, 'alias/missing/lib' ),
  'a missing suffix below a link retains its external ancestor';
my $absent = $key->( $first_root, 'missing/lib' );
$targets{"$first_root/missing/lib"} = 'D:/first/repo/missing/lib';
is $key->( $first_root, 'missing/lib' ), $absent, 'a formerly absent project directory has the same key';

for my $root (@projects) {
    mkdir "$root/opaque" or die "create the inaccessible target: $!";
}
isnt $key->( $first_root, 'opaque' ), $key->( $other_root, 'opaque' ),
  'a directory without an available final name keeps its checkout identity';

{
    local $INC{'Win32.pm'} = __FILE__;
    no warnings 'once';
    local *Win32::GetACP = sub { return 932 };

    # The CP932 filename bytes also form a valid UTF-8 filename on the test filesystem.
    my $name = 'opaque-' . pack( 'H*', 'c2a5' );
    for my $root (@projects) {
        mkdir "$root/$name" or die "create native search directory: $!";
    }
    isnt $key->( $first_root, $name ), $key->( $other_root, $name ),
      'an existing CP932 search directory without a final path stays specific to its checkout';
}

{
    no warnings 'once';
    local *Cwd::getcwd = sub { return 'Q:/work' };
    my ( $dirname, $basename ) = ( File::Basename->can('dirname'), File::Basename->can('basename') );
    local *Test::Mutation::Store::Key::Config = { path_sep => q{;} };
    local *File::Spec::rel2abs                = sub ( $class, $path, $base = 'Q:/work' ) {
        return File::Spec::Win32->rel2abs( $path, File::Spec::Win32->rel2abs( $base, 'Q:/work' ) );
    };
    local *File::Spec::catdir       = sub ( $class, @parts ) { return File::Spec::Win32->catdir(@parts) };
    local *File::Basename::dirname  = sub ($path) { return $dirname->( $path  =~ tr{\\}{/}r ) };
    local *File::Basename::basename = sub ($path) { return $basename->( $path =~ tr{\\}{/}r ) };
    my $relative_root = 'unavailable-checkout';
    my $absolute_root = "Q:/work/$relative_root";
    $targets{"$absolute_root/tools"} = "$absolute_root/tools";
    my $unopened = Test::Mutation::Store::Key::environment( { PERLLIB => 'tools' }, $relative_root );
    $targets{$relative_root} = $absolute_root;
    is Test::Mutation::Store::Key::environment( { PERLLIB => 'tools' }, $relative_root ), $unopened,
      'a relative project root keeps its absolute location while its handle is unavailable';
    $targets{'Q:/project'}     = 'Q:/project';
    $targets{'Q:/project/lib'} = 'Q:/project/lib';
    my $library_key = sub ( $root, $library ) {
        return Test::Mutation::Store::Key::environment( { PERL5LIB => $library }, $root );
    };
    my $portable = $library_key->( 'Q:/project', 'Q:/project/lib' );
    is $library_key->( 'Q:\\project', 'Q:/project/lib' ), $portable,
      'a native separator in the project root identifies the same library';
    is $library_key->( 'Q:/project', 'Q:\\project/lib' ), $portable,
      'a native separator in the project prefix identifies the same library';
    my $absent_library = $library_key->( 'Q:/project', 'Q:/project/not/yet' );
    $targets{'Q:/project/not/yet'} = 'Q:/project/not/yet';
    is $library_key->( 'Q:/project', 'Q:/project/not/yet' ), $absent_library,
      'reconstructing missing directories with native separators preserves their key';

    local $INC{'Win32.pm'}        = __FILE__;
    local *Win32::GetACP          = sub { return 932 };
    local *Win32::GetANSIPathName = sub ($name) { return Encode::encode( 'cp932', $name ) };
    my $wide_root = 'Q:/' . chr(0x30bd);
    $targets{'Q:/project'}     = $wide_root;
    $targets{'Q:/project/lib'} = "$wide_root/lib";
    is $library_key->( 'Q:/project', 'Q:/project/lib' ), $portable,
      'a trail byte in the physical project name does not turn the local library into a different mapping';
    delete $targets{'Q:/project/not/yet'};
    is $library_key->( 'Q:/project', 'Q:/project/not/yet' ), $absent_library,
      'an uncreated suffix below a multibyte path has the same relative fingerprint';
    my $raw_root = Encode::encode( 'cp932', $wide_root );
    $targets{$wide_root} = $wide_root;
    $targets{"$wide_root/lib"} = "$wide_root/lib";
    is $library_key->( $raw_root, "$raw_root/lib" ), $portable,
      'the native spelling in the caller also retains the multibyte project component';
}
done_testing;
