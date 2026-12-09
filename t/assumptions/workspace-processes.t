use v5.36;
use Test2::V0;
use Fcntl      qw(:flock F_GETFD FD_CLOEXEC);
use File::Temp ();
use POSIX      ();
use lib 't/lib';
use Capability;
my @signals;

BEGIN {
    *CORE::GLOBAL::kill = sub {
        push @signals, [@_];
        return 0;
    };
}
use Test::Mutation::Workspace::Processes;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'workspace leases use inherited POSIX file descriptors' );

my $root  = File::Temp::tempdir( CLEANUP => 1 );
my $lease = "$root/processes";
open my $created, '>', $lease or die $!;
close $created or die $!;

subtest 'the lease survives exec and blocks an exclusive cleanup lock' => sub {
    my $held = Test::Mutation::Workspace::Processes::inherit($lease);
    is fcntl( $held, F_GETFD, 0 ) & FD_CLOEXEC, 0, 'a test retains its descriptor across exec';
    open my $writer, '<', $lease or die $!;
    ok !flock( $writer, LOCK_EX | LOCK_NB ), 'the shared lease prevents removal';
    close $held or die $!;
    ok flock( $writer, LOCK_EX | LOCK_NB ), 'ending the last test permits cleanup';
    close $writer or die $!;
    for
      my $operation ( \&Test::Mutation::Workspace::Processes::inherit, \&Test::Mutation::Workspace::Processes::finish )
    {
        like dies { $operation->( [] ) }, qr/type constraint "Str" [(]in \$_\[0\][)]/,
          'the public boundary requires a path';
    }
    symlink $lease, "$root/link" or die $!;
    like dies { Test::Mutation::Workspace::Processes::inherit("$root/link") }, qr/cannot read/,
      'a link cannot grant a lease';
    {
        my $target_lease = Test::Mutation::Workspace::Processes::inherit($lease);
        my $clock_reads  = 0;
        no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
        local *Time::HiRes::time = sub { return ++$clock_reads };
        ok !Test::Mutation::Workspace::Processes::finish("$root/link"), 'a link to a live lease prevents cleanup';
        is $clock_reads, 0, 'cleanup rejects the link before waiting on its target';
    }
    my $fifo = "$root/pipe";
    POSIX::mkfifo( $fifo, 0600 ) or die "create lease FIFO: $!";
    {
        my $finished;
        local $SIG{ALRM} = sub { die "lease verification blocked opening a FIFO\n" };
        alarm 1;
        my $error = dies { $finished = Test::Mutation::Workspace::Processes::finish($fifo) };
        alarm 0;
        is $error, undef, 'opening a candidate lease cannot wait for a FIFO writer';
        ok !$finished, 'a FIFO cannot identify a lease';
    }
    ok !Test::Mutation::Workspace::Processes::finish($root), 'a directory cannot act as a lease';
    ok !Test::Mutation::Workspace::Processes::finish("$root/gone"),
      'a missing lease cannot prove that cleanup finished';
};

subtest 'the marker records the device and inode of the opened POSIX lease' => sub {
    isa_ok dies { Test::Mutation::Workspace::Processes::marker( [] ) }, ['Error::TypeTiny'],
      'a marker requires an open filehandle';
    open my $file, '<', $lease or die "open lease: $!";
    my ( $device, $inode ) = ( stat $file )[ 0, 1 ];
    my $header = "Test::Mutation workspace\n";
    my $marker = Test::Mutation::Workspace::Processes::marker($file);
    is $marker, "$header$device:$inode\n", 'the marker identifies the opened file';
    ok Test::Mutation::Workspace::Processes::finish( $lease, $marker ), 'the original unlocked lease can finish';
    for my $identity ( [ $device + 1, $inode ], [ $device, $inode + 1 ] ) {
        my $other = $header . join( q{:}, @$identity ) . "\n";
        ok !Test::Mutation::Workspace::Processes::finish( $lease, $other ), 'a different lease cannot finish the run';
    }
    {
        local $^O = 'MSWin32';
        is Test::Mutation::Workspace::Processes::marker($file), $header, 'Windows retains its Job Object marker';
        ok Test::Mutation::Workspace::Processes::finish( $lease,  $header ), 'Windows accepts its original marker';
        ok !Test::Mutation::Workspace::Processes::finish( $lease, $marker ), 'Windows rejects an unrelated marker';
    }
};

subtest 'a process reading the lease stays independent of workspace cleanup' => sub {
    pipe my $ready, my $started or die "pipe: $!";
    pipe my $until, my $finish  or die "pipe: $!";
    my $reader = fork;
    die "fork: $!" unless defined $reader;
    if ( !$reader ) {
        close $ready  or POSIX::_exit(1);
        close $finish or POSIX::_exit(1);
        alarm 30;
        open my $ordinary, '<', $lease or POSIX::_exit(1);
        syswrite( $started, 'R' ) == 1 or POSIX::_exit(1);
        my $count = sysread $until, my $message, 1;
        POSIX::_exit( defined $count && $count == 0 ? 0 : 1 );
    }
    close $started or die "close ready pipe: $!";
    close $until   or die "close finish pipe: $!";
    is sysread( $ready, my $byte, 1 ), 1, 'the other process has the file open';
    my $held = Test::Mutation::Workspace::Processes::inherit($lease);
    ok !Test::Mutation::Workspace::Processes::finish($lease), 'a shared lock keeps the workspace active';
    is \@signals, [], 'finishing the workspace sends no signal to an ordinary reader';
    close $held or die "close lease: $!";
    ok Test::Mutation::Workspace::Processes::finish($lease), 'an ordinary open does not hold the lease';
    close $finish or die "release reader: $!";
    is waitpid( $reader, 0 ), $reader, 'the reader exits on request';
    is $?,                    0,       'the reader completes normally';
};

subtest 'a rename during the lock wait leaves the workspace unconfirmed' => sub {
    for my $entry (qw(missing regular symlink)) {
        my ( $held, $path ) = File::Temp::tempfile( DIR => $root );
        my $marker = Test::Mutation::Workspace::Processes::marker($held);
        flock $held, LOCK_SH or die "hold lease: $!";
        no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
        local *Time::HiRes::sleep = sub ($seconds) {
            return unless defined fileno $held;
            rename $path, "$path.original" or die "move lease: $!";
            if ( $entry eq 'regular' ) {
                open my $replacement, '>', $path or die "open replacement: $!";
                close $replacement or die "close replacement: $!";
            }
            symlink "$path.original", $path or die "link original: $!" if $entry eq 'symlink';
            close $held or die "close original: $!";
        };
        ok !Test::Mutation::Workspace::Processes::finish( $path, $marker ), "a $entry entry cannot certify cleanup";
    }
};

subtest 'cleanup waits for the lock and observes its deadline' => sub {
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    {
        my $clock_reads = 0;
        local *Time::HiRes::time = sub { return ++$clock_reads };
        ok Test::Mutation::Workspace::Processes::finish($lease), 'a free lease can be acquired immediately';
        is $clock_reads, 0, 'the first exclusive lock succeeds before the retry timer starts';
    }
    for my $release ( 0, 1 ) {
        my $held = Test::Mutation::Workspace::Processes::inherit($lease);
        my ( $clock, @sleeps ) = (0);
        local *Time::HiRes::time  = sub { $clock += 0.25; return $clock };
        local *Time::HiRes::sleep = sub ($seconds) {
            push @sleeps, $seconds;
            close $held or die $! if $release;
        };
        is Test::Mutation::Workspace::Processes::finish($lease), $release, 'success requires an exclusive lock';
        ok @sleeps > 0,                  'the driver waits between attempts';
        ok !grep( { $_ <= 0 } @sleeps ), 'each pause yields the processor';
    }
};

done_testing;
