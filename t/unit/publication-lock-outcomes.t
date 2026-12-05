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

subtest 'a blocking request returns one capability or raises one typed failure' => sub {
    my $blocking = Test::Mutation::Report::Publication->can('blocking_directory_lock');
    ok $blocking, 'the publication boundary owns blocking outcome interpretation' or return;

    my $lock = $blocking->( $directory, LOCK_SH, $directory );
    isa_ok $lock, ['Test::Mutation::Report::Publication::Lock'], 'an acquired outcome returns its capability';
    Test::Mutation::Report::Publication::release_lock( $lock, $directory );

    is dies { $blocking->( "$directory/missing", LOCK_EX, 'shown' ) },
      object { call id => 'directory-unopenable'; call message => match qr/shown/ },
      'a failed outcome raises its typed acquisition error';

    no warnings 'redefine';
    local *Test::Mutation::Report::Publication::directory_lock = sub (@) { return { outcome => 'Busy' } };
    is dies { $blocking->( $directory, LOCK_SH, 'shown' ) },
      object { call id => 'report-lock-busy'; call message => match qr/shown/ },
      'a busy outcome from a blocking request raises an invariant error';
};

done_testing;
