use v5.36;
use Test2::V0;
use B           ();
use Errno       ();
use File::Temp  ();
use POSIX       ();
use Time::HiRes ();
use lib 't/lib';
use Capability;

# A process that cannot start and a handle that cannot close are rare, so two overrides provoke them.
# The close override closes the handle and then reports a failure to the subroutine that the pattern names.
our ( $fork_fails, $close_fails_in );    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::fork = sub {
        return CORE::fork() if !$fork_fails || ( caller 0 )[0] ne 'Test::Mutation::Pool::Posix';
        return CORE::fork() if ( caller 1 )[3] ne $fork_fails;
        $! = 35;    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    };
    *CORE::GLOBAL::close = sub : prototype(;*) (@handle) {
        my $closed = @handle ? CORE::close( $handle[0] ) : CORE::close();
        my $level  = 1;
        $level++ while ( ( caller $level )[3] || q{} ) eq '(eval)';
        my $caller = ( caller $level )[3]          || 'main';
        return $closed if !defined $close_fails_in || $caller !~ $close_fails_in;
        $! = 5;     ## no critic (Variables::RequireLocalizedPunctuationVars)
        return !1;
    };
}

use Test::Mutation::Pool;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX supervisor uses fork and local sockets' );

my $dir = File::Temp::tempdir( CLEANUP => 1 );

# A broken pool may leave a test script behind, so each script ends on its own after a while.
my $OWN_END = "alarm 90;\n";

# A pool reports a startup failure before the test starts.
# A pool that missed one would wait for a test that never starts, so a short time limit ends the wait.
my $STARTUP_LIMIT = 0.2;

sub script ( $name, $code ) {
    my $path = "$dir/$name";
    open my $handle, '>', $path or die "open $path: $!";
    print {$handle} ( $name =~ /[.]t\z/ ? $OWN_END : q{} ), $code or die "print $path: $!";
    close $handle or die "close $path: $!";
    return $path;
}

sub pool_error (%task) {
    my @queue = ( { env => {}, cwd => $dir, timeout => 20, output_limit => 10_000_000, stop_on_failure => 0, %task } );
    return dies {
        Test::Mutation::Pool::run( jobs => 1, next => sub { shift @queue }, done => sub { return } )
    };
}

subtest 'a process that cannot start stops the pool' => sub {
    my $path = script( 'unreached.t', 'exit 3;' );
    for my $place (qw(start _supervise)) {
        local $fork_fails = "Test::Mutation::Pool::Posix::$place";
        like pool_error( command => [ $^X, $path ], timeout => $STARTUP_LIMIT ), qr/\Acannot start a process: \S/,
          "a failed fork in $place names the reason";
    }
};

subtest 'a startup that times out before START is retried, and its command runs once' => sub {
    my $runs = "$dir/retried-runs";
    my $held = "$dir/retried-held";
    my $path = script( 'retried.t',
        qq{open my \$run, '>>', ${\ B::perlstring($runs) } or die;\nprint {\$run} "ran\\n";\nclose \$run;\n} );
    my $driver = $$;
    my $setsid = POSIX->can('setsid');
    my $start  = Test::Mutation::Pool::Posix->can('start');
    my ( $starts, @results ) = (0);
    my @queue = (
        {
            command         => [ $^X, $path ],
            env             => {},
            cwd             => $dir,
            timeout         => 20,
            output_limit    => 1_000,
            stop_on_failure => 0
        }
    );
    no warnings 'redefine';

    # The first session holds READY past the startup deadline of its custodian, and a later session readies at once.
    local *POSIX::setsid = sub {
        return $setsid->() if $$ == $driver || -e $held;
        open my $mark, '>', $held or POSIX::_exit(125);
        close $mark or POSIX::_exit(125);
        Time::HiRes::sleep(5);
        return $setsid->();
    };
    local *Test::Mutation::Pool::Posix::start = sub (@args) { $starts++; return $start->(@args) };
    my $error = dies {
        Test::Mutation::Pool::run(
            jobs => 1,
            next => sub { shift @queue },
            done => sub ( $task, $result ) { push @results, $result; return }
        );
    };

    is $error,    undef, 'the timed-out startup does not end the pool';
    is $starts,   2,     'the pool starts a new supervisor after the timeout';
    is \@results, [ hash { field exit => 0; field signal => 0; etc } ], 'the retried test reports its own exit';
    open my $count, '<', $runs or die "read the runs: $!";
    my @run = readline $count;
    close $count or die "close the runs: $!";
    is scalar @run, 1, 'the command ran exactly once';
};

subtest 'a pipe that does not close stops the pool' => sub {
    my %place = (
        'the end of a test'                  => qr/::Pool::_close_streams\z/,
        'the transfer to a POSIX supervisor' => qr/::Pool::Posix::_partition_driver\z/,
    );
    for my $name ( sort keys %place ) {
        my $path  = script( "close-failure.t", qq{print "1..1\\nok 1\\n";\n} );
        my $error = do {
            local $close_fails_in = $place{$name};
            pool_error( command => [ $^X, $path ] );
        };
        is [ $error->kind, $error->id ], [ 'environment', 'pipe-unclosable' ], "a failure in $name is typed";
        like $error->message, qr/\Acannot close a pipe: \S/, "and a failure in $name names the reason";
    }
};

subtest 'a supervisor stream close failure cannot release the command' => sub {
    my $marker = "$dir/unexpected-command";
    my $path   = script( 'unreleased.t',
        "open my \$ran, '>', ${\ B::perlstring($marker) } or die \"mark command: \$!\"; close \$ran;\n" );
    my $error = do {
        local $close_fails_in = qr/::Pool::Posix::_partition_supervisor\z/;
        pool_error( command => [ $^X, $path ], timeout => $STARTUP_LIMIT );
    };

    is $error, object { call id => 'process-unstartable' }, 'the failed supervisor partition reaches the driver';
    ok !-e $marker, 'the command remains blocked when the supervisor cannot release its streams';
};

subtest 'a supervisor error ends the child and cannot return to the driver' => sub {
    my $path   = script( 'supervisor-error.t', 'select undef, undef, undef, 0.02 while -e $0;' );
    my $driver = $$;
    my $read   = Test::Mutation::Pool::Posix->can('_receive');
    my %reads;
    my $error = do {
        no warnings qw(once redefine);
        ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Pool::Posix::_receive = sub (@args) {
            return $read->(@args)          if $$ != $driver && !$reads{$$}++;
            die "failed controller read\n" if $$ != $driver;
            return $read->(@args);
        };
        ## use critic
        pool_error( command => [ $^X, $path ], timeout => 0.2 );
    };
    if ( $$ != $driver ) {
        script( 'returned', 'the supervisor returned to the driver' );
        POSIX::_exit(1);
    }
    unlink $path or die "release test: $!";
    ok !-e "$dir/returned", 'the supervisor did not return to the copied driver';
    my $reason = do { local $! = Errno::EIO(); "$!" };
    like $error, qr/\Acannot wait for a process: \Q$reason\E/, 'the supervisor relayed a typed failure';
};

done_testing;
