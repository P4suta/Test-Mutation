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
