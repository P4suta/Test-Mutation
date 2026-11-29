use v5.36;
use Test2::V0;
use Cwd         ();
use Digest::SHA ();
use Encode      ();
use File::Temp  ();
use lib 't/e2e/lib', 't/lib';
use Capability;
use Fixture qw(write_file);
use Test::Mutation::Report::Publication;
use Test::Mutation::Store::Key;

subtest 'a CP932 directory and its linked report remain input paths' => sub {
    my $directory = "\x83\x5c";
    my $root      = 'Q:/project';
    my @kept_out  = map { "$directory/$_" } qw(.test-mutation-outputs mutation.html);
    local $^O = 'MSWin32';
    local $INC{'Win32.pm'} = __FILE__;
    no warnings qw(once redefine);
    local *Win32::GetACP                     = sub { return 932 };
    local *Test::Mutation::Tree::physical    = sub ($source) { return "$root/$directory/mutation.json" };
    local *Test::Mutation::Store::Key::_tree = sub ( $from, $skip, $reports, @rest ) {                      ## no critic (Variables::ProtectPrivateVars)
        if ($reports) {
            push $reports->{names}->@*, @kept_out, "$directory/mutation.json", $directory;
            Test::Mutation::Store::Key::_link_target( { physical_root => $from, parents => {} }, $reports, __FILE__ ); ## no critic (Subroutines::ProtectPrivateSubs)
        }
        return Test::Mutation::Store::Key::digest(@$skip);
    };
    is Test::Mutation::Store::Key::published_outputs( $root, [], [] ), \@kept_out,
      'the copy omits the unlinked publications using their original filesystem bytes';
    is Test::Mutation::Store::Key::project( $root, [], [] ),
      { outputs => \@kept_out, digest => Test::Mutation::Store::Key::digest(@kept_out) },
      'the measurement hashes the same visible inputs as the copy';
};

subtest 'a published report reached by a file link remains in a real project copy' => sub {
    my $probe    = File::Temp->newdir;
    my $can_link = eval { symlink Cwd::abs_path(__FILE__), "$probe/link" } ? 1 : 0;
    return unless Capability::has( 'file-symlinks', $can_link, 'the account cannot create a file symbolic link' );
    my $page = 65001;
    if ( $^O eq 'MSWin32' ) {
        require Win32;
        $page = Win32::GetACP();
    }
    my $label = chr(0x5831) . chr(0x544a);
    my $name  = Encode::encode( "cp$page", $label );
    $name = 'reports' if index( $name, '?' ) >= 0;
    my $root = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
    my $copy = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
    write_file( "$root/$name/mutation.json", 'published bytes' );
    Test::Mutation::Report::Publication::record( $root, "$root/$name",
        { 'mutation.json' => Digest::SHA::sha256_hex('published bytes') } );
    symlink "$name/mutation.json", "$root/input" or die "link input: $!";
    my $outputs = Test::Mutation::Store::Key::published_outputs( $root, [], [] );
    is $outputs, ["$name/.test-mutation-outputs"], 'the linked file and its parent directory remain visible';
    Test::Mutation::Tree::copy( from => $root, to => $copy, skip => $outputs, link => [] );
    ok -f "$copy/input", 'the copied link points to the published bytes';
};

done_testing;
