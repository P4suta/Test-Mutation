use v5.36;
use utf8;
use Test2::V0;
use Encode     ();
use File::Temp ();
use Symbol     ();
use XSLoader   ();
use Test::Mutation::Tree;
use Test::Mutation::Windows::Path;

my $adapter = 'Test::Mutation::Windows::Path';
my $create  = $adapter->can('make_private');
ok $create, 'the Windows adapter can create a private directory' or bail_out('missing private directory creation');
isa_ok dies { $create->('parent') }, ['Error::TypeTiny'], 'both the parent and the new path are required';
subtest 'temporary directory selection skips a writable ordinary file' => sub {
    my $directory = File::Temp->newdir;
    my $ordinary  = File::Temp->new( DIR => "$directory" );
    local @ENV{qw(TMPDIR TEMP TMP)} = ( $ordinary->filename, "$directory", "$directory" );
    local $^O = 'MSWin32';
    isa_ok dies { Test::Mutation::Tree::configured_temporary_root('extra') }, ['Error::TypeTiny'],
      'temporary directory selection takes no path argument';
    is Test::Mutation::Tree::configured_temporary_root(), Test::Mutation::Tree::absolute("$directory"),
      'the first writable directory in the environment supplies the temporary root';
};
{
    my @loaded;
    no warnings qw(once redefine);
    local *Test::Mutation::Windows::Path::_make_private_directory = Symbol::gensym();    ## no critic (Variables::ProtectPrivateVars)
    local *XSLoader::load = sub (@args) { @loaded = @args; die "cannot load the Windows extension\n" };
    like dies { $create->( 'parent', 'parent/child' ) }, qr/\Acannot load the Windows extension/,
      'the first creation loads the native extension';
    is \@loaded, [ 'Test::Mutation', $Test::Mutation::Windows::Path::VERSION ], 'the installed driver selects its ABI';
}
{
    my @calls;
    no warnings qw(once redefine);
    local *Test::Mutation::Windows::Path::_make_private_directory = sub ( $parent, $path ) {    ## no critic (Variables::ProtectPrivateVars)
        push @calls, [ $parent, $path ];
        return @calls == 2;
    };
    local $^O = 'MSWin32';
    my $parent = 'C:/測定';
    my $path   = Test::Mutation::Tree::temporary( $parent, '領域-' );
    like $path, qr{\A\Q$parent\E/領域-[[:alnum:]]{6}\z}, 'the accepted name uses its requested parent and prefix';
    is scalar @calls, 2, 'a name that the native creator rejects is retried';
    my $wide_parent = Encode::encode( 'UTF-16LE', "$parent\0" );
    is [ map { $_->[0] } @calls ], [ ($wide_parent) x 2 ],    'both queries inspect the volume that holds the parent';
    is $calls[1][1], Encode::encode( 'UTF-16LE', "$path\0" ), 'the accepted directory name reaches the wide API';
}
done_testing;
