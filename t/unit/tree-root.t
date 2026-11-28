use v5.36;
use Test2::V0;
use File::Temp ();
use File::Find ();
use Test::Mutation::Tree;

my $from = File::Temp::tempdir( CLEANUP => 1 );
my $to   = File::Temp::tempdir( CLEANUP => 1 );
mkdir "$from/kept"    or die "create the included directory: $!";
mkdir "$from/ignored" or die "create the excluded directory: $!";
my ( $count, %state );
ok lives {
    $count = Test::Mutation::Tree::copy(
        from  => $from,
        to    => $to,
        skip  => ['ignored'],
        link  => [],
        state => \%state
    );
}, 'the native source directory is accepted as the copy root';
is $count,               1,        'only one entry below the source is copied';
is [ sort keys %state ], ['kept'], 'copy state contains only the included child';
ok -d "$to/kept" && !-e "$to/ignored", 'the destination contains the selected directory';

subtest 'a Windows traversal keeps a backslash-valued trail byte in its starting directory' => sub {
    my $root = "Q:/\x83\x5c";
    local $^O = 'MSWin32';
    local $INC{'Win32.pm'} = __FILE__;
    no warnings qw(once redefine);
    local *Win32::GetACP    = sub { return 932 };
    local *File::Find::find = sub ( $options, $top ) {
        my $normalized = $top =~ tr{\\}{/}r;
        die 'the native directory spelling was rewritten by File::Find' if $normalized ne $root;
    };
    local *Test::Mutation::Tree::_is_directory = sub ($path) { return $path eq $root || $path eq "$root/pruned" };    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Tree::_names        = sub ($path) {                                                        ## no critic (Variables::ProtectPrivateVars)
        die 'a pruned entry was visited' unless $path eq $root;
        return qw(source.pm pruned);
    };
    local *Test::Mutation::Tree::_signature = sub ( $path, $recent ) { return $path };                                ## no critic (Variables::ProtectPrivateVars)
    is Test::Mutation::Tree::snapshot( root => $root, skip => ['pruned'] ), { 'source.pm' => "$root/source.pm" },
      'directory entries keep the native root and respect pruning';
};

done_testing;
