package Receipts;
use v5.36;
use Fcntl qw(LOCK_EX);
use Test::Mutation::Report::Publication;
use Test::Mutation::Try;

# A receipt of earlier reports, which the command stages and publishes under the exclusive lock of their directory.
# The answer is the outcome of the publication, or nothing when the directory takes no receipt.
sub attempt ( $root, $directory, $digests ) {
    my $lock   = Test::Mutation::Report::Publication::blocking_directory_lock( $directory, LOCK_EX, $directory );
    my $result = Test::Mutation::Try::attempt(
        sub {
            my $receipt = Test::Mutation::Report::Publication::stage_receipt( $root, $directory, $digests );
            return [ $receipt ? Test::Mutation::Report::Publication::publish( $lock, [$receipt] ) : () ];
        }
    );
    Test::Mutation::Report::Publication::release_lock( $lock, $directory );
    die $result->{error} if exists $result->{error};    ## no critic (ErrorHandling::RequireCarping)
    return $result->{value}[0];
}

# A receipt that a test needs as its setup, so a publication that commits nothing stops the test.
sub record ( $root, $directory, $digests ) {
    my $outcome = attempt( $root, $directory, $digests );
    die "the receipt in $directory was not published: $outcome->{outcome}\n"
      if $outcome && $outcome->{outcome} ne 'Committed';
    return $outcome;
}

1;
