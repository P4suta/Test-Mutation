use v5.36;
use Test2::V0;
use Cwd        ();
use Encode     ();
use File::Temp ();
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
done_testing;
