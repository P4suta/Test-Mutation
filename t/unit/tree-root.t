use v5.36;
use Test2::V0;
use File::Temp ();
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

done_testing;
