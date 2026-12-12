use v5.36;
use Test2::V0;
use Errno        ();
use File::Temp   ();
use POSIX        ();
use Scalar::Util ();
use lib 't/lib';
use Capability;
use TerminalFrame;
use Test::Mutation::Pool::Posix;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX custodian uses fork and local sockets' );

sub complete_command () {
    my $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    return Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) );
}

subtest 'the private custodian normalizes inherited child actions' => sub {
    {
        my $handled = 0;
        local $SIG{CHLD} = sub { $handled++ };
        is complete_command(), { status => 0, requested => 0 }, 'a custom handler cannot consume the custodian child';
        is $handled, 0, 'the held custodian exits during the explicit reap boundary';
    }
    {
        local $SIG{CHLD} = 'IGNORE';
        is complete_command(), { status => 0, requested => 0 }, 'SIG_IGN cannot auto-reap the held custodian';
    }
    {
        Capability::has( 'sa-nocldwait', POSIX->can('SA_NOCLDWAIT'), 'SA_NOCLDWAIT is unavailable' ) or return;
        my $previous = POSIX::SigAction->new;
        my $action   = POSIX::SigAction->new( sub { return }, POSIX::SigSet->new, POSIX::SA_NOCLDWAIT() );
        defined POSIX::sigaction( POSIX::SIGCHLD(), $action, $previous ) or die "install SA_NOCLDWAIT: $!";
        my ( $result, $error );
        $error = dies { $result = complete_command() };
        defined POSIX::sigaction( POSIX::SIGCHLD(), $previous ) or die "restore SIGCHLD: $!";
        is [ $error, $result ], [ undef, { status => 0, requested => 0 } ],
          'SA_NOCLDWAIT cannot auto-reap the held custodian';
    }
};

subtest 'ABORT before START cannot release the command' => sub {
    my $directory = File::Temp::tempdir( CLEANUP => 1 );
    my $marker    = "$directory/command-ran";
    my $primary   = do { local $! = Errno::EACCES(); "$!" };
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_partition_driver = sub {    ## no critic (Variables::ProtectPrivateVars)
        return Test::Mutation::Error::raise( 'pipe-unclosable', reason => $primary );
    };

    my $error = dies {
        Test::Mutation::Pool::Posix::start(
            sub {
                open my $record, '>', $marker or POSIX::_exit(125);
                close $record or POSIX::_exit(125);
                POSIX::_exit(0);
            },
            []
        );
    };

    is $error, object { call id => 'pipe-unclosable'; call message => match qr/\Q$primary\E/ },
      'the driver retains the primary partition failure';
    ok !-e $marker, 'the custodian consumes ABORT without forwarding START';
};

subtest 'a session failure after START reaches the driver as a terminal result' => sub {
    no warnings 'redefine';
    local *Test::Mutation::Pool::Posix::_supervise = sub { die "injected session failure\n" };    ## no critic (Variables::ProtectPrivateVars)
    my $process = Test::Mutation::Pool::Posix::start( sub { POSIX::_exit(0) }, [] );
    my $error   = dies { Test::Mutation::Pool::Posix::finish( TerminalFrame::arrived($process) ) };
    my $reason  = do { local $! = Errno::EIO(); "$!" };

    is $error, object {
        call id      => 'process-wait-failed';
        call message => match qr/\Q$reason\E/;
    }, 'the exact inner reap becomes a typed terminal failure';
};

done_testing;
