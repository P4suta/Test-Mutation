package BoundedWorkerProtocol;
use v5.36;
use Carp   ();
use Config qw(%Config);
use Cwd    ();
use Errno  ();
use Exporter 'import';
use Fcntl       qw(O_CREAT O_EXCL O_WRONLY);
use File::Temp  ();
use JSON::PP    ();
use POSIX       ();
use Time::HiRes ();

our @EXPORT_OK = qw(await_worker_start bounded_workers_available run_bounded_workers);

my $READY                      = 'TEST_MUTATION_WORKER_READY';
my $START                      = 'TEST_MUTATION_WORKER_START';
my $STOP                       = 'TEST_MUTATION_WORKER_STOP';
my $LIMIT                      = 'TEST_MUTATION_WORKER_INPUT_LIMIT';
my $TIMEOUT                    = 'TEST_MUTATION_WORKER_TIMEOUT';
my $INTERVAL                   = 0.01;
my $CONTROLLER_CLEANUP_TIMEOUT = 1;
my $POSITIVE_TIMEOUT           = qr/\A(?:[1-9][0-9]*(?:[.][0-9]+)?|0[.][0-9]*[1-9][0-9]*)\z/;

sub _now {
    return Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() );
}

sub _positive_timeout ($timeout) {
    return defined $timeout && !ref $timeout && $timeout =~ $POSITIVE_TIMEOUT;
}

sub bounded_workers_available ( $os = $^O, $useithreads = $Config{useithreads} ) {
    return $os ne 'MSWin32' || $useithreads ? 1 : 0;
}

sub _write_all ( $handle, $bytes ) {
    while ( length $bytes ) {
        my $written = syswrite $handle, $bytes;
        die "write worker protocol: $!\n"           if !defined $written;
        die "write worker protocol returned zero\n" if !$written;
        substr $bytes, 0, $written, q{};
    }
    return;
}

sub _publish ( $path, $bytes ) {
    my $pending = "$path.$$";
    sysopen my $handle, $pending, O_WRONLY | O_CREAT | O_EXCL, oct('600')
      or die "create worker protocol $pending: $!\n";
    my $written = eval { _write_all( $handle, $bytes ); 1 };
    my $error   = $@;
    my $closed  = close $handle;
    $error = "close worker protocol $pending: $!\n" if !$closed && !$error;
    if ( !$written || $error ) {
        unlink $pending;
        die $error;
    }
    rename $pending, $path or die "publish worker protocol $path: $!\n";
    return;
}

sub _read_bounded ( $path, $limit ) {
    open my $handle, '<:raw', $path or die "read worker protocol $path: $!\n";
    my $bytes = q{};
    while (1) {
        my $read = sysread $handle, my $chunk, 65_536;
        die "read worker protocol $path: $!\n" if !defined $read;
        last                                   if !$read;
        $bytes .= $chunk;
        die "worker protocol input exceeds $limit bytes\n" if length($bytes) > $limit;
    }
    close $handle or die "close worker protocol $path: $!\n";
    return $bytes;
}

sub await_worker_start {
    Carp::croak("worker ready path is required\n")  if !defined $ENV{$READY};
    Carp::croak("worker start path is required\n")  if !defined $ENV{$START};
    Carp::croak("worker stop path is required\n")   if !defined $ENV{$STOP};
    Carp::croak("worker input limit is required\n") if !defined $ENV{$LIMIT};
    Carp::croak("worker timeout is required\n")     if !defined $ENV{$TIMEOUT};
    my $ready   = $ENV{$READY};
    my $start   = $ENV{$START};
    my $stop    = $ENV{$STOP};
    my $limit   = $ENV{$LIMIT};
    my $timeout = $ENV{$TIMEOUT};
    Carp::croak("a positive worker input limit is required\n") if $limit !~ /\A[1-9][0-9]*\z/;
    Carp::croak("a positive worker timeout is required\n")     if !_positive_timeout($timeout);
    _publish( $ready, "ready\n" );
    my $deadline = _now() + $timeout;

    while ( !-e $start ) {
        die "worker start gate cancelled\n"        if -e $stop;
        die "worker start gate deadline expired\n" if _now() >= $deadline;
        Time::HiRes::sleep($INTERVAL);
    }
    return _read_bounded( $start, 0 + $limit );
}

sub _capture_arguments ( $worker, $arg, $ready, $start, $stop ) {
    my $source      = defined $worker->{environment} ? $worker->{environment} : $arg->{environment};
    my %environment = %$source;
    @environment{ $READY, $START, $STOP, $LIMIT, $TIMEOUT } =
      ( $ready, $start, $stop, $arg->{input_limit}, $arg->{timeout} );
    return (
        command      => $worker->{command},
        cwd          => defined $worker->{cwd} ? $worker->{cwd} : $arg->{cwd},
        environment  => \%environment,
        output_limit => $arg->{output_limit},
        timeout      => $arg->{timeout},
    );
}

sub _capture_record (@arguments) {
    my ( $result, $error );
    my $completed = eval {
        require BoundedCommandCapture;
        $result = BoundedCommandCapture::capture_command(@arguments);
        1;
    };
    $error = $@ if !$completed;
    return $completed ? { result => $result } : { error => "$error" };
}

sub _controller ( $record, @arguments ) {
    my $encoded = JSON::PP->new->canonical->encode( _capture_record(@arguments) );
    _publish( $record, $encoded );
    return POSIX::_exit(0);
}

sub _wait_controller_until ( $pid, $deadline ) {
    while (1) {
        my $waited = waitpid $pid, POSIX::WNOHANG();
        return 1                                            if $waited == $pid;
        next                                                if $waited < 0 && $! == Errno::EINTR();
        die "wait for bounded worker controller $pid: $!\n" if $waited < 0;
        my $remaining = $deadline - _now();
        return 0 if $remaining <= 0;
        Time::HiRes::sleep( $remaining < $INTERVAL ? $remaining : $INTERVAL );
    }
    return;
}

sub _stop_controllers ( $pids, $stops ) {
    my @errors;
    for my $index ( 0 .. $#$pids ) {
        eval { _publish( $stops->[$index], "stop\n" ); 1 }
          or push @errors, $@;
    }

    my $deadline = _now() + $CONTROLLER_CLEANUP_TIMEOUT;
    my @pending;
    for my $pid (@$pids) {
        my $reaped = eval { _wait_controller_until( $pid, $deadline ) };
        if ($@) {
            push @errors, $@;
            next;
        }
        push @pending, $pid if !$reaped;
    }

    for my $pid (@pending) {
        local $! = 0;
        my $stopped = CORE::kill 'KILL', $pid;
        push @errors, "stop bounded worker controller $pid: $!\n" if !$stopped && $! != Errno::ESRCH();
    }
    $deadline = _now() + $CONTROLLER_CLEANUP_TIMEOUT;
    for my $pid (@pending) {
        my $reaped = eval { _wait_controller_until( $pid, $deadline ) };
        if ($@) {
            push @errors, $@;
            next;
        }
        push @errors, "bounded worker controller $pid cleanup deadline expired\n" if !$reaped;
    }
    die join q{}, @errors if @errors;
    return;
}

sub _fork_controllers ( $workers, $arguments, $records, $stops ) {
    my @pids;
    for my $index ( 0 .. $#$workers ) {
        my $pid = fork;
        if ( !defined $pid ) {
            my $primary = "fork bounded worker controller: $!\n";
            my $cleaned = eval { _stop_controllers( \@pids, $stops ); 1 };
            my $cleanup = $@;
            die $cleaned ? $primary : "$primary\nworker cleanup: $cleanup";
        }
        _controller( $records->[$index], $arguments->[$index]->@* ) if !$pid;
        push @pids, $pid;
    }
    return \@pids;
}

sub _wait_controllers ( $pids, $records, $record_limit ) {
    my ( @results, @errors );
    for my $index ( 0 .. $#$pids ) {
        my $pid    = $pids->[$index];
        my $waited = waitpid( $pid, 0 );
        my $status = $?;
        if ( $waited != $pid ) {
            push @errors, "wait for bounded worker controller $pid: $!\n";
            next;
        }
        if ($status) {
            push @errors, "bounded worker controller $pid failed with $status\n";
            next;
        }
        my ( $record, $error );
        my $decoded = eval {
            $record = JSON::PP->new->decode( _read_bounded( $records->[$index], $record_limit ) );
            1;
        };
        $error = $@               if !$decoded;
        $error = $record->{error} if $decoded && exists $record->{error};
        if ($error) {
            push @errors, $error;
            next;
        }
        push @results, $record->{result};
    }
    die join q{}, @errors if @errors;
    return \@results;
}

sub _thread_controllers ($arguments) {
    require threads;
    return [ map { threads->create( \&_capture_record, @$_ ) } @$arguments ];
}

sub _join_controllers ($threads) {
    my ( @results, @errors );
    for my $thread (@$threads) {
        my ( $record, $error );
        my $joined = eval {
            $record = $thread->join;
            1;
        };
        $error = $@               if !$joined;
        $error = $thread->error   if !$error && $thread->error;
        $error = $record->{error} if !$error && exists $record->{error};
        if ($error) {
            push @errors, $error;
            next;
        }
        push @results, $record->{result};
    }
    die join q{}, @errors if @errors;
    return \@results;
}

sub _release_and_collect ( $release, $collect ) {
    my ( $results, $primary, $cleanup );
    my $released = eval { $release->(); 1 };
    $primary = $@ if !$released;
    my $collected = eval {
        $results = $collect->();
        1;
    };
    $cleanup = $@                            if !$collected;
    die "$primary\nworker cleanup: $cleanup" if $primary && $cleanup;
    die $primary                             if $primary;
    die $cleanup                             if $cleanup;
    return $results;
}

sub _release_gate ( $workers, $ready, $start, $deadline, $input_limit, $before_release ) {
    while ( grep { !-e $_ } @$ready ) {
        die "worker ready gate deadline expired\n" if _now() >= $deadline;
        Time::HiRes::sleep($INTERVAL);
    }
    $before_release->() if defined $before_release;
    for my $index ( 0 .. $#$workers ) {
        my $input = defined $workers->[$index]{input} ? $workers->[$index]{input} : q{};
        die "worker input exceeds $input_limit bytes\n" if length($input) > $input_limit;
        _publish( $start->[$index], $input );
    }
    return;
}

sub _validate_worker ($worker) {
    Carp::croak("each worker must be a hash\n") if ref $worker ne 'HASH';
    Carp::croak("each worker needs a command\n")
      if ref $worker->{command} ne 'ARRAY' || !@{ $worker->{command} };
    Carp::croak("worker environment must be a hash\n")
      if defined $worker->{environment} && ref $worker->{environment} ne 'HASH';
    Carp::croak("worker input must be a scalar\n") if ref $worker->{input};
    return;
}

sub _validated (%arg) {
    Carp::croak("workers must be a nonempty array\n") if ref $arg{workers} ne 'ARRAY';
    Carp::croak("workers must be a nonempty array\n") if !@{ $arg{workers} };
    _validate_worker($_) for @{ $arg{workers} };
    Carp::croak("a positive output limit is required\n") if !$arg{output_limit} || $arg{output_limit} <= 0;
    Carp::croak("a positive timeout is required\n")      if !_positive_timeout( $arg{timeout} );
    Carp::croak("environment must be a hash\n") if defined $arg{environment} && ref $arg{environment} ne 'HASH';
    Carp::croak("before_release must be code\n")
      if defined $arg{before_release} && ref $arg{before_release} ne 'CODE';
    $arg{cwd}         = Cwd::getcwd()      if !defined $arg{cwd};
    $arg{environment} = {%ENV}             if !defined $arg{environment};
    $arg{input_limit} = $arg{output_limit} if !defined $arg{input_limit};
    Carp::croak("a positive input limit is required\n") if $arg{input_limit} <= 0;

    for my $worker ( @{ $arg{workers} } ) {
        my $input = defined $worker->{input} ? $worker->{input} : q{};
        Carp::croak("worker input exceeds $arg{input_limit} bytes\n") if length($input) > $arg{input_limit};
    }
    return \%arg;
}

sub run_bounded_workers (%given) {
    my $arg       = _validated(%given);
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    my @ready     = map { "$directory/$_.ready" } 0 .. $#{ $arg->{workers} };
    my @start     = map { "$directory/$_.start" } 0 .. $#{ $arg->{workers} };
    my @stop      = map { "$directory/$_.stop" } 0 .. $#{ $arg->{workers} };
    my @record    = map { "$directory/$_.result" } 0 .. $#{ $arg->{workers} };
    my @arguments = map { [ _capture_arguments( $arg->{workers}[$_], $arg, $ready[$_], $start[$_], $stop[$_] ) ] }
      0 .. $#{ $arg->{workers} };
    my $deadline = _now() + $arg->{timeout};

    if ( $^O eq 'MSWin32' ) {
        Carp::croak("bounded worker threads are unavailable\n") if !bounded_workers_available();
        my $threads = _thread_controllers( \@arguments );
        return _release_and_collect(
            sub {
                _release_gate( $arg->{workers}, \@ready, \@start, $deadline, $arg->{input_limit},
                    $arg->{before_release} );
            },
            sub { return _join_controllers($threads) },
        );
    }

    my $pids = _fork_controllers( $arg->{workers}, \@arguments, \@record, \@stop );
    return _release_and_collect(
        sub {
            _release_gate( $arg->{workers}, \@ready, \@start, $deadline, $arg->{input_limit}, $arg->{before_release} );
        },
        sub { return _wait_controllers( $pids, \@record, $arg->{output_limit} * 6 + 8_192 ) },
    );
}

1;
