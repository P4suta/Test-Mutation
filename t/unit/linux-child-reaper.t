use v5.36;
use Test2::V0;
use Config  qw(%Config);
use English qw(-no_match_vars);
use Errno   ();

my %kernel;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::syscall = sub {
        die "unexpected operating system call\n" unless $kernel{call};
        return $kernel{call}->(@_);
    };
}

use Test::Mutation::Pool::Linux;

local $PROCESS_ID = 3141;

sub with_linux ( $configuration, $files, $code ) {
    local $^O = 'linux';
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::Linux::Config =
      { %Config, ptrsize => 8, longsize => 8, archname => 'x86_64-linux', %$configuration };
    local *Test::Mutation::Pool::Linux::_read_proc = sub ($path) { return $files->{$path} };    ## no critic (Variables::ProtectPrivateVars)
    return $code->();
}

sub proc_files ($children) {
    return { '/proc/self/status' => "Name:\tperl\nNStgid:\t$$\n", "/proc/self/task/$$/children" => $children };
}

sub failure ($error) {
    $OS_ERROR = $error;                                                                         ## no critic (Variables::RequireLocalizedPunctuationVars)
    return -1;
}

subtest 'adoption requires a known ABI, an observable child table and verified kernel support' => sub {
    for my $abi ( [ 'x86_64-linux-thread-multi', 157, 247 ], [ 'aarch64-linux-gnu', 167, 95 ] ) {
        my ( $arch, $prctl, $waitid ) = @$abi;
        my @calls;
        local $kernel{call} = sub {
            push @calls, [ @_[ 0, 1 ] ];
            return failure( Errno::ECHILD() ) if $_[0] == $waitid && $_[1] == 0;
            return 0 if $_[0] == $prctl && $_[1] == 36 && $_[2] == 1;
            if ( $_[0] == $prctl && $_[1] == 37 ) {
                $_[2] = pack 'i', 1;
                return 0;
            }
            die "unexpected kernel request\n";
        };
        ok with_linux( { archname => $arch }, proc_files(q{}), \&Test::Mutation::Pool::Linux::adopt ), "adopt on $arch";
        is \@calls, [ [ $waitid, 0 ], [ $prctl, 36 ], [ $prctl, 37 ] ],
          'probe wait support before enabling and verifying adoption';
    }

    for my $configuration ( { archname => 'riscv64-linux' }, { ptrsize => 4 }, { longsize => 4 } ) {
        ok !with_linux( $configuration, proc_files(q{}), \&Test::Mutation::Pool::Linux::adopt ),
          'reject an unknown or non-LP64 ABI before a system call';
    }
    my $files = proc_files(q{});
    delete $files->{"/proc/self/task/$$/children"};
    ok !with_linux( {}, $files, \&Test::Mutation::Pool::Linux::adopt ), 'missing child table disables adoption';
    {
        local $^O = 'darwin';
        ok !Test::Mutation::Pool::Linux::adopt(), 'no Linux system call on another operating system';
    }
};

subtest 'child enumeration accepts only a complete list in the supervisor namespace' => sub {
    is with_linux( {}, proc_files("42 78 "), \&Test::Mutation::Pool::Linux::children ), [ 42, 78 ],
      'both local children';
    is with_linux( {}, proc_files(q{}), \&Test::Mutation::Pool::Linux::children ), [], 'empty list is a valid snapshot';
    for my $raw ( '42 1', '0 42', '42 -78', '42 2.5', '42 2147483648', '42 +78', "42 $$" ) {
        my $error = dies { with_linux( {}, proc_files($raw), \&Test::Mutation::Pool::Linux::children ) };
        isa_ok $error, 'Test::Mutation::Error';
        is $error->id, 'process-wait-failed', 'reject the entire invalid listing';
    }
    for my $status ( undef, "NStgid:\t8\t$$\n", "NStgid:\t75\n", "NSpid:\t$$\n" ) {
        my $files = proc_files('42');
        $files->{'/proc/self/status'} = $status;
        my $error = dies { with_linux( {}, $files, \&Test::Mutation::Pool::Linux::children ) };
        isa_ok $error, 'Test::Mutation::Error';
        is $error->id, 'process-wait-failed', 'a missing or foreign namespace supplies no child';
    }
};

subtest 'nonconsuming waits distinguish running, exited and absent children' => sub {
    my @reports = (
        [ 1, 42, -Errno::EINTR() ],
        [ 1, 42, 0 ],
        [ 1, 42, 42 ],
        [ 1, 42, 42 ],
        [ 0, 0,  0 ],
        [ 0, 0,  42 ],
        [ 0, 0,  -Errno::ECHILD() ],
        [ 1, 42, -Errno::ECHILD() ],
        [ 1, 42, 83 ],
        [ 0, 0,  -Errno::EPERM() ],
    );
    local $kernel{call} = sub {
        my ( $number, $kind, $pid, $info, $flags, $rusage ) = @_;
        my $report = shift @reports or die "wait request after the final report\n";
        is [ $number, $kind, $pid, $flags, $rusage ], [ 247, @$report[ 0, 1 ], 0x01000005, 0 ],
          'wait only observes exit for the requested scope';
        is $info, "\0" x 128, 'each wait supplies an empty Linux siginfo_t';
        if ( $report->[2] < 0 ) {
            $_[3] = 'x' x 128;
            return failure( -$report->[2] );
        }
        substr $_[3], 16, 4, pack 'l', $report->[2];
        return 0;
    };
    with_linux(
        {},
        proc_files(q{}),
        sub {
            ok !Test::Mutation::Pool::Linux::exited(42),     'an interrupted poll retries and observes a live child';
            ok Test::Mutation::Pool::Linux::exited(42),      'the child exited';
            ok Test::Mutation::Pool::Linux::exited(42),      'observing an exit preserves its wait status';
            ok Test::Mutation::Pool::Linux::has_children(),  'a running child remains';
            ok Test::Mutation::Pool::Linux::has_children(),  'an exited child still needs reaping';
            ok !Test::Mutation::Pool::Linux::has_children(), 'ECHILD establishes that no children remain';
            for my $query (
                sub { Test::Mutation::Pool::Linux::exited(42) },
                sub { Test::Mutation::Pool::Linux::exited(42) },
                \&Test::Mutation::Pool::Linux::has_children
              )
            {
                my $error = dies { $query->() };
                isa_ok $error, 'Test::Mutation::Error';
                is $error->id, 'process-wait-failed',
                  'an unexpected PID, missing child or failed wait has a typed error';
            }
            return;
        }
    );
    is \@reports, [], 'the kernel received every expected query';
};

subtest 'observation refuses invalid identifiers and unsupported ABIs before a kernel call' => sub {
    for my $pid ( -1, 0, 1, 4.3, 2_147_483_648 ) {
        ok dies {
            with_linux( {}, proc_files(q{}), sub { Test::Mutation::Pool::Linux::exited($pid) } )
        }, 'a reserved or out-of-range PID has no specific wait';
    }
    for my $query ( sub { Test::Mutation::Pool::Linux::exited(42) }, \&Test::Mutation::Pool::Linux::has_children ) {
        my $error = dies { with_linux( { archname => 's390x-linux' }, proc_files(q{}), $query ) };
        isa_ok $error, 'Test::Mutation::Error';
        is $error->id, 'process-wait-failed', 'a different ABI cannot issue either wait system call';
    }
};

done_testing;
