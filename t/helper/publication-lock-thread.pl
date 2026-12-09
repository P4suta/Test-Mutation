use v5.36;
use Fcntl        qw(LOCK_EX LOCK_NB);
use POSIX        ();
use Scalar::Util ();
use threads;
use Test::Mutation::Report::Publication;

my ( $directory, $state ) = @ARGV;
my $attempt = Test::Mutation::Report::Publication::directory_lock( $directory, LOCK_EX | LOCK_NB, $directory );
die $attempt->{error} if $attempt->{outcome} eq 'Failed';
die "no writer"       if $attempt->{outcome} eq 'Busy';
my $writer = $attempt->{lock};
Test::Mutation::Report::Publication::release_lock( $writer, $directory ) if $state eq 'released';
my $copy = threads->create( sub { return Scalar::Util::blessed($writer) } )->join;
POSIX::_exit( defined $copy ? 1 : 0 );
