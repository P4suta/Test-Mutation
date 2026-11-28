use v5.36;
use Test2::V0;
use English    qw(-no_match_vars);
use Fcntl      qw(:flock);
use File::Temp ();
use POSIX      ();
use lib 't/lib';
use Capability;
use ManualClock;

my @requests;

BEGIN {
    die "load process fixtures after installing the recording boundary\n"
      if grep { exists $INC{$_} }
      qw(FixtureProcess.pm Test/Mutation/Pool.pm Test/Mutation/Signals.pm Test/Mutation/Workspace/Processes.pm);
    no warnings 'once';
    *CORE::GLOBAL::kill = sub {
        push @requests, [ signal => @_ ];
        return scalar @_ - 1;
    };
    *CORE::GLOBAL::waitpid = sub ( $pid, $flags ) {
        push @requests, [ wait => $pid, $flags ];
        return $pid;
    };
}
use FixtureProcess ();
use Test::Mutation::Pool;
use Test::Mutation::Signals;
use Test::Mutation::Workspace::Processes;

my $group  = Test::Mutation::Pool->can('_signal_group');
my $family = Test::Mutation::Pool->can('_end_escaped');
my $reap   = Test::Mutation::Pool->can('_reaped');
my $wait   = Test::Mutation::Pool->can('_waited');

# Each successful wait in the recorder releases both the child's PID and its otherwise empty process group.
sub signals_to_reused_ids (@already_reaped) {
    my %reused = map { $_ => 1 } @already_reaped;
    my @delivered;
    for my $request (@requests) {
        my ( $kind, $value, @targets ) = @$request;
        if ( $kind eq 'wait' ) {
            $reused{$value} = 1;
            next;
        }
        for my $target (@targets) {
            push @delivered, "$value $target" if $reused{ abs $target };
        }
    }
    return \@delivered;
}

subtest 'specific child processes pass through the operating system boundary' => sub {
    $group->( { pid => 42 }, 'TERM' );
    $family->( 51, 52 );
    my @signals = map { @$_[ 2 .. $#$_ ] } grep { $_->[0] eq 'signal' } @requests;
    is \@signals, [ -42, 42, -51, 51, -52, 52 ], 'signals name only the requested groups and processes';
    ok $reap->( { pid => 2 }, 10 ), 'the smallest specific group identifier can be reaped';
    is [ grep { $_->[0] eq 'wait' } @requests ], [ [ wait => 2, POSIX::WNOHANG() ] ], 'the wait names the child';
};

subtest 'reaping a child sends no signal to a process or group that reused its identifier' => sub {
    @requests = ();
    ok $reap->( { pid => 42 }, 10 ), 'the simulated wait returns the exited child';
    is signals_to_reused_ids(), [], 'no signal reaches a later process or group';
};

subtest 'shutting down while output drains respects completed and newly reaped children' => sub {
    my $clock    = ManualClock->new( at => 10, limit => 0 );
    my $draining = { pid   => 51, status => 0, ended => $clock->now, open => 1 };
    my $exiting  = { pid   => 52, open   => 0 };
    my $pool     = { slots => { first => $draining, second => $exiting }, clock => $clock, wake => File::Temp->new };
    my $finished = Test::Mutation::Pool->can('_finished');
    my $end_all  = Test::Mutation::Pool->can('_end_all');
    ok !$finished->( $draining, $clock->now ), 'the first output stream is still draining';

    no warnings qw(once redefine);
    local *Test::Mutation::Pool::_descendants = sub { return };    ## no critic (Variables::ProtectPrivateVars)
    @requests = ();
    $end_all->($pool);
    is [ map { $_->[1] } grep { $_->[0] eq 'wait' } @requests ], [ $exiting->{pid} ],
      'cleanup reaps the remaining child';
    is signals_to_reused_ids( $draining->{pid} ), [], 'cleanup leaves both reassigned identifiers alone';
};

subtest 'reserved and out-of-range process identifiers never reach the operating system' => sub {
    for my $pid ( undef, -1, 0, 1, 1.5, 'anything', 4_294_967_295 ) {
        @requests = ();
        ok dies { $group->( { pid => $pid }, 'TERM' ) }, 'an invalid group cannot be signaled';
        ok dies { $family->( 42, $pid ) },               'a list with an invalid identifier is rejected as a unit';
        ok dies { $reap->( { pid => $pid }, 10 ) },      'an invalid child cannot be reaped';
        ok dies { $wait->( { pid => $pid }, 0 ) },       'cleanup cannot wait on an invalid child';
        is \@requests, [], 'neither a signal nor a wait crossed the boundary';
    }
};

subtest 'workspace cleanup checks every lease holder before sending a signal' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'Windows releases jobs through their kernel handles' )
      or return;
    my ( $lease, $path ) = File::Temp::tempfile( UNLINK => 1 );
    flock $lease, LOCK_SH or die "lock test lease: $!";
    my @holders = ( 2, 51 );
    my $now     = 0;
    no warnings qw(once redefine);
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Workspace::Processes::_proc_holders = sub { return @holders };
    local *Test::Mutation::Workspace::Processes::_lsof_holders = sub { return @holders };
    ## use critic
    local *Time::HiRes::time = sub { return ++$now };
    @requests = ();
    ok !Test::Mutation::Workspace::Processes::finish($path), 'a held lease still prevents deletion';
    is \@requests, [ [ signal => 'KILL', 2, 51 ] ], 'valid holders receive individual process signals';
    for my $pid ( undef, -1, 0, 1, 1.5, 'anything', 4_294_967_295 ) {
        @holders  = ( 51, $pid );
        @requests = ();
        ok dies { Test::Mutation::Workspace::Processes::finish($path) }, 'an invalid lease holder rejects the list';
        is \@requests, [], 'no partial list reached the operating system';
    }
};

subtest 'an inherited signal handler only addresses a specific process' => sub {
    my $deliver = sub ($pid) {
        @requests = ();
        return Test::Mutation::Signals::watch(
            sub {
                local $PROCESS_ID = $pid;
                $SIG{TERM}->('TERM');
                return 1;
            }
        );
    };
    for my $reserved ( -1, 0, 1, 4_294_967_295 ) {
        ok dies { $deliver->($reserved) }, 'a reserved or out-of-range process cannot receive the signal';
        is \@requests, [], 'the signal stayed on the Perl side of the boundary';
    }
    {
        local $^O = 'MSWin32';
        no warnings qw(once redefine);
        local $INC{'Win32.pm'}            = __FILE__;
        local *Win32::GetCurrentProcessId = sub { return 411 };
        local *Win32::GetCurrentThreadId  = sub { return 72 };
        $deliver->(-72);
        is \@requests, [ [ signal => 'TERM', -72 ] ], 'a Windows pseudo-process addresses its own thread';
        $deliver->(411);
        is \@requests, [ [ signal => 'TERM', 411 ] ], 'a native Windows process addresses its own PID';

        for my $other ( -73, 412 ) {
            ok dies { $deliver->($other) }, 'another Windows process or thread cannot receive the inherited signal';
            is \@requests, [], 'the caller retained no external target';
        }
    }
};

subtest 'only complete child PID records reach fixture process probes' => sub {
    my $dir   = File::Temp::tempdir( CLEANUP => 1 );
    my $path  = "$dir/child.pid";
    my $probe = sub { return kill 0, FixtureProcess::read_pid($path) };
    @requests = ();
    ok dies { $probe->() }, 'a missing record is rejected';
    for my $record ( q{}, '0', '1', '-1', '2.5', 'no PID', "41\n42", '4294967295' ) {
        open my $out, '>:raw', $path or die "open $path: $!";
        print {$out} $record or die "write $path: $!";
        close $out           or die "close $path: $!";
        ok dies { $probe->() }, 'an incomplete or invalid fixture record is rejected';
    }
    is \@requests, [], 'no rejected record reaches the operating system';
    open my $out, '>:raw', $path or die "open $path: $!";
    print {$out} "42\n" or die "write $path: $!";
    close $out          or die "close $path: $!";
    ok $probe->(), 'a complete fixture record can be probed';
    is \@requests, [ [ signal => 0, 42 ] ], 'only the recorded process was probed';
};

subtest 'a detached fixture releases only its own script after recording its child' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    my ( $script, $other ) = map { "$dir/$_.t" } qw(first second);
    for my $path ( $script, $other ) {
        open my $out, '>', $path or die "open $path: $!";
        close $out or die "close $path: $!";
    }
    @requests = ();
    ok dies { FixtureProcess::release_script($script) }, 'an unstarted child cannot be released';
    ok -e $script,                                       'the script stays while the child is unconfirmed';
    open my $pid, '>', "$script.child" or die "open: $!";
    print {$pid} '42' or die "write: $!";
    close $pid        or die "close: $!";
    FixtureProcess::release_script($script);
    ok !-e $script && -e $other, 'only the started fixture sees its script disappear';
    is \@requests, [], 'releasing a fixture sends no operating system signal';
};

subtest 'fixture interruption targets its registered handler or its own specific process' => sub {
    @requests = ();
    {
        local $^O = 'linux';
        for my $pid ( -1, 0, 1 ) {
            local $PROCESS_ID = $pid;
            ok dies { FixtureProcess::deliver_signal('TERM') }, 'a reserved process is rejected';
        }
        is \@requests, [], 'no reserved target received a signal';
        local $PROCESS_ID = 42;
        FixtureProcess::deliver_signal('TERM');
        is \@requests, [ [ signal => 'TERM', 42 ] ], 'the POSIX fixture targets its specific process';
    }
    {
        local $^O = 'MSWin32';
        my @received;
        local $SIG{TERM} = sub { push @received, @_ };
        FixtureProcess::deliver_signal('TERM');
        is \@received,       ['TERM'], 'the registered handler receives its signal name';
        is scalar @requests, 1,        'the fixture issues no Windows process signal';
    }
};

subtest 'a Windows PID record yields only a wait operation on its process' => sub {
    my $path = File::Temp->new;
    my ( @opened, @waited );
    no warnings qw(once redefine);
    local $INC{'Win32/Process.pm'} = __FILE__;
    local *Win32::Process::Open = sub {
        push @opened, $_[1];
        $_[0] = bless {}, 'FixtureObservation';
        return 1;
    };
    local *FixtureObservation::Wait = sub ( $process, $millis ) {
        push @waited, $millis;
        return $millis;
    };
    ok dies { FixtureProcess::observe_exit( $path->filename ) }, 'an unconfirmed child cannot be opened';
    is \@opened, [], 'the operating system saw no invalid PID';
    print {$path} '42' or die "write: $!";
    $path->flush       or die "flush: $!";
    my $observe = FixtureProcess::observe_exit( $path->filename );
    is ref $observe,   'CODE',    'the observation exposes only a wait operation';
    is $observe->(0),  0,         'the child is still running';
    is $observe->(20), 20,        'the bounded wait reached the same handle';
    is \@opened,       [42],      'the child was opened once';
    is \@waited,       [ 0, 20 ], 'both waits used the pinned handle';
};

done_testing;
