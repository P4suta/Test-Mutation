use v5.36;
use Test2::V0;
use Cwd         ();
use Errno       ();
use File::Temp  ();
use POSIX       ();
use Time::HiRes ();

our ( $controller_fork_calls, $fail_controller_fork, $started_controller );    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::fork = sub {
        my $controller_fork = ( caller 0 )[0] eq 'BoundedWorkerProtocol'
          && ( ( caller 1 )[3] || q{} ) eq 'BoundedWorkerProtocol::_fork_controllers';
        if ( $controller_fork && $fail_controller_fork && ++$controller_fork_calls == 2 ) {
            $! = Errno::EAGAIN();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        }
        my $pid = CORE::fork();
        $started_controller = $pid if $controller_fork && defined $pid && $pid > 0;
        return $pid;
    };
}

use lib 't/lib';
use BoundedWorkerProtocol qw(await_worker_start bounded_workers_available run_bounded_workers);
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

subtest 'bounded worker availability follows the platform process backend' => sub {
    ok bounded_workers_available( 'darwin', 0 ), 'POSIX workers use process controllers without interpreter threads';
    ok bounded_workers_available( 'MSWin32', 1 ),
      'Windows workers use interpreter threads when the build provides them';
    ok !bounded_workers_available( 'MSWin32', 0 ),
      'Windows builds without interpreter threads expose no worker backend';
};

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

subtest 'controller and worker accept the same fractional timeout' => sub {
    my $results = run_bounded_workers(
        workers      => [ worker('echo') ],
        cwd          => $cwd,
        output_limit => 1_024,
        timeout      => 1.5,
    );
    is $results->[0]{stdout}, "echo\n", 'a timeout above one second crosses the worker protocol';
    is $results->[0]{exit},   0,        'the worker starts and completes under the fractional deadline';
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

subtest 'a later controller fork failure reaps every started controller' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the controller fixture requires POSIX fork' ) or return;
    local $controller_fork_calls = 0;
    local $fail_controller_fork  = 1;
    local $started_controller    = undef;
    local $SIG{ALRM}             = sub { die "partial controller cleanup stalled\n" };
    my $started = Time::HiRes::time();
    alarm 5;
    my $error = dies {
        run_bounded_workers(
            workers      => [ worker('echo'), worker('echo') ],
            cwd          => $cwd,
            output_limit => 32,
            timeout      => 0.2,
        );
    };
    alarm 0;
    my $elapsed = Time::HiRes::time() - $started;

    like $error, qr/\Afork bounded worker controller: \S/, 'the failed fork remains the primary error';
    cmp_ok $elapsed, '<', 2, 'partial startup cleanup has a finite wall-clock bound';
    ok defined $started_controller,           'the fixture started one controller before the injected failure';
    ok !CORE::kill( 0, $started_controller ), 'partial startup cleanup stops the earlier controller';
    my $waited = waitpid $started_controller, POSIX::WNOHANG();
    is $waited, -1, 'partial startup cleanup already reaped the earlier controller';
    waitpid $started_controller, 0 if !$waited;
};

done_testing;
