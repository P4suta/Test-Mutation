use v5.36;
use Test2::V0;
use File::Temp ();
use Fcntl      qw(LOCK_EX);
use Test::Mutation::Report::Publication;

my $directory = File::Temp::tempdir( CLEANUP => 1 );

sub staged () {
    my $file = File::Temp->new( DIR => $directory, TEMPLATE => '.publication-stage-XXXXXXXXXX' );
    print {$file} "replacement\n" or die "write staged report: $!";
    return [ { path => "$directory/mutation.json", name => 'mutation.json', file => $file } ];
}

subtest 'a forged lock object cannot authorize publication' => sub {
    my $token  = 0;
    my $forged = bless \$token, 'Test::Mutation::Report::Publication::Lock';
    my $outcome;
    ok lives { $outcome = Test::Mutation::Report::Publication::publish( $forged, staged() ) },
      'the publisher classifies forged evidence';
    is $outcome && $outcome->{outcome}, 'Unchanged', 'forged evidence changes no public path';
    like $outcome && $outcome->{primary}, qr/report lock was not issued/, 'the refusal identifies invalid evidence';
    ok !-e "$directory/mutation.json", 'the forged capability installs no report';
};

subtest 'a capability cannot outlive its underlying handle' => sub {
    my $handle   = File::Temp->new( DIR => $directory );
    my @identity = stat $directory;
    no warnings 'redefine';
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Report::Publication::_directory_handle =
      sub (@) { return { handle => $handle, identity => join( q{:}, @identity[ 0, 1 ] ) } };    ## no critic (Subroutines::ProtectPrivateSubs)
    ## use critic
    my $acquired = Test::Mutation::Report::Publication::directory_lock( $directory, LOCK_EX, $directory );
    close $handle or die "close injected handle: $!";
    my $outcome = Test::Mutation::Report::Publication::publish( $acquired->{lock}, staged() );
    is $outcome->{outcome}, 'Unchanged', 'lost kernel ownership changes no public path';
    like $outcome->{primary}, qr/report lock is no longer held/, 'the refusal identifies the lost handle';
    ok !-e "$directory/mutation.json", 'the expired capability installs no report';
};

done_testing;
