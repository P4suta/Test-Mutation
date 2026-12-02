use v5.36;
use Test2::V0;
use Cwd         ();
use File::Temp  ();
use Time::HiRes ();
use lib 't/lib';
use BoundedWorkerProtocol qw(await_worker_start run_bounded_workers);
use Capability;

if ( @ARGV && $ARGV[0] eq 'worker' ) {
    my ( undef, $mode, $delay ) = @ARGV;
    Time::HiRes::sleep($delay) if $delay;
    if ( $mode eq 'record' ) {
        open my $marker, '>:raw', $ARGV[3] or die "create worker marker: $!";
        print {$marker} $$ or die "write worker marker: $!";
        close $marker      or die "close worker marker: $!";
    }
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

subtest 'a failed ready-state inspection still reaps its worker' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the process liveness probe requires POSIX' ) or return;
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    my $marker    = "$directory/worker.pid";
    my $pending   = worker('record');
    push @{ $pending->{command} }, $marker;
    like dies {
        run_bounded_workers(
            workers        => [$pending],
            cwd            => $cwd,
            output_limit   => 32,
            timeout        => 1,
            before_release => sub { die "ready-state inspection failed\n" },
        );
    }, qr/ready-state inspection failed/, 'the caller retains the primary inspection failure';
    open my $recorded, '<:raw', $marker or die "read worker marker: $!";
    my $pid = readline $recorded;
    close $recorded or die "close worker marker: $!";
    ok !CORE::kill( 0, $pid ), 'the failed inspection leaves no live worker';
};

done_testing;
