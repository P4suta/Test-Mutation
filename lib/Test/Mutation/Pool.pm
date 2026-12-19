package Test::Mutation::Pool;
use v5.36;
use Digest::SHA            ();
use Errno                  ();
use Fcntl                  ();
use IO::Select             ();
use List::Util             ();
use POSIX                  ();
use Scalar::Util           ();
use Types::Standard        qw(ArrayRef Bool CodeRef Defined Dict HasMethods HashRef Int Maybe Optional Str);
use Types::Common::Numeric qw(PositiveInt PositiveNum);
use Type::Params           qw(signature_for);
use Test::Mutation::Clock;
use Test::Mutation::Error;
use Test::Mutation::Message;
use Test::Mutation::Pool::Posix;
use Test::Mutation::Signals;
use Test::Mutation::Tap;
use Test::Mutation::Try;
use Test::Mutation::Workspace::Processes;
use Test::Mutation::Witness;
use if $^O eq 'MSWin32', 'Test::Mutation::Pool::Windows';

our $VERSION = '0.001';

my $KEPT_BYTES  = 262_144;
my $CHUNK_BYTES = 65_536;

# A capture gets the default deadline of a test of the unmodified run and the output limit of a test.
my $CAPTURE_SECONDS  = 600;
my $CAPTURE_BYTES    = 268_435_456;
my $DRAIN_SECONDS    = 1;
my $GRACE_SECONDS    = 0.5;
my $FORCE_SECONDS    = 5;
my $STARTUP_ATTEMPTS = 3;
my $CHECKPOINT_RETRY = 0.05;

# A Windows job that the pool terminated holds its slot until it holds no process, and the pool looks again at this interval.
# A root or another process that outlives the termination by the bound fails the run.
my $JOB_LOOK_SECONDS = 0.05;
my $JOB_STOP_SECONDS = 60;

# Perl runs the handler of a signal after the system call that the signal met.
# A signal between the last look of a turn and its wait therefore waits with it, and this bound ends such a wait.
my $LONGEST_WAIT = 5;

my @STREAMS = qw(output errors);

my $TASK = Dict [
    command         => ArrayRef [Str],
    env             => HashRef [ Maybe [Str] ],
    cwd             => Str,
    lease           => Optional [Str],
    digest_line     => Optional [CodeRef],
    observation     => Optional [ Dict [ directory => Str, descriptor => PositiveInt ] ],
    timeout         => PositiveNum,
    output_limit    => PositiveInt,
    capture         => Optional [Bool],
    stop_on_failure => Bool,
    tap_verdict     => Optional [Bool],
    payload         => Optional [ HashRef [Defined] ],
];

signature_for run => (
    named => [
        jobs             => PositiveInt,
        next             => CodeRef,
        done             => CodeRef,
        retry_after_done => Bool,
        { default => 0 },
        clock => HasMethods [qw(now wait_for)],
        { default => sub { Test::Mutation::Clock->new } },
        work => HashRef [Int],
        { default => sub { {} } },
        checkpoints => ArrayRef [CodeRef],
        { default => sub { [] } },
    ],
    returns => Int,
);

sub run ($arg) {
    my ( $windows, $wake, $woken ) = _channels();
    my $pool = {
        clock   => $arg->clock,
        work    => $arg->work,
        wake    => $wake,
        select  => $windows || IO::Select->new($wake),
        windows => $windows,
        slots   => {},
        owners  => {},
    };
    my $exhausted   = 0;
    my $completed   = 0;
    my $checkpoints = $arg->checkpoints;
    my ( @follow_ups, $supplied );

    # A signal waits for the top of a turn, where every started test stands in a slot.
    my $turns = sub {
        while (1) {
            Test::Mutation::Signals::check();
            $exhausted = 0 if _flush( $pool, $checkpoints );
            my $waiting = @$checkpoints;
            while ( !@$checkpoints && keys $pool->{slots}->%* < $arg->jobs && ( @follow_ups || !$exhausted ) ) {
                if (@follow_ups) {
                    _start( $pool, shift @follow_ups );
                    next;
                }
                $supplied ||= $arg->next->();
                if ( !$supplied ) {
                    $exhausted = 1;
                }
                elsif ( !@$checkpoints ) {
                    _start( $pool, $supplied );
                    $supplied = undef;
                }
            }
            my $action = _idle_action( scalar keys $pool->{slots}->%*, scalar @$checkpoints, $waiting );
            last if $action eq 'stop';
            next if $action eq 'retry';
            my $now = _turn( $pool, @$checkpoints ? $CHECKPOINT_RETRY : $LONGEST_WAIT );
            for my $slot ( grep { _finished( $_, $now ) } values $pool->{slots}->%* ) {
                _close_streams( $pool, $slot );
                delete $pool->{slots}{ Scalar::Util::refaddr($slot) };
                $completed++;
                $exhausted = 0 if $arg->retry_after_done;
                my $follow_up = $arg->done->( $slot->{task}, _result($slot) );
                push @follow_ups, $follow_up if $follow_up;
            }
        }
        return $completed;
    };

    # A signal, a callback, or the pool itself may end the turns, and no test may outlive the run.
    my $end = sub { _end_all($pool) if $pool->{slots}->%*; return };

    # The end of a test that holds no pipe of its own reaches the wait through the pipe of the pool alone.
    return Test::Mutation::Signals::watch( sub { _watch( $windows, $woken, $turns, $end ) } );
}

signature_for capture => (
    positional => [ ArrayRef [Str], Str ],
    returns    => Dict [
        exit       => Int,
        signal     => Int,
        timed_out  => Bool,
        overflowed => Bool,
        output     => Str,
        errors     => Str,
    ],
);

sub capture ( $command, $cwd ) {
    my $task = {
        command         => $command,
        cwd             => $cwd,
        env             => {},
        timeout         => $CAPTURE_SECONDS,
        output_limit    => $CAPTURE_BYTES,
        stop_on_failure => 0,
        capture         => 1,
    };
    my $result;
    run(
        jobs => 1,
        next => sub { my $pending = $task; $task = undef; return $pending },
        done => sub ( $finished, $outcome ) { $result = $outcome; return },
    );
    return { map { $_ => $result->{$_} } qw(exit signal timed_out overflowed output errors) };
}

sub _channels () {
    return Test::Mutation::Pool::Windows::selector() if $^O eq 'MSWin32';
    pipe my $wake, my $woken or Test::Mutation::Error::raise( 'pipe-unopenable', reason => "$!" );
    return ( undef, $wake, $woken );
}

sub _watch ( $windows, $woken, $turns, $end ) {
    my $work = sub { Test::Mutation::Try::with_cleanup( $turns, $end ) };
    return $work->() if $windows;
    return Test::Mutation::Signals::waking( $woken, $work );
}

sub _flush ( $pool, $checkpoints ) {
    return 0 unless @$checkpoints;
    my $may_wait = !keys $pool->{slots}->%*;
    return 0 if !$may_wait && defined $pool->{checkpoint_retry} && $pool->{clock}->now < $pool->{checkpoint_retry};
    my $completed = 0;
    for ( 1 .. scalar @$checkpoints ) {
        last unless $checkpoints->[0]->($may_wait);
        shift @$checkpoints;
        $completed = 1;
    }
    $pool->{checkpoint_retry} = @$checkpoints ? $pool->{clock}->now + $CHECKPOINT_RETRY : undef;
    return $completed;
}

sub _idle_action ( $active, $pending, $waiting ) {
    return 'wait' if $active;
    return 'stop' unless $pending;
    return $waiting ? 'wait' : 'retry';
}

sub _start ( $pool, $task ) {
    $TASK->assert_valid($task);
    my $now  = $pool->{clock}->now;
    my $slot = $pool->{windows} ? _start_windows( $pool, $task, $now ) : _spawn( $pool, $task, $now );
    $pool->{work}{spawns}++;
    $pool->{slots}{ Scalar::Util::refaddr($slot) } = $slot;
    _register_endpoints( $pool, $slot ) unless $pool->{windows};
    return;
}

sub _register_endpoints ( $pool, $slot ) {
    for my $name ( keys $slot->{handles}->%* ) {
        my $handle   = $slot->{handles}{$name};
        my $identity = Scalar::Util::refaddr($handle);
        Test::Mutation::Error::raise( 'process-unstartable', reason => 'a selector endpoint already has an owner' )
          if exists $pool->{owners}{$identity};
        $pool->{owners}{$identity} = [ $slot, $name ];
        $pool->{select}->add($handle);
    }
    return;
}

sub _start_windows ( $pool, $task, $now ) {
    my %launch = $task->%{qw(command cwd env)};
    $launch{observation} = $task->{observation} if exists $task->{observation};
    my ( $process, $code ) = $pool->{windows}->spawn( \%launch )->@*;
    my $slot = _slot( $task, $now );
    if ($process) {
        $pool->{windows}{streams} += $slot->{open};
        $slot->{job} = $process;
        return $slot;
    }
    $slot->{status} = 127 << 8;
    $slot->{ended}  = $now;
    $slot->{open}   = 0;
    $slot->{errors} = Test::Mutation::Message::line(
        Test::Mutation::Message::text_of(
            'command-unstartable',
            command => $task->{command}[0],
            reason  => "Windows error $code"
        )
    );
    return $slot;
}

# One turn waits once, for a pipe, a signal, or the nearest deadline, and then looks at every test.
sub _turn ( $pool, $maximum ) {
    my $clock = $pool->{clock};
    my $ready = $clock->wait_for( $pool->{select}, List::Util::min( $maximum, _patience( $pool, $clock->now ) ) );
    _take( $pool, $_ ) for $ready->@*;
    for my $slot ( values $pool->{slots}->%* ) {
        _read_windows( $pool, $slot ) if $slot->{job};
    }
    my $now = $clock->now;
    _supervise( $pool, $_, $now ) for values $pool->{slots}->%*;
    return $now;
}

sub _read_windows ( $pool, $slot ) {
    for my $index ( 0, 1 ) {
        my @chunk = $slot->{job}->read_stream($index);
        next unless @chunk;
        if ( defined $chunk[0] ) {
            _consume( $slot, $STREAMS[$index], $chunk[0] );
            next;
        }
        --$slot->{open};
        --$pool->{windows}{streams};
    }
    return;
}

sub _patience ( $pool, $now ) {
    my @deadlines = map { _deadline($_) } values $pool->{slots}->%*;
    my $nearest   = List::Util::min( $now + $LONGEST_WAIT, @deadlines );
    return List::Util::max( 0, $nearest - $now );
}

# The moment at which the pool acts on a test that sends no news, and a moment passes once.
sub _deadline ($slot) {
    return $slot->{looked} + $JOB_LOOK_SECONDS if defined $slot->{looked};
    return $slot->{ended} + $DRAIN_SECONDS     if defined $slot->{status};
    return $slot->{killed} + $FORCE_SECONDS    if defined $slot->{killed};

    # The end of a Windows root wakes the wait through the completion port, so the wait lasts until the bound.
    return $slot->{asked} + ( $slot->{job} ? $JOB_STOP_SECONDS : $GRACE_SECONDS ) if defined $slot->{asked};
    return $slot->{deadline};
}

# A read of a pipe that select called readable never blocks, so no signal cuts it short.
# One read of the pipe of the pool takes every byte that the handlers wrote, so that pipe never fills.
sub _take ( $pool, $handle ) {
    my ( $slot, $name ) = _owner( $pool, $handle );
    if ( $slot && $name eq 'control' ) {
        _collect( $pool, $slot );
        return;
    }
    my $count = sysread( $handle, my $chunk, $CHUNK_BYTES );
    return if !$slot;
    if ( !defined $count ) {
        return if $! == Errno::EINTR();
        return Test::Mutation::Error::raise( 'process-output-read-failed', reason => "$!" );
    }
    if ($count) {
        _consume( $slot, $name, $chunk );
        return;
    }
    $pool->{select}->remove($handle);
    $slot->{open}--;
    return;
}

sub _owner ( $pool, $handle ) {
    my $owner = $pool->{owners}{ Scalar::Util::refaddr($handle) };
    return $owner ? @$owner : ();
}

sub _unregister_endpoint ( $pool, $handle ) {
    my $identity = Scalar::Util::refaddr($handle);
    return unless delete $pool->{owners}{$identity};
    $pool->{select}->remove($handle);
    return;
}

sub _consume ( $slot, $name, $chunk ) {
    my $room = $slot->{task}{output_limit} - $slot->{printed};
    $slot->{printed} += length $chunk;

    # A capture keeps its two streams whole up to the bound of its task.
    if ( $slot->{task}{capture} ) {
        $slot->{$name} .= substr $chunk, 0, $room if $room > 0;
        return;
    }
    $slot->{$name} = substr $slot->{$name} . $chunk, -$KEPT_BYTES;
    return if $name ne 'output';
    _digest_output( $slot, $chunk );
    $slot->{tap} = Test::Mutation::Tap::feed( $slot->{tap}, $chunk );
    return;
}

sub _digest_output ( $slot, $chunk ) {
    my $filter = $slot->{task}{digest_line};
    if ( !$filter ) {
        $slot->{digest}->add($chunk);
        return;
    }
    my $tail   = delete $slot->{digest_tail};
    my $buffer = defined $tail ? $tail . $chunk : $chunk;
    my @lines  = split qr{(?<=\n)}, $buffer;
    for my $line (@lines) {
        my $complete = substr( $line, -1 ) eq "\n";
        my $long     = $slot->{long_line} || length($line) > $CHUNK_BYTES;
        if ( !$complete && !$long ) {
            $slot->{digest_tail} = $line;
            return;
        }
        $slot->{digest}->add( $long ? $line : $filter->($line) );
        $slot->{long_line} = !$complete;
    }
    return;
}

# A test that ended keeps its own result, however late the pool looks at it.
# The first cause that ends a test is the one that its result names.
sub _supervise ( $pool, $slot, $now ) {
    return if defined $slot->{status} || _reaped( $slot, $now );
    my $task = $slot->{task};

    # A failure that the pool has read decides the end of a stopping test, even in the turn that also reaches a limit.
    my $cause =
        $task->{stop_on_failure} && Test::Mutation::Tap::failed_already( $slot->{tap} ) ? 'stopped'
      : $now >= $slot->{deadline}                                                       ? 'timed_out'
      : _overflowed( $slot, $task )                                                     ? 'overflowed'
      :                                                                                   undef;
    _ask_to_end( $pool, $slot, $now, $cause ) if defined $cause && !defined $slot->{asked};
    if ( $slot->{job} ) {
        _outlived('the root process of a test') if defined $slot->{asked} && $now >= $slot->{asked} + $JOB_STOP_SECONDS;
        return;
    }
    return if !defined $slot->{asked} || $now < $slot->{asked} + $GRACE_SECONDS;

    if ( !defined $slot->{killed} ) {
        Test::Mutation::Pool::Posix::request( $slot->{process}, 'K' );
        $slot->{killed} = $now;
    }

    # A supervisor that never answers the force fails the run through the bounded terminal wait of finish.
    elsif ( $now >= $slot->{killed} + $FORCE_SECONDS ) {
        _collect( $pool, $slot );
    }
    return;
}

# A line beyond the bound of the TAP reader leaves the verdict of a test unknown, as output beyond the limit does.
sub _overflowed ( $slot, $task ) {
    return _overlong( $task, $slot->{tap} )
      || $slot->{printed} > $task->{output_limit};
}

sub _dropped ($slot) {
    return $slot->{task}{capture} && $slot->{printed} > $slot->{task}{output_limit};
}

sub _overlong ( $task, $tap ) {
    return $task->{tap_verdict} && Test::Mutation::Tap::overlong($tap);
}

sub _ask_to_end ( $pool, $slot, $now, $cause ) {
    $slot->{asked} = $now;
    if ( $slot->{job} ) {
        $slot->{$cause} = 1;
        $slot->{job}->terminate_job;
        return;
    }
    $slot->{cause} = $cause;
    Test::Mutation::Pool::Posix::request( $slot->{process}, 'T' );
    return;
}

sub _reaped ( $slot, $now ) {
    return 0 unless $slot->{job};
    my $exit = $slot->{job}->exit_code;
    return 0 unless defined $exit;
    $slot->{status} = $exit << 8;
    $slot->{ended}  = $now;
    $slot->{job}->terminate_job;
    return 1;
}

sub _collect ( $pool, $slot ) {
    _unregister_endpoint( $pool, $slot->{handles}{control} );
    $slot->{collecting} = 1;
    my $result = Test::Mutation::Pool::Posix::finish( $slot->{process} );
    $slot->{status}           = $result->{status};
    $slot->{ended}            = $pool->{clock}->now;
    $slot->{ $slot->{cause} } = 1 if $slot->{cause} && $result->{requested};
    return;
}

# A process that left the group may hold a pipe after the test ended, so the pool reads for a while and then stops.
sub _finished ( $slot, $now ) {
    return 0 if !defined $slot->{status} || !_emptied( $slot, $now );
    return 1 if !$slot->{open};
    return $now >= $slot->{ended} + $DRAIN_SECONDS ? 1 : 0;
}

# A Windows job holds its slot until it holds no process, so no process of one test runs beside the next test of the slot.
# The bound counts from the first termination of the job: the request of the pool, which comes before the end of the root, or that end.
sub _emptied ( $slot, $now ) {
    if ( !$slot->{job} || $slot->{job}->drained ) {
        delete $slot->{looked};
        return 1;
    }
    my $stopped = defined $slot->{asked} ? $slot->{asked} : $slot->{ended};
    _outlived('a process of a test') if $now >= $stopped + $JOB_STOP_SECONDS;
    $slot->{looked} = $now;
    return 0;
}

sub _outlived ($process) {
    return Test::Mutation::Error::raise( 'process-wait-failed', reason => "$process outlived the end of its job" );
}

sub _close_streams ( $pool, $slot ) {
    if ( $pool->{windows} ) {
        my $job = $slot->{job};
        $pool->{windows}->release_observation($job) if $job;
        $pool->{windows}{streams} -= $slot->{open};
        delete $slot->{job};
        return;
    }
    for my $handle ( values $slot->{handles}->%* ) {
        _unregister_endpoint( $pool, $handle );
        close $handle or Test::Mutation::Error::raise( 'pipe-unclosable', reason => "$!" );
    }
    return;
}

# The tests that still run when the turns end get the grace to end on their own, and then force.
sub _end_all ($pool) {
    my @slots = values $pool->{slots}->%*;
    if ( $pool->{windows} ) {
        $_->{job}->terminate_job for grep { $_->{job} } @slots;
        _close_streams( $pool, $_ ) for @slots;
        return;
    }
    my @running = grep { !$_->{collecting} && !defined $_->{status} } @slots;
    Test::Mutation::Pool::Posix::request( $_->{process}, 'T' ) for @running;
    @running = _await_frames( $pool, $GRACE_SECONDS, @running );
    Test::Mutation::Pool::Posix::request( $_->{process}, 'K' ) for @running;

    # A forced session publishes its frame after its cleanup, so the pool reads the frame of a test as it arrives.
    _collect( $pool, $_ )       for _await_frames( $pool, $FORCE_SECONDS, @running );
    _close_streams( $pool, $_ ) for @slots;
    return;
}

# Collects each test whose frame arrives within the seconds, and returns the tests still running.
sub _await_frames ( $pool, $seconds, @running ) {
    my $clock = $pool->{clock};
    my $until = $clock->now + $seconds;
    while (@running) {
        my $now = $clock->now;
        last if $now >= $until;
        my $signals = IO::Select->new( $pool->{wake}, map { $_->{handles}{control} } @running );
        _take( $pool, $_ ) for $clock->wait_for( $signals, $until - $now )->@*;
        @running = grep { !$_->{collecting} } @running;
    }
    return @running;
}

# A startup that fails before START never released its command, so a new supervisor with new pipes may start it.
sub _spawn ( $pool, $task, $now ) {
    my @controllers = map { $_->{handles}{control} } values $pool->{slots}->%*;
    my $failures    = 0;
    while (1) {
        my %pipe;
        for my $name (@STREAMS) {
            pipe my $read, my $write or Test::Mutation::Error::raise( 'pipe-unopenable', reason => "$!" );
            $pipe{$name} = [ $read, $write ];
        }
        my @writers = map { $pipe{$_}[1] } @STREAMS;
        my $started = Test::Mutation::Try::attempt(
            sub {
                return Test::Mutation::Pool::Posix::start( sub { return _exec_child( $task, @writers ) },
                    \@controllers, \@writers );
            }
        );
        return _started( $task, $started->{value}, $now, \%pipe ) unless exists $started->{error};
        die $started->{error} if !_unstarted( $started->{error} ) || ++$failures >= $STARTUP_ATTEMPTS;    ## no critic (ErrorHandling::RequireCarping)

        # The time limit of a test counts from the start of its command.
        $now = $pool->{clock}->now;
    }
    return;
}

sub _unstarted ($error) {
    return Scalar::Util::blessed($error) && $error->isa('Test::Mutation::Error') && $error->id eq 'process-unstartable';
}

sub _started ( $task, $process, $now, $pipe ) {
    my $slot = _slot( $task, $now );
    $slot->{process} = $process;
    $slot->{handles} = { control => $process->{channel}, map { $_ => $pipe->{$_}[0] } @STREAMS };
    return $slot;
}

sub _slot ( $task, $now ) {
    return {
        task     => $task,
        open     => scalar @STREAMS,
        output   => q{},
        errors   => q{},
        printed  => 0,
        digest   => Digest::SHA->new(256),
        tap      => Test::Mutation::Tap::start(),
        started  => $now,
        deadline => $now + $task->{timeout},
    };
}

# Replaces the child with the command of the test, and returns when the command fails to start.
sub _exec_child ( $task, $output, $errors ) {
    my $attempt = Test::Mutation::Try::attempt(
        sub {
            chdir $task->{cwd}
              or Test::Mutation::Error::raise( 'test-directory-closed', directory => $task->{cwd}, reason => "$!" );
            my %environment = ( %ENV, $task->{env}->%* );
            delete @environment{ grep { !defined $environment{$_} } keys %environment };
            local %ENV = %environment;
            ## no critic (InputOutput::RequireBriefOpen)
            open my $input, '<', '/dev/null' or Test::Mutation::Error::raise( 'test-streams-unset', reason => "$!" );
            ## use critic
            _take_standard_descriptors( $input, $output, $errors );
            my $lease =
              defined $task->{lease} ? Test::Mutation::Workspace::Processes::inherit( $task->{lease} ) : undef;
            Test::Mutation::Witness::inherit( $task->{observation}->@{qw(directory descriptor)} )
              if $task->{observation};
            no warnings 'exec';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
            exec { $task->{command}[0] } $task->{command}->@*
              or Test::Mutation::Error::raise( 'command-unstartable', command => $task->{command}[0], reason => "$!" );
        }
    );

    # The error reads as its message, and the line reaches the standard error of the test when the streams are set.
    my $line = Test::Mutation::Message::line( $attempt->{error} =~ s/\n\z//r );
    POSIX::write( 2, $line, length $line );
    return;
}

# The driver may hold STDOUT or STDERR in memory or closed, so the child sets descriptors 0 to 2 and no Perl handle.
# Each source moves above the three first, because a source that sits on one of them would be replaced too early.
sub _take_standard_descriptors (@handles) {
    my @copies = map { fcntl $_, Fcntl::F_DUPFD(), 3 } @handles;
    Test::Mutation::Error::raise( 'test-streams-unset', reason => "$!" ) if grep { !defined } @copies;
    for my $target ( 0 .. 2 ) {
        defined POSIX::dup2( $copies[$target], $target )
          or Test::Mutation::Error::raise( 'test-streams-unset', reason => "$!" );
    }
    POSIX::close($_) for @copies;
    return;
}

sub _result ($slot) {
    my $tail = delete $slot->{digest_tail};
    if ( defined $tail ) {
        $slot->{digest}->add( $slot->{task}{digest_line}->($tail) );
    }
    my $tap = Test::Mutation::Tap::finish( $slot->{tap} );

    # A test that ended before the pool looked keeps one cause, and an overlong stream gives none of its own.
    # A capture that dropped bytes past its bound overflowed, however soon it ended.
    my $overflowed = $slot->{overflowed}
      || ( _overlong( $slot->{task}, $tap ) || _dropped($slot) ) && !$slot->{stopped} && !$slot->{timed_out};
    my $limited = $slot->{timed_out} || $overflowed;
    return {
        exit       => $slot->{status} >> 8,
        signal     => $slot->{status} & 127,
        timed_out  => $slot->{timed_out}                                                ? 1 : 0,
        overflowed => $overflowed                                                       ? 1 : 0,
        stopped    => $slot->{stopped}                                                  ? 1 : 0,
        passed     => !$limited && Test::Mutation::Tap::passed( $tap, $slot->{status} ) ? 1 : 0,
        early      => Test::Mutation::Tap::failed_already($tap),
        duration   => $slot->{ended} - $slot->{started},
        output     => $slot->{output},
        errors     => $slot->{errors},
        digest     => $slot->{digest}->hexdigest,
    };
}

1;

__END__

=head1 NAME

Test::Mutation::Pool - run test processes in parallel with limits of time and output

=head1 SYNOPSIS

    my %work;
    Test::Mutation::Pool::run(
        jobs => 4,
        next => sub { return shift @tasks },
        done => sub ( $task, $result ) { return },
        work => \%work,
    );

=head1 DESCRIPTION

The pool reads standard output as TAP and captures standard error separately for each task.
On POSIX systems, a supervisor starts each task in a dedicated session.
The pool waits in C<select> on the pipes of its tasks and on a pipe that the signal handlers write.
On Windows, each task starts in a job object and an I/O completion port wakes the pool when a pipe or process is ready.
Both waits end at the nearest deadline.

The pool ends a task that exceeds its time limit, that prints more than its output limit, or that asked to stop at its first failure.
A failure that the pool has read ends such a task as stopped, even when the same look also finds a limit exceeded.
For a task with C<tap_verdict>, a line or a YAML block beyond C<Test::Mutation::Tap::held_bytes> counts as output beyond the limit, since the reader can't give its verdict.
On POSIX systems each command starts only after the supervisor validates its dedicated process group.
The supervisor signals that group and kills remaining members before it reaps the command leader.
On supported Linux systems it also reaps descendants that the kernel assigns to it.
When cleanup cannot establish ownership of a detached descendant, its lease keeps the workspace in place.
On Windows the job contains the root process and all its descendants until the pool releases them.
When the root ends or a test reaches a limit, the pool terminates the job without waiting.
The slot of the test stays in use until the job holds no process.
A root or another process that outlives the termination by 60 seconds fails the run with C<process-wait-failed>.
Windows also terminates those processes when the driver exits unexpectedly and its last job handle closes.

=head1 FUNCTIONS

=head2 run

Runs tasks until C<next> returns nothing and every started task has finished, and returns the number of tasks.
With C<retry_after_done>, a completion may release a scheduling constraint and the pool asks C<next> for work again.
C<done> receives each task with its result, and a task it returns runs before any task from C<next>.
C<checkpoints> holds completion callbacks in publication order.
Each callback returns true after publication and may block only when its argument is true and all children have finished.
A callback with a true argument must publish or raise, since the pool waits for every checkpoint before it stops.
While a checkpoint is pending, the pool supervises active children and retries before starting more work.
C<clock> gives the time and the wait, and L<Test::Mutation::Clock> is its default.
C<work> is a hash where the pool adds the commands it started under C<spawns>.

A task has the keys C<command>, C<env>, C<cwd>, C<timeout>, C<output_limit>, C<stop_on_failure>, and an optional C<payload> hash.
An undefined value in C<env> removes the variable.
A true C<tap_verdict> marks a test whose result comes from its TAP stream, and other tasks print any lines.
An optional C<digest_line> transforms ordinary lines for the digest and preserves the raw diagnostic output.
Lines longer than the input chunk size pass through intact.
C<timeout> is the number of seconds that the task may run.
C<output_limit> is the number of bytes that the task may print on its two streams together.
Every task has both bounds.

A result has the keys C<exit>, C<signal>, C<timed_out>, C<overflowed>, C<stopped>, C<passed>, C<early>, C<duration>, C<output>, C<errors>, and C<digest>.
C<passed> is true when the process ended within its limits and L<Test::Mutation::Tap> passes its stream and its wait status.
C<early> is true when the stream had failed before the process ended.
C<output> and C<errors> hold the ends of the two streams, and C<digest> is the SHA-256 digest of all of the standard output.

=head2 capture

Runs one command in the supplied working directory, with a deadline of 600 seconds and a bound of 256 MiB on its two streams together.
It returns the exit code, the signal, C<timed_out> and C<overflowed> as for a task, and the standard output and standard error up to the bound.
A command that passed a bound ended before its own end, so its streams may lack their last bytes.

=cut
