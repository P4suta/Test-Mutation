use v5.36;
use Test2::V0;
use Cwd         ();
use Time::HiRes ();
use lib 't/lib';
use BoundedWorkerProtocol qw(await_worker_start run_bounded_workers);

if ( @ARGV && $ARGV[0] eq 'worker' ) {
    my ( undef, $mode, $delay ) = @ARGV;
    Time::HiRes::sleep($delay) if $delay;
    my $input = await_worker_start();
    if ( $mode eq 'echo' ) {
        print "$input\n" or die "write worker reply: $!";
    }
    elsif ( $mode eq 'overflow' ) {
        print 'x' x 4_096 or die "write overflowing reply: $!";
    }
    elsif ( $mode eq 'hang' ) {
        Time::HiRes::sleep(30);
    }
    exit 0;
}

my $cwd = Cwd::getcwd();

sub worker ( $mode, $delay = 0 ) {
    return {
        command     => [ $^X, '-It/lib', __FILE__, 'worker', $mode, $delay ],
        input       => $mode,
        environment => {%ENV},
    };
}

subtest 'every worker reaches one gate before any worker starts' => sub {
    my $before_release = 0;
    my $results        = run_bounded_workers(
        workers        => [ worker('echo'), worker( 'echo', 0.2 ) ],
        cwd            => $cwd,
        output_limit   => 1_024,
        timeout        => 3,
        before_release => sub { $before_release++ },
    );
    is $before_release, 1, 'the caller observes the state held by every ready worker before release';
    is [ map { $_->{stdout} } @$results ], [ "echo\n", "echo\n" ],
      'both independently captured workers receive their input after the shared gate opens';
    is [ map { $_->{exit} } @$results ], [ 0, 0 ], 'both workers finish successfully';
};

subtest 'one byte budget bounds output without a record terminator' => sub {
    my $results = run_bounded_workers(
        workers      => [ worker('overflow') ],
        cwd          => $cwd,
        output_limit => 32,
        timeout      => 3,
    );
    is $results->[0]{overflowed}, 1, 'discarded output reports the exceeded byte budget';
    cmp_ok length( $results->[0]{stdout} ), '<=', 32, 'retained output stays within the configured byte budget';
};

subtest 'one deadline stops a worker that never finishes' => sub {
    my $started = Time::HiRes::time();
    my $results = run_bounded_workers(
        workers      => [ worker('hang') ],
        cwd          => $cwd,
        output_limit => 32,
        timeout      => 1,
    );
    ok $results->[0]{timed_out}, 'the unfinished worker reports its deadline';
    cmp_ok Time::HiRes::time() - $started, '<', 5, 'timeout cleanup has a finite wall-clock bound';
    is $results->[0]{cleanup_errors}, [], 'owned cleanup completes without a secondary failure';
};

done_testing;
