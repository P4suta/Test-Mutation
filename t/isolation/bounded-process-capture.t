use strict;
use warnings;
use Errno      ();
use File::Temp ();
use POSIX      ();
use Test::More;
use Time::HiRes ();
use lib 't/lib';
use BoundedProcessCapture qw(capture_owned_process);
use Capability;

Capability::need(
    'private-pid-namespace',
    $ENV{TEST_MUTATION_CAPTURE_ISOLATED},
    'capture isolation needs a private PID namespace'
);

my $test_process = $$;
my %direct_children;

sub positive_pid {
    my ( $pid, $source ) = @_;
    die "$source did not contain a process identifier\n" if !defined $pid;
    chomp $pid;
    die "$source did not contain a positive process identifier\n"
      if $pid !~ /\A[1-9][0-9]*\z/ || $pid > POSIX::INT_MAX();
    return 0 + $pid;
}

sub remember_direct_child {
    my ($pid) = @_;
    $pid = positive_pid( $pid, 'direct child' );
    $direct_children{$pid} = 1;
    return $pid;
}

sub reap_direct_child {
    my ($pid) = @_;
    while (1) {
        my $waited = waitpid $pid, 0;
        next if $waited < 0 && $! == Errno::EINTR();
        delete $direct_children{$pid};
        return $waited;
    }
    return;
}

END {
    if ( $$ == $test_process ) {
        for my $pid ( keys %direct_children ) {
            CORE::kill 'KILL', $pid if CORE::kill 0, $pid;
            reap_direct_child($pid);
        }
    }
}

my $marker    = File::Temp->new;
my $unrelated = fork;
die "fork unrelated child: $!\n" if !defined $unrelated;
if ( !$unrelated ) {
    Time::HiRes::sleep(30);
    exit 0;
}
$unrelated = remember_direct_child($unrelated);

my $result = capture_owned_process(
    output_limit => 4096,
    timeout      => 2,
    code         => sub {
        my $descendant = fork;
        die "fork captured descendant: $!\n" if !defined $descendant;
        if ( !$descendant ) {
            Time::HiRes::sleep(30);
            exit 0;
        }
        open my $record, '>', $marker->filename or die "write descendant marker: $!\n";
        print {$record} $descendant or die "record descendant: $!\n";
        close $record               or die "close descendant marker: $!\n";
        while (1) {
            syswrite STDERR, 'warning' x 1024;
        }
    },
);

is $result->{overflowed},       1,    'overflow stops the captured process group';
is length( $result->{stderr} ), 4096, 'the shared capture retains only its configured limit';
is $result->{signal},           9,    'the captured root receives SIGKILL';
cmp_ok $result->{descendant_cleanup_signals}, '>=', 1,
  'the capture reports descendant cleanup performed outside the root process';

open my $record, '<', $marker->filename or die "read descendant marker: $!\n";
my $descendant = readline $record;
close $record or die "close descendant marker: $!\n";
$descendant = positive_pid( $descendant, 'descendant marker' );

for ( 1 .. 100 ) {
    last if !kill 0, $descendant;
    Time::HiRes::sleep(0.01);
}
ok !kill( 0, $descendant ), 'the owned group stop reaches a captured descendant';
ok kill( 0,  $unrelated ),  'the owned group stop leaves an unrelated child alive';

kill 'KILL', $unrelated;
reap_direct_child($unrelated);

subtest 'output overflow stops a descendant that created another session' => sub {
    my $detached = File::Temp->new;
    my $overflow = capture_owned_process(
        output_limit => 4096,
        timeout      => 2,
        code         => sub {
            my $child = fork;
            die "fork detached session: $!\n" if !defined $child;
            if ( !$child ) {
                my $session = POSIX::setsid();
                POSIX::_exit(126) if !defined $session || $session != $$;
                open my $record, '>', $detached->filename or POSIX::_exit(126);
                print {$record} $$ or POSIX::_exit(126);
                close $record      or POSIX::_exit(126);
                close STDOUT;
                close STDERR;
                Time::HiRes::sleep(30);
                POSIX::_exit(0);
            }
            for ( 1 .. 200 ) {
                last if -s $detached->filename;
                Time::HiRes::sleep(0.01);
            }
            die "detached session did not start\n" if !-s $detached->filename;
            syswrite STDERR, 'overflow' x 1024;
            return 0;
        },
    );
    is $overflow->{overflowed}, 1, 'the detached-session case reaches bounded cleanup';
    open my $record, '<', $detached->filename or die "read detached session marker: $!\n";
    my $pid = readline $record;
    close $record or die "close detached session marker: $!\n";
    $pid = positive_pid( $pid, 'detached session marker' );
    for ( 1 .. 100 ) {
        last if !kill 0, $pid;
        Time::HiRes::sleep(0.01);
    }
    ok !kill( 0, $pid ), 'bounded cleanup reaches the descendant outside the original process group';
    kill 'KILL', $pid if kill 0, $pid;
};

my $interrupted = File::Temp->new;
my $supervisor  = fork;
die "fork interrupted supervisor: $!\n" if !defined $supervisor;
if ( !$supervisor ) {
    local $SIG{TERM} = sub { exit 143 };
    capture_owned_process(
        output_limit => 4096,
        timeout      => 20,
        code         => sub {
            my $interrupted_descendant = fork;
            die "fork interrupted descendant: $!\n" if !defined $interrupted_descendant;
            if ( !$interrupted_descendant ) {
                Time::HiRes::sleep(30);
                exit 0;
            }
            open my $record, '>', $interrupted->filename or die "write interrupted marker: $!\n";
            print {$record} "$$\n$interrupted_descendant\n" or die "record interrupted processes: $!\n";
            close $record                                   or die "close interrupted marker: $!\n";
            Time::HiRes::sleep(30);
            return 0;
        },
    );
    exit 0;
}
$supervisor = remember_direct_child($supervisor);

my @interrupted;
for ( 1 .. 200 ) {
    open my $record, '<', $interrupted->filename or die "read interrupted marker: $!\n";
    @interrupted = <$record>;
    close $record or die "close interrupted marker: $!\n";
    chomp @interrupted;
    last if @interrupted == 2;
    Time::HiRes::sleep(0.01);
}
is scalar @interrupted, 2, 'the interrupted capture records its root and descendant';
if ( @interrupted == 2 ) {
    @interrupted = map { positive_pid( $_, 'interrupted capture marker' ) } @interrupted;
}
else {
    @interrupted = ();
}
kill 'TERM', $supervisor;
reap_direct_child($supervisor);

for ( 1 .. 100 ) {
    last if !grep { kill 0, $_ } @interrupted;
    Time::HiRes::sleep(0.01);
}
ok !grep( { kill 0, $_ } @interrupted ), 'an interrupted capture stops its owned process group';
kill 'KILL', -$interrupted[0] if grep { kill 0, $_ } @interrupted;

my $orphaned = File::Temp->new;
my ( $detached, $detached_error );
{
    local $SIG{ALRM} = sub { die "descendant capture stalled\n" };
    my $reap_descendants = \&BoundedProcessCapture::reap_descendants_until;
    my $attempt          = 0;
    no warnings 'redefine';
    local *BoundedProcessCapture::reap_descendants_until = sub {    ## no critic (Variables::ProtectPrivateVars)
        die "observe captured descendants\n" if !$attempt++;
        return $reap_descendants->(@_);
    };
    alarm 3;
    $detached = eval {
        capture_owned_process(
            output_limit => 4096,
            timeout      => 0.1,
            code         => sub {
                my $detached_child = fork;
                die "fork detached descendant: $!\n" if !defined $detached_child;
                if ( !$detached_child ) {
                    Time::HiRes::sleep(30);
                    exit 0;
                }
                open my $record, '>', $orphaned->filename or die "write detached marker: $!\n";
                print {$record} "$$\n$detached_child\n" or die "record detached processes: $!\n";
                close $record                           or die "close detached marker: $!\n";
                return 23;
            },
        );
    };
    $detached_error = $@;
    alarm 0;
}
is $detached_error, q{}, 'a completed root cannot leave capture blocked on a descendant';
my @detached_processes;
if ( open my $record, '<', $orphaned->filename ) {
    @detached_processes = <$record>;
    close $record or die "close detached record: $!\n";
    chomp @detached_processes;
}
is scalar @detached_processes, 2, 'the completed root records its descendant';
if ( @detached_processes == 2 ) {
    @detached_processes = map { positive_pid( $_, 'completed capture marker' ) } @detached_processes;
}
else {
    @detached_processes = ();
}
if ($detached) {
    is_deeply [ $detached->@{qw(exit signal timed_out)} ], [ 23, 0, 0 ],
      'descendant cleanup preserves the completed root status';
    is_deeply $detached->{cleanup_errors}, ['capture descendant observation failed before a successful retry'],
      'the completed retry reports its first cleanup failure category';
    cmp_ok $detached->{descendant_cleanup_signals}, '>=', 1,
      'the retry preserves every successful descendant cleanup request';
}
for ( 1 .. 100 ) {
    last if !grep { kill 0, $_ } @detached_processes;
    Time::HiRes::sleep(0.01);
}
ok !grep( { kill 0, $_ } @detached_processes ), 'the lifetime token retains authority over root descendants';
kill 'KILL', -$detached_processes[0] if @detached_processes && grep { kill 0, $_ } @detached_processes;

my $silent    = File::Temp->new;
my $completed = capture_owned_process(
    output_limit => 4096,
    timeout      => 2,
    code         => sub {
        my $silent_child = fork;
        die "fork silent descendant: $!\n" if !defined $silent_child;
        if ( !$silent_child ) {
            close STDOUT;
            close STDERR;
            Time::HiRes::sleep(30);
            exit 0;
        }
        open my $record, '>', $silent->filename or die "write silent marker: $!\n";
        print {$record} $silent_child or die "record silent descendant: $!\n";
        close $record                 or die "close silent marker: $!\n";
        return 24;
    },
);
is_deeply [ $completed->@{qw(exit signal timed_out)} ], [ 24, 0, 0 ],
  'normal root completion preserves its status while cleaning descendants';
open my $silent_record, '<', $silent->filename or die "read silent marker: $!\n";
my $silent_descendant = readline $silent_record;
close $silent_record or die "close silent record: $!\n";
$silent_descendant = positive_pid( $silent_descendant, 'silent descendant marker' );
for ( 1 .. 100 ) {
    last if !kill 0, $silent_descendant;
    Time::HiRes::sleep(0.01);
}
ok !kill( 0, $silent_descendant ), 'root completion stops descendants that closed captured streams';
kill 'KILL', $silent_descendant if kill 0, $silent_descendant;

for my $after_handshake ( 0, 1 ) {
    my $starting           = File::Temp->new;
    my $startup_supervisor = fork;
    die "fork startup supervisor: $!\n" if !defined $startup_supervisor;
    if ( !$startup_supervisor ) {
        local $SIG{TERM} = sub { exit 143 };
        my $confirm = BoundedProcessCapture->can('_confirm_owned');
        no warnings 'redefine';
        local *BoundedProcessCapture::_confirm_owned = sub {    ## no critic (Variables::ProtectPrivateVars)
            my ( $ready, $capture, $deadline ) = @_;
            $confirm->( $ready, $capture, $deadline ) if $after_handshake;
            open my $record, '>', $starting->filename or die "write startup interrupt marker: $!\n";
            print {$record} $capture->{pid} or die "record startup interrupt child: $!\n";
            close $record                   or die "close startup interrupt marker: $!\n";
            Time::HiRes::sleep(30);
            return 1;
        };
        capture_owned_process(
            output_limit => 4096,
            timeout      => 20,
            code         => sub {
                Time::HiRes::sleep(30);
                return 0;
            },
        );
        exit 0;
    }
    $startup_supervisor = remember_direct_child($startup_supervisor);

    my $starting_pid;
    for ( 1 .. 200 ) {
        if ( -s $starting->filename ) {
            open my $record, '<', $starting->filename or die "read startup interrupt marker: $!\n";
            $starting_pid = readline $record;
            close $record or die "close startup interrupt record: $!\n";
            last;
        }
        Time::HiRes::sleep(0.01);
    }
    ok defined $starting_pid, 'the startup interrupt observes the forked child';
    $starting_pid = positive_pid( $starting_pid, 'startup interrupt marker' ) if defined $starting_pid;
    kill 'TERM', $startup_supervisor;
    reap_direct_child($startup_supervisor);
    for ( 1 .. 100 ) {
        last if !defined $starting_pid || !kill 0, $starting_pid;
        Time::HiRes::sleep(0.01);
    }
    ok !defined $starting_pid || !kill( 0, $starting_pid ), 'an interrupted startup reaps its forked child';
    kill 'KILL', -$starting_pid if defined $starting_pid && kill 0, $starting_pid;
}

done_testing;
