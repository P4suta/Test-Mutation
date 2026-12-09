use v5.36;
use utf8;
use Test2::V0;
use lib 't/lib';
use Capability;
use Cwd        ();
use Encode     ();
use File::Spec ();
use File::Temp ();
use Symbol     ();
use XSLoader   ();
use Test::Mutation::Tree;
use Test::Mutation::Windows::Path;

my $adapter = 'Test::Mutation::Windows::Path';
my $resolve = $adapter->can('resolved');
ok $resolve, 'the driver can resolve a native search directory' or bail_out('missing path resolution');
for my $name (qw(characters forward_slashes native wide resolved)) {
    my $convert = $adapter->can($name);
    isa_ok dies { $convert->( 'path', 'extra' ) }, ['Error::TypeTiny'],
      "$name rejects extra arguments at the driver boundary";
}
{
    my @loaded;
    no warnings qw(once redefine);
    local *Test::Mutation::Windows::Path::_final_path = Symbol::gensym();    ## no critic (Variables::ProtectPrivateVars)
    local *XSLoader::load = sub (@args) { @loaded = @args; die "cannot load the Windows extension\n" };
    like dies { $resolve->('path') }, qr/\Acannot load the Windows extension/, 'the first lookup loads the native code';
    is \@loaded, [ 'Test::Mutation', $Test::Mutation::Windows::Path::VERSION ],
      'the shared extension must match the installed driver version';
}
{
    my ( $requested, $answer );
    no warnings qw(once redefine);
    local *Test::Mutation::Windows::Path::_final_path = sub ($wide) { $requested = $wide; return $answer };    ## no critic (Variables::ProtectPrivateVars)
    for my $pair ( [ "\\\\?\\C:\\測定\\module", "C:/測定/module" ],
        [ "\\\\?\\UNC\\server\\share\\dir", '//server/share/dir' ] )
    {
        $answer = Encode::encode( 'UTF-16LE', $pair->[0] );
        is $resolve->('local/link'), $pair->[1], 'the resolved target has portable separators and its original volume';
        is $requested, Encode::encode( 'UTF-16LE', "local/link\0" ), 'the input is a terminated Windows path';
    }
    $answer = undef;
    is $resolve->('missing'), undef, 'an unavailable path has no verified target';
}
subtest 'physical paths can be joined to Perl filesystem names' => sub {
    my ( $wide, $bytes, $requested );
    local $^O = 'MSWin32';
    local $INC{'Win32.pm'} = __FILE__;
    no warnings qw(once redefine);
    local *Test::Mutation::Windows::Path::_final_path = sub ($) { return $wide };                            ## no critic (Variables::ProtectPrivateVars)
    local *Win32::GetANSIPathName                     = sub ($path) { $requested = $path; return $bytes };
    for my $case ( [ 932, '測定' ], [ 1252, 'café' ], [ 65001, '測定' ], [ 65001, 'plain' ] ) {
        my ( $page, $name ) = @$case;
        my $target = "C:/$name";
        $wide  = Encode::encode( 'UTF-16LE', $target );
        $bytes = Encode::encode( "cp$page",  $target );
        my $physical = Test::Mutation::Tree::physical('alias');
        is $physical, $bytes, "code page $page selects the file using its native name";
        my $relative = substr "$physical/lib/Arithmetic.pm", 1 + length $physical;
        is "$bytes/$relative", "$bytes/lib/Arithmetic.pm", 'a relative source joins the original command line bytes';
        ok !utf8::is_utf8($physical), 'the filesystem path contains bytes even when the name is ASCII';
    }
    $wide  = Encode::encode( 'UTF-16LE', "C:/測定" );
    $bytes = 'C:/SHORT~1';
    is Test::Mutation::Tree::physical('alias'), $bytes,  'a native short name can identify an unrepresentable target';
    is $requested,                              'C:/測定', 'the native conversion receives the complete Unicode name';
    $bytes = 'C:/??';
    is Test::Mutation::Tree::physical('alias'), undef, 'a replacement character cannot identify the physical target';
};
if ( $^O eq 'MSWin32' ) {
    my $base = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
    mkdir "$base/directory" or die "create the target directory: $!";
    my $file   = File::Temp->new( DIR => "$base/directory" );
    my $target = $resolve->("$base/directory");
    like $target, qr{/directory\z}, 'the native handle locates the directory';
    ok defined $resolve->( $file->filename ), 'the native handle locates regular files';
    is $resolve->("$base/absent"), undef, 'missing paths cannot contribute an invented target';
    subtest 'directory symbolic links identify the same native target' => sub {
        return
          unless Capability::has(
            'directory-symlinks',
            symlink( "$base/directory", "$base/alias" ),
            'this account cannot create directory symbolic links'
          );
        is $resolve->("$base/alias"), $target, 'a directory link identifies its final directory';
        my ( undef, undef, $name ) = File::Spec->splitpath( $file->filename );
        is $resolve->("$base/alias/$name"), $resolve->( $file->filename ), 'a link in a parent path resolves too';
    };
}
done_testing;
