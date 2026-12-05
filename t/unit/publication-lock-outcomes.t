use v5.36;
use Test2::V0;
use Fcntl      qw(LOCK_EX LOCK_NB LOCK_SH);
use File::Temp ();
use Test::Mutation::Report::Publication;

my $directory = File::Temp::tempdir( CLEANUP => 1 );

sub outcome ($attempt) {
    return ref $attempt eq 'HASH' ? $attempt->{outcome} : 'Untyped';
}

sub capability ($attempt) {
    return ref $attempt eq 'HASH' ? $attempt->{lock} : $attempt;
}

my $reader = Test::Mutation::Report::Publication::directory_lock( $directory, LOCK_SH, $directory );
is outcome($reader), 'Acquired', 'a held lock has an acquired outcome';
isa_ok capability($reader), ['Test::Mutation::Report::Publication::Lock'], 'the acquired outcome owns a capability';

my $busy = Test::Mutation::Report::Publication::directory_lock( $directory, LOCK_EX | LOCK_NB, $directory );
is outcome($busy),         'Busy',      'a nonblocking conflict has a busy outcome';
is [ sort keys %{$busy} ], ['outcome'], 'a busy outcome owns no handle or error';

Test::Mutation::Report::Publication::release_lock( capability($reader), $directory );

my ( $failed, $escaped );
eval {
    $failed = Test::Mutation::Report::Publication::directory_lock( "$directory/missing", LOCK_EX, 'shown' );
    1;
} or $escaped = $@;
is $escaped,         undef,    'an expected acquisition failure remains a value';
is outcome($failed), 'Failed', 'an unavailable directory has a failed outcome';
is $failed->{error}, object { call id => 'directory-unopenable'; call message => match qr/shown/ },
  'the failed outcome retains the typed error';
is [ sort keys %{$failed} ], [qw(error outcome)], 'a failed outcome owns no handle';

done_testing;
