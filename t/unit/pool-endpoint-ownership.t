use v5.36;
use lib 'lib';
use Scalar::Util ();
use Test2::V0;
use Test::Mutation::Pool;

sub Local::EndpointSelector::remove ( $self, $handle ) {
    push $self->{removed}->@*, Scalar::Util::refaddr($handle);
    return;
}

sub Local::EndpointSelector::add ( $self, $handle ) {
    push $self->{added}->@*, Scalar::Util::refaddr($handle);
    return;
}

sub Local::WindowsObservationOwner::release_observation ( $self, $job ) {
    push $self->{released}->@*, $job;
    return;
}

sub Local::WindowsExitJob::exit_code ($self) {
    return $self->{exit};
}

sub Local::WindowsExitJob::terminate_job ($self) {
    $self->{ended}++;
    return;
}

sub Local::EndpointClock::now ($self) {
    return $self->{now};
}

subtest 'endpoint ownership follows handle identity instead of a reusable descriptor number' => sub {
    pipe my $read, my $write or die "pipe: $!";
    open my $alias, '<&=', fileno $read or die "alias descriptor: $!";    ## no critic (InputOutput::RequireBriefOpen)
    is fileno($alias), fileno($read), 'the fixture exposes two handles for one descriptor number';
    my $slot = { handles => { output => $read } };
    my $pool = {
        slots  => { task                         => $slot },
        owners => { Scalar::Util::refaddr($read) => [ $slot, 'output' ] },
    };
    my $owner = Test::Mutation::Pool->can('_owner');

    is [ $owner->( $pool, $read ) ],  [ $slot, 'output' ], 'the registered handle owns its endpoint';
    is [ $owner->( $pool, $alias ) ], [],                  'an alias with the same descriptor owns nothing';
    close $write or die "close writer: $!";
};

subtest 'one registered endpoint has exactly one slot owner' => sub {
    my $register = Test::Mutation::Pool->can('_register_endpoints');
    ok $register, 'the pool exposes its endpoint registration boundary';
    return unless $register;

    pipe my $read, my $write or die "pipe: $!";
    my $selector          = bless { added => [], removed => [] }, 'Local::EndpointSelector';
    my $original_owner    = { handles => { output => $read } };
    my $conflicting_owner = { handles => { errors => $read } };
    my $pool              = { select  => $selector, owners => {} };
    $register->( $pool, $original_owner );

    is $selector->{added}, [ Scalar::Util::refaddr($read) ], 'the selector observes the registered identity';
    is dies { $register->( $pool, $conflicting_owner ) }, object { call id => 'process-unstartable' },
      'a second slot cannot claim the registered identity';
    is $pool->{owners}{ Scalar::Util::refaddr($read) }, [ $original_owner, 'output' ],
      'the original owner remains authoritative';
    close $read  or die "close reader: $!";
    close $write or die "close writer: $!";
};

subtest 'closing POSIX streams releases every selector identity' => sub {
    pipe my $output, my $output_writer or die "output pipe: $!";
    pipe my $errors, my $errors_writer or die "errors pipe: $!";
    my $slot     = { handles => { output => $output, errors => $errors } };
    my $selector = bless { removed => [] }, 'Local::EndpointSelector';
    my $pool     = {
        windows => undef,
        select  => $selector,
        owners  => {
            Scalar::Util::refaddr($output) => [ $slot, 'output' ],
            Scalar::Util::refaddr($errors) => [ $slot, 'errors' ],
        },
    };

    Test::Mutation::Pool->can('_close_streams')->( $pool, $slot );

    is $pool->{owners}, {}, 'no closed endpoint retains an owner';
    is [ sort { $a <=> $b } $selector->{removed}->@* ],
      [ sort { $a  <=> $b } map { Scalar::Util::refaddr($_) } ( $output, $errors ) ],
      'each registered identity leaves the selector';
    ok !Scalar::Util::openhandle($output), 'the output handle is closed';
    ok !Scalar::Util::openhandle($errors), 'the errors handle is closed';
    close $output_writer or die "close output writer: $!";
    close $errors_writer or die "close errors writer: $!";
};

subtest 'closing Windows streams releases the pinned observation owner' => sub {
    my $job     = bless {}, 'Local::WindowsJob';
    my $windows = bless { streams => 2, released => [] }, 'Local::WindowsObservationOwner';
    my $pool    = { windows => $windows };
    my $slot    = { job     => $job, open => 2 };

    Test::Mutation::Pool->can('_close_streams')->( $pool, $slot );

    is $windows->{released}, [$job], 'the observation owner is released once';
    is $windows->{streams},  0,      'the released streams leave the global count';
    ok !exists $slot->{job}, 'the released observation cannot be reused';
};

subtest 'Windows process observation ends exactly once after exit' => sub {
    my $reaped = Test::Mutation::Pool->can('_reaped');
    is $reaped->( {}, 20 ), 0, 'a POSIX slot has no Windows exit to observe';

    my $running = bless { exit => undef, ended => 0 }, 'Local::WindowsExitJob';
    is $reaped->( { job => $running }, 20 ), 0, 'a running Windows process remains active';
    is $running->{ended},                    0, 'the running process remains under observation';

    my $exited = bless { exit => 7, ended => 0 }, 'Local::WindowsExitJob';
    my $slot   = { job => $exited };
    is $reaped->( $slot, 20 ), 1,      'an exited Windows process completes the slot';
    is $slot->{status},        7 << 8, 'the native exit code becomes a wait status';
    is $slot->{ended},         20,     'the observation instant is retained';
    is $exited->{ended},       1,      'the job of the exited process is terminated exactly once';
};

subtest 'terminal collection releases ownership before recording a result' => sub {
    my $collect = Test::Mutation::Pool->can('_collect');

    for my $requested ( 0, 1 ) {
        pipe my $control, my $writer or die "control pipe: $!";
        my $selector = bless { removed => [] }, 'Local::EndpointSelector';
        my $slot     = {
            handles => { control => $control },
            process => {},
            cause   => 'timed_out',
        };
        my $pool = {
            clock   => bless( { now => 31 }, 'Local::EndpointClock' ),
            select  => $selector,
            owners  => { Scalar::Util::refaddr($control) => [ $slot, 'control' ] },
            windows => undef,
        };

        no warnings 'redefine';                                                                                   ## no critic (TestingAndDebugging::ProhibitNoWarnings)
        local *Test::Mutation::Pool::Posix::finish = sub { return { status => 23, requested => $requested } };    ## no critic (Variables::ProtectPrivateVars)
        $collect->( $pool, $slot );

        is $pool->{owners}, {}, "requested=$requested releases the control owner";
        is $selector->{removed}, [ Scalar::Util::refaddr($control) ],
          "requested=$requested removes the control endpoint from the selector";
        is $slot->{collecting}, 1,  "requested=$requested marks terminal collection";
        is $slot->{status},     23, "requested=$requested retains the terminal status";
        is $slot->{ended},      31, "requested=$requested retains the collection instant";
        is exists $slot->{timed_out} ? 1 : 0, $requested,
          "requested=$requested records the cause only when the supervisor acted on it";
        close $control or die "close control: $!";
        close $writer  or die "close writer: $!";
    }
};

subtest 'stream completion has finite state transitions' => sub {
    my $finished = Test::Mutation::Pool->can('_finished');

    is $finished->( { open => 0 },              100 ), 0, 'a slot without terminal status remains active';
    is $finished->( { status => 0, open => 0 }, 10 ),  1, 'closed streams finish immediately after terminal status';
    is $finished->( { status => 0, open => 1, ended => 10 }, 10 ), 0, 'an open stream remains in its drain interval';
    is $finished->( { status => 0, open => 1, ended => 10 }, 100 ), 1,
      'an open stream finishes after its drain interval';
};

subtest 'the driver wake channel remains owned by external signal delivery' => sub {
    pipe my $wake, my $woken or die "wake pipe: $!";
    my $handler = sub { return };
    my $seen    = undef;
    local $SIG{CHLD} = $handler;
    my $value =
      Test::Mutation::Pool->can('_watch')->( undef, $woken, sub { $seen = $SIG{CHLD}; return 7 }, sub { return }, );

    is $value,                       7,                               'the watched work returns its value';
    is Scalar::Util::refaddr($seen), Scalar::Util::refaddr($handler), 'the driver does not claim child observation';
    close $wake  or die "close wake reader: $!";
    close $woken or die "close wake writer: $!";
};

done_testing;
