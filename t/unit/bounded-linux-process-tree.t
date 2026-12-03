use v5.36;
use Test2::V0;
use English    qw(-no_match_vars);
use Errno      ();
use File::Temp ();
use POSIX      ();

our ( $WAIT_PROBE, $READ_PROBE );

BEGIN {
    no warnings 'redefine';
    *CORE::GLOBAL::waitpid = sub ( $pid, $flags ) {
        return $WAIT_PROBE->( $pid, $flags ) if $WAIT_PROBE;
        return CORE::waitpid( $pid, $flags );
    };
    *CORE::GLOBAL::sysread = sub : prototype(*\$$;$) ( $handle, $buffer, $length, @offset ) {
        return $READ_PROBE->( $handle, $buffer, $length, @offset ) if $READ_PROBE;
        return @offset
          ? CORE::sysread( $handle, $$buffer, $length, $offset[0] )
          : CORE::sysread( $handle, $$buffer, $length );
    };
}

use lib 't/lib';
use BoundedLinuxProcessTree ();

sub spawn_sleepers ($count) {
    my @children;
    my $spawned = eval {
        for ( 1 .. $count ) {
            my $child = fork;
            die "fork cleanup child: $!\n" if !defined $child;
            if ( !$child ) {
                close STDOUT;
                close STDERR;
                sleep 30;
                POSIX::_exit(0);
            }
            push @children, $child;
        }
        1;
    };
    if ( !$spawned ) {
        my $error = $@;
        CORE::kill 'KILL', $_ for @children;
        waitpid $_, 0 for @children;
        die $error;
    }
    return @children;
}

sub reap_sleepers (@children) {
    CORE::kill 'KILL', $_ for grep { CORE::kill 0, $_ } @children;
    waitpid $_, 0 for @children;
    return;
}

sub with_clock ( $readings, $code ) {
    my $last = $readings->[-1];
    no warnings 'redefine';
    local *Time::HiRes::clock_gettime = sub { return @$readings ? shift @$readings : $last };
    return $code->();
}

subtest 'the cleanup deadline bounds every reap attempt' => sub {
    for my $case (
        [ 'an exited child', sub { return 42 } ],
        [
            'an interrupted wait',
            sub {
                $OS_ERROR = Errno::EINTR();    ## no critic (Variables::RequireLocalizedPunctuationVars)
                return -1;
            }
        ],
      )
    {
        my ( $name, $result ) = @$case;
        my $calls = 0;
        local $WAIT_PROBE = sub {
            die "wait escaped cleanup deadline\n" if ++$calls > 1;
            return $result->();
        };
        my @readings = ( 0, 2 );
        my $error    = with_clock(
            \@readings,
            sub {
                return dies { BoundedLinuxProcessTree->can('_reap_exited')->(1) };
            }
        );
        like $error, qr/capture descendant cleanup deadline expired/, "$name reaches the cleanup deadline";
        is $calls, 1, 'the expired cleanup performs no later wait';
    }
};

subtest 'the cleanup deadline bounds every interrupted procfs read' => sub {
    my $file  = File::Temp->new;
    my $calls = 0;
    local $READ_PROBE = sub {
        die "read escaped cleanup deadline\n" if ++$calls > 1;
        $OS_ERROR = Errno::EINTR();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    };
    my @readings = ( 0, 2 );
    my $error    = with_clock(
        \@readings,
        sub {
            return dies { BoundedLinuxProcessTree->can('_read_proc')->( $file->filename, 1 ) };
        }
    );
    like $error, qr/capture descendant cleanup deadline expired/, 'an interrupted read reaches the cleanup deadline';
    is $calls, 1, 'the expired cleanup performs no later procfs read';
};

subtest 'the cleanup deadline covers every child-table entry' => sub {
    my @tables = ( "NStgid:\t$$\n", '42 43 ' );
    my @deadlines;
    no warnings 'redefine';
    local *BoundedLinuxProcessTree::_read_proc = sub {    ## no critic (Variables::ProtectPrivateVars)
        my ( undef, $deadline ) = @_;
        push @deadlines, $deadline;
        return shift @tables;
    };
    my @readings = ( 0, 2 );
    my $error    = with_clock(
        \@readings,
        sub {
            return dies { BoundedLinuxProcessTree->can('_children')->(1) };
        }
    );
    like $error, qr/capture descendant cleanup deadline expired/, 'a long child table reaches the cleanup deadline';
    is \@deadlines, [ 1, 1 ], 'both procfs reads share the cleanup deadline';
};

subtest 'descendant cleanup reports every delivered signal' => sub {
    my @children = spawn_sleepers(2);

    my @reaped = ( 0, 1 );
    my ( $signals, $error );
    {
        no warnings 'redefine';
        local *BoundedLinuxProcessTree::_reap_exited = sub { return shift @reaped };    ## no critic (Variables::ProtectPrivateVars)
        local *BoundedLinuxProcessTree::_children    = sub { return [@children] };      ## no critic (Variables::ProtectPrivateVars)
        $signals = eval {
            return BoundedLinuxProcessTree::reap_descendants_until(
                Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + 1 );
        };
        $error = $@;
    }
    reap_sleepers(@children);
    is $error,   q{}, 'the controlled cleanup completes';
    is $signals, 2,   'the result counts every descendant cleanup signal';
};

subtest 'descendant cleanup preserves delivered signals across a retry' => sub {
    my ($child) = spawn_sleepers(1);
    my $signals = 0;
    my $reaps   = 0;
    my $error;
    {
        no warnings 'redefine';
        local *BoundedLinuxProcessTree::_reap_exited = sub {    ## no critic (Variables::ProtectPrivateVars)
            return 0 if !$reaps++;
            die "transient descendant observation failure\n";
        };
        local *BoundedLinuxProcessTree::_children = sub { return [$child] };    ## no critic (Variables::ProtectPrivateVars)
        $error = dies {
            BoundedLinuxProcessTree::reap_descendants_until(
                Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + 1, \$signals );
        };
    }
    like $error, qr/transient descendant observation failure/, 'the first attempt exposes its observation failure';
    is $signals, 1, 'the successful signal request survives the failed attempt';
    {
        no warnings 'redefine';
        local *BoundedLinuxProcessTree::_reap_exited = sub { return 1 };        ## no critic (Variables::ProtectPrivateVars)
        is BoundedLinuxProcessTree::reap_descendants_until(
            Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + 1, \$signals
          ),
          1, 'the successful retry returns the accumulated signal requests';
    }
    reap_sleepers($child);
};

subtest 'an already drained tree reports no cleanup signal' => sub {
    no warnings 'redefine';
    local *BoundedLinuxProcessTree::_reap_exited = sub { return 1 };    ## no critic (Variables::ProtectPrivateVars)
    is BoundedLinuxProcessTree::reap_descendants_until(
        Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) + 1 ),
      0, 'a tree without descendants needs no cleanup intervention';
};

done_testing;
