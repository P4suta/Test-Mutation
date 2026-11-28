use v5.36;
use Test2::V0;
use Cwd        ();
use Encode     ();
use Errno      ();
use File::Temp ();
use Symbol     ();
use XSLoader   ();

my $denied;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::rename = sub : prototype($$) ( $source, $target ) {
        return CORE::rename( $source, $target ) unless defined $denied && $target eq $denied;
        $! = Errno::EACCES();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
}

use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Source;
use Test::Mutation::Windows::Path;
use Test::Mutation::Workspace::Slot;

my $slot = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $path = write_file( "$slot/input.pm", "original\n" );
$denied = $path;
my ( @native, $error );
{
    local $^O = 'MSWin32';
    no warnings qw(once redefine);
    local *Test::Mutation::Tree::physical                     = sub ($name) { return Cwd::abs_path($name) };
    local *Test::Mutation::Workspace::Slot::_replace_readonly = sub (@wide) {                                  ## no critic (Variables::ProtectPrivateVars)
        push @native, [ map { Encode::decode( 'UTF-16LE', $_ ) } @wide ];
        return $error;
    };
    my $install = sub { Test::Mutation::Workspace::Slot::install( $slot, 'input.pm', 'changed', {} ) };
    like dies { $install->() }, qr/cannot rename/, 'a failed ordinary rename reports the target';
    is \@native, [], 'a writable target uses ordinary rename permissions';
    chmod oct '444', $path or die "protect the target: $!";
    $error = 50;
    like dies { $install->() }, qr/cannot rename .*Windows error 50/,
      'an unsupported native operation preserves its error';
    is $native[0][1], "$path\0", 'the destination is the complete terminated wide filename';
    like $native[0][0], qr{[.]mutation-[^/\\]+\0\z}, 'the prepared sibling is the native rename source';
    is Test::Mutation::Source::read_bytes($path), "original\n", 'the failed request preserves the original bytes';
    ok !( ( stat $path )[2] & oct '200' ), 'the failed request leaves the original read-only';
    $error = 0;
    is $install->(),   ['input.pm'], 'a successful native rename completes placement';
    is scalar @native, 2,            'each request attempts exactly one native rename';
    {
        my @loaded;
        local *Test::Mutation::Workspace::Slot::_replace_readonly = Symbol::gensym();    ## no critic (Variables::ProtectPrivateVars)
        local *XSLoader::load = sub (@args) { @loaded = @args; die "native placement unavailable\n" };
        like dies { $install->() }, qr/\Anative placement unavailable/,
          'the first read-only replacement loads the extension';
        is \@loaded, [ 'Test::Mutation', $Test::Mutation::Workspace::Slot::VERSION ],
          'the placement extension matches the driver version';
    }
}
done_testing;
