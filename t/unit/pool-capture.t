use v5.36;
use Test2::V0;
use Cwd         (qw(getcwd));
use Digest::SHA (qw(sha256_hex));
use Test::Mutation::Pool;

subtest 'a raw command captures both complete streams and its exit code' => sub {
    my $program = <<'PROGRAM';
        binmode STDOUT;
        binmode STDERR;
        print STDOUT "a\0b" x 100_000;
        print STDERR "c\0d" x 100_000;
        print STDOUT "end\0";
        exit 23;
PROGRAM
    my $result = Test::Mutation::Pool::capture( [ $^X, '-e', $program ], getcwd() );
    is [ $result->{exit}, $result->{signal} ], [ 23, 0 ],                             'the command owns its exit code';
    is sha256_hex( $result->{output} ), sha256_hex( ( "a\0b" x 100_000 ) . "end\0" ), 'the full binary output survives';
    is sha256_hex( $result->{errors} ), sha256_hex( "c\0d" x 100_000 ), 'the diagnostic stream stays separate';
};

done_testing;
