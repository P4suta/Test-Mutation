use v5.36;
use Test2::V0;
use Cwd         (qw(getcwd));
use Digest::SHA (qw(sha256_hex));
use Time::HiRes ();
use Test::Mutation::Pool;
use lib 't/lib';
use Wrapped;

# A wrapper of the pool sees each task of a capture and may replace its bounds, so a test reaches them in moments.
sub captured ( $program, %bounds ) {
    my $pool = Wrapped::inner( \*Test::Mutation::Pool::run );
    my @tasks;
    no warnings 'redefine';
    local *Test::Mutation::Pool::run = sub (%options) {
        my $next = $options{next};
        $options{next} = sub {
            my $task = $next->() or return;
            push @tasks, {%$task};
            return       { %$task, %bounds };
        };
        return $pool->(%options);
    };
    my $result = Test::Mutation::Pool::capture( [ $^X, '-e', $program ], getcwd() );
    return ( $result, @tasks );
}

subtest 'a raw command captures both complete streams and its exit code' => sub {
    my $program = <<'PROGRAM';
        binmode STDOUT;
        binmode STDERR;
        print STDOUT "a\0b" x 100_000;
        print STDERR "c\0d" x 100_000;
        print STDOUT "end\0";
        exit 23;
PROGRAM
    my ($result) = captured($program);
    is [ $result->{exit}, $result->{signal} ], [ 23, 0 ],                             'the command owns its exit code';
    is sha256_hex( $result->{output} ), sha256_hex( ( "a\0b" x 100_000 ) . "end\0" ), 'the full binary output survives';
    is sha256_hex( $result->{errors} ), sha256_hex( "c\0d" x 100_000 ), 'the diagnostic stream stays separate';
    is [ $result->{timed_out}, $result->{overflowed} ], [ 0, 0 ],       'a command within its bounds reaches neither';
};

subtest 'a capture runs with a deadline and a byte bound' => sub {
    my ( undef, @tasks ) = captured('1');
    is [ map { [ @$_{qw(capture timeout output_limit)} ] } @tasks ], [ [ 1, 600, 268_435_456 ] ],
      'the task of the capture carries ten minutes and 256 MiB';
};

subtest 'a capture ends a child that outlives its deadline' => sub {
    my $started = Time::HiRes::time();
    my ($result) = captured( 'sleep 30', timeout => 0.5 );
    is $result, hash { field timed_out => 1; field overflowed => 0; etc }, 'the result reports the timeout';
    ok Time::HiRes::time() - $started < 10, 'without waiting for the child';
};

subtest 'a capture ends a child that writes past its bound' => sub {
    my $started = Time::HiRes::time();
    my ($result) =
      captured( '$| = 1; print "x" x 100_000; print STDERR "y" x 100_000; sleep 30', output_limit => 1000 );
    is $result, hash { field overflowed => 1; field timed_out => 0; etc }, 'the result reports the overflow';
    ok length( $result->{output} . $result->{errors} ) <= 1000, 'the two streams keep no byte past the bound';
    ok Time::HiRes::time() - $started < 10,                     'without waiting for the child';
};

subtest 'a capture keeps every byte up to its bound and none past it' => sub {
    my $kept =
      sub ($result) { return [ @$result{qw(overflowed timed_out)}, length( $result->{output} . $result->{errors} ) ] };
    my ($exact) = captured( '$| = 1; print "x" x 600; print STDERR "y" x 400; sleep 1', output_limit => 1000 );
    is $kept->($exact), [ 0, 0, 1000 ], 'a command that writes exactly the bound and lives on keeps every byte';
    my ($over) = captured( '$| = 1; print "x" x 600; print STDERR "y" x 401; sleep 30', output_limit => 1000 );
    is $kept->($over), [ 1, 0, 1000 ], 'a command that writes one byte past the bound keeps the bound';
    my ($spent) = captured( 'print "x" x 600; print STDERR "y" x 401', output_limit => 1000 );
    is $kept->($spent), [ 1, 0, 1000 ], 'a command that writes past the bound and ends at once reports the overflow';
};

done_testing;
