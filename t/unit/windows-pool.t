use v5.36;
use Test2::V0;
use lib 't/lib';
use Capability;
use FixtureProcess qw(observe_exit);
use ManualClock;
use Config      qw(%Config);
use Digest::SHA ();
use Encode      ();
use File::Copy  ();
use File::Temp  ();
use Time::HiRes ();

Capability::need( 'windows-native', $^O eq 'MSWin32', 'Windows job objects require native Windows' );
require Test::Mutation::Pool;

my $dir = File::Temp::tempdir( CLEANUP => 1 );

sub task ( $code, $arguments, %extra ) {
    return {
        command         => [ $^X, '-e', $code, '--', @$arguments ],
        env             => {},
        cwd             => $dir,
        timeout         => 15,
        output_limit    => 2_000_000,
        stop_on_failure => 0,
        %extra,
    };
}

sub run_tasks ( $done, @queue ) {
    my @results;
    Test::Mutation::Pool::run(
        jobs => 2,
        next => sub { return shift @queue },
        done => sub ( $task, $result ) { push @results, $result; $done->($result); return },
    );
    return @results;
}

sub run_one ($task) {
    my ($result) = run_tasks( sub { }, $task );
    return $result;
}

subtest 'streams, arguments, environment, and exit code reach their own task' => sub {
    my $code = <<'PERL';
binmode STDOUT;
binmode STDERR;
print "1..1\nok 1\n";
print STDERR join '|', @ARGV, $ENV{TM_POOL_ADD}, $ENV{TM_POOL_DROP} // 'gone', -f 'cwd.marker', eof(STDIN);
exit 37;
PERL
    open my $marker, '>', "$dir/cwd.marker" or die $!;
    close $marker or die $!;
    local $ENV{TM_POOL_DROP} = 'present';
    my @args = ( q{}, 'a b', 'trailing \\', q{x"y}, q{x&y} );
    my $got  = run_one( task( $code, \@args, env => { TM_POOL_ADD => 'set', tm_pool_drop => undef } ) );
    is $got, hash {
        field output => "1..1\nok 1\n";
        field errors => join q{|}, @args, qw(set gone 1 1);
        field digest => Digest::SHA::sha256_hex("1..1\nok 1\n");
        field exit   => 37;
        field passed => 0;
        etc;
    }, 'the command runs directly with its own inherited streams';
};

subtest 'an unavailable executable reports a failed test and permits the next task' => sub {
    my $lost = task( q{}, [], command => ["$dir/absent.exe"] );
    my @got  = run_tasks( sub { }, $lost, task( 'print "1..1\nok 1\n"', [] ) );
    is [ sort { $a <=> $b } map { $_->{exit} } @got ], [ 0, 127 ], 'both tasks return an exit code';
    my ($failed) = grep { $_->{exit} } @got;
    like $failed->{errors}, qr/absent[.]exe/, 'the error identifies the executable';
};

subtest 'concurrent tasks retain independent byte tails and complete digests' => sub {
    my $code = <<'PERL';
binmode STDOUT;
binmode STDERR;
my ($name) = @ARGV;
for (1 .. 40) {
    print STDOUT "# $name\n" x 2000;
    print STDERR "error $name\n" x 2000;
}
print "1..1\nok 1 - $name\n";
PERL
    my @results = run_tasks( sub { }, map { task( $code, [$_] ) } qw(alpha beta) );
    is scalar @results, 2, 'both concurrent processes completed';
    my @tags;
    for my $got (@results) {
        my ($name) = $got->{output} =~ /ok 1 - (alpha|beta)\n\z/;
        ok defined $name, 'the final TAP line identifies the process';
        next unless defined $name;
        push @tags, $name;
        my $out = ( "# $name\n" x 80_000 ) . "1..1\nok 1 - $name\n";
        my $err = "error $name\n" x 80_000;
        is $got->{passed}, 1,                             'the long output remained valid TAP';
        is $got->{digest}, Digest::SHA::sha256_hex($out), 'the digest includes every stdout byte';
        is Digest::SHA::sha256_hex( $got->{output} ), Digest::SHA::sha256_hex( substr $out, -262_144 ),
          'stdout retains its bounded suffix';
        is Digest::SHA::sha256_hex( $got->{errors} ), Digest::SHA::sha256_hex( substr $err, -262_144 ),
          'stderr retains its own bounded suffix';
    }
    is [ sort @tags ], [qw(alpha beta)], 'each job produced one result';
};

subtest 'relative programs and PATH use the task working directory' => sub {
    mkdir "$dir/tools"                                               or die $!;
    File::Copy::copy( $ENV{COMSPEC}, "$dir/tools/pool-command.exe" ) or die $!;
    for my $program ( 'tools/pool-command.exe', 'pool-command' ) {
        my $task = task( q{}, [], command => [ $program, '/d', '/c', 'exit', '23' ], env => { PATH => 'tools' } );
        is run_one($task)->{exit}, 23, "the task finds $program";
    }
};

subtest 'wide arguments and environment reach a Unicode process' => sub {
    my $ps = "$dir/wide.ps1";
    open my $file, '>', $ps or die $!;
    print {$file} 'param([string]$value)', "\n",
      '[Console]::Write(([int]$value[0]).ToString() + "|" + ([int]$env:TM_WIDE[0]).ToString())';
    close $file or die $!;
    my $shell = "$ENV{SYSTEMROOT}/System32/WindowsPowerShell/v1.0/powershell.exe";
    my $task  = task(
        q{}, [],
        command => [ $shell, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ps, "\x{65E5}" ],
        env     => { TM_WIDE => "\x{672C}" }
    );
    is run_one($task)->{output}, '26085|26412', 'the command line and the environment use UTF-16';
};

subtest 'native path bytes survive alongside Unicode arguments' => sub {
    require Win32;
    return unless Capability::has( 'utf8-code-page', Win32::GetACP() == 65001, 'the fixture uses UTF-8 process bytes' );
    my $bytes = Encode::encode_utf8("\x{65E5}");
    my $cwd   = "$dir/$bytes";
    mkdir $cwd or die "create native working directory: $!";
    my $ps = "$dir/characters.ps1";
    open my $file, '>', $ps or die $!;
    print {$file} <<'POWERSHELL';
param([string]$bytes, [string]$characters)
$cwd = [IO.Path]::GetFileName([Environment]::CurrentDirectory)
[Console]::Write(([int]$bytes[0]).ToString() + '|' + ([int]$characters[0]).ToString() + '|' + ([int]$env:TM_BYTES[0]).ToString() + '|' + ([int]$cwd[0]).ToString())
POWERSHELL
    close $file or die $!;
    my $shell = "$ENV{SYSTEMROOT}/System32/WindowsPowerShell/v1.0/powershell.exe";
    my $task  = task(
        q{}, [],
        command =>
          [ $shell, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ps, $bytes, "\x{672C}" ],
        env => { TM_BYTES => $bytes },
        cwd => $cwd
    );
    my $result = run_one($task);
    is $result->{output}, '26085|26412|26085|26085', 'raw arguments, explicit characters, environment and cwd agree'
      or diag $result->{errors};
};

subtest 'output and TAP stop a running task' => sub {
    my $overflow = run_one( task( '$|=1; print STDERR "x"x1024; sleep 15', [], output_limit => 100 ) );
    is $overflow->{overflowed}, 1, 'standard error counts toward the shared output limit';
    my $failed = run_one( task( '$|=1; print "1..2\nnot ok 1\n"; sleep 15', [], stop_on_failure => 1 ) );
    is [ $failed->@{qw(stopped early timed_out)} ], [ 1, 1, 0 ], 'a failed TAP assertion ends the job';
};

subtest 'a live process retains its completion port cleanup boundary' => sub {
    require Scalar::Util;
    my $selector  = Test::Mutation::Pool::Windows::selector();
    my $weak_port = $selector->{port};
    Scalar::Util::weaken($weak_port);
    my ($process) = $selector->spawn( { command => [ $^X, '-e', 'sleep 5' ], cwd => $dir, env => {} } )->@*;
    undef $selector;
    ok defined $weak_port, 'the live process retains the completion port';
    $process->end_job;
    undef $process;
    ok !defined $weak_port, 'process destruction releases the completion port after native cleanup';
};

subtest 'a terminated job reports without waiting when it holds no process' => sub {
    my $selector = Test::Mutation::Pool::Windows::selector();
    my ($process) = $selector->spawn( { command => [ $^X, '-e', 'sleep 30' ], cwd => $dir, env => {} } )->@*;
    ok !$process->drained, 'a job with a running root holds a process';
    $process->terminate_job;
    my $until = Time::HiRes::time() + 30;
    Time::HiRes::sleep(0.01) while !$process->drained && Time::HiRes::time() <= $until;
    ok $process->drained, 'the terminated job comes to hold no process';
    is $process->exit_code, 1, 'the termination gives the root its exit code';
};

subtest 'a job whose root ended holds the process that the root started until its termination' => sub {
    my $selector  = Test::Mutation::Pool::Windows::selector();
    my $root      = q{system( 1, $^X, '-e', 'sleep 30' ) > 0 or die "spawn: $!"};
    my ($process) = $selector->spawn( { command => [ $^X, '-e', $root ], cwd => $dir, env => {} } )->@*;
    my $until     = Time::HiRes::time() + 30;
    Time::HiRes::sleep(0.01) while !defined $process->exit_code && Time::HiRes::time() <= $until;
    is $process->exit_code, 0, 'the root ends on its own';
    ok !$process->drained, 'the job still holds the process that the root started';
    $process->terminate_job;
    $until = Time::HiRes::time() + 30;
    Time::HiRes::sleep(0.01) while !$process->drained && Time::HiRes::time() <= $until;
    ok $process->drained, 'the termination ends the remaining process';
};

subtest 'Perl interpreter threads own independent selectors' => sub {
    return unless Capability::has( 'perl-threads', $Config{useithreads}, 'Perl interpreter threads are unavailable' );
    require threads;
    my @threads;
    for my $name (qw(alpha beta)) {
        push @threads, threads->create(
            sub {
                my $result = run_one( task( qq{print "1..1\\nok 1 - $name\\n"}, [] ) );
                return [ $name, $result->@{qw(output errors exit passed)} ];
            }
        );
    }
    my @results;
    push @results, $_->join for @threads;
    is [ sort { $a->[0] cmp $b->[0] } @results ],
      [ [ 'alpha', "1..1\r\nok 1 - alpha\r\n", q{}, 0, 1 ], [ 'beta', "1..1\r\nok 1 - beta\r\n", q{}, 0, 1 ], ],
      'each interpreter completes its own process and TAP stream';
};

subtest 'Perl interpreter threads do not share native process ownership' => sub {
    return unless Capability::has( 'perl-threads', $Config{useithreads}, 'Perl interpreter threads are unavailable' );
    require threads;
    require Scalar::Util;
    my $selector     = Test::Mutation::Pool::Windows::selector();
    my ($process)    = $selector->spawn( { command => [ $^X, '-e', 'sleep 5' ], cwd => $dir, env => {} } )->@*;
    my $owns_handles = !grep { !$_->can('CLONE_SKIP') || !$_->CLONE_SKIP } ref( $selector->{port} ), ref($process);
    ok $owns_handles, 'the two native resource classes keep handles in the creating interpreter';

    if ($owns_handles) {
        my $copied = threads->create(
            sub {
                return [ map { Scalar::Util::blessed($_) } $selector->{port}, $process ];
            }
        )->join;
        is $copied, [ undef, undef ], 'a second interpreter receives neither native resource';
    }
    $process->end_job;
};

open my $child_script, '>', "$dir/record-child.pl" or die $!;
print {$child_script} <<'PERL';
%ENV=();
my $name = $ARGV[0];
open my $f, '>', $name or die $!;
print {$f} $$ or die $!;
close $f or die $!;
open my $ready, '>', "$name.ready" or die $!;
close $ready or die $!;
sleep 60;
PERL
close $child_script or die $!;

my $spawn_child = <<'PERL';
use Time::HiRes ();
my ($name, $hold) = @ARGV;
system(1, $^X, 'record-child.pl', $name) > 0 or die "spawn: $!";
my $until = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) + 20;
while (!-e "$name.observed") {
    die "the descendant was not observed\n" if Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) >= $until;
    Time::HiRes::sleep(0.01);
}
$|=1; print "1..1\nok 1\n";
sleep 30 if $hold;
PERL

sub observe_descendant ($file) {
    my $wall  = Test::Mutation::Clock->new;
    my $until = $wall->now + 15;
    while ( !-e "$file.ready" ) {
        die "the descendant did not publish its PID in $file\n" if $wall->now >= $until;
        Time::HiRes::sleep(0.01);
    }
    my $wait = observe_exit($file);
    ok !$wait->(0), 'the descendant is running before the job is released';
    return $wait;
}

sub observed_task ( $file, $hold ) {
    my ( $wait, $result );
    my $clock = ManualClock->new(
        steps => [
            sub ( $clock, @ ) {
                $wait = observe_descendant($file);
                open my $ack, '>', "$file.observed" or die $!;
                close $ack or die $!;
                $clock->move(2) if $hold;
                return 1;
            }
        ]
    );
    my @queue = ( task( $spawn_child, [ $file, $hold ], timeout => 2 ) );
    Test::Mutation::Pool::run(
        jobs  => 1,
        clock => $clock,
        next  => sub { shift @queue },
        done  => sub ( $task, $got ) { $result = $got; return }
    );
    return ( $result, $wait );
}

subtest 'the job reaps a grandchild after normal exit and timeout' => sub {
    my ( $normal, $normal_exit ) = observed_task( "$dir/normal.pid", 0 );
    is $normal->{passed}, 1, 'the root TAP result survives cleanup';
    ok $normal_exit->(1_000), 'the descendant that cleared its environment has exited';
    my ( $timed, $timed_exit ) = observed_task( "$dir/timed.pid", 1 );
    is $timed->{timed_out}, 1, 'the observed job reached its deadline';
    ok $timed_exit->(1_000), 'the timed out job released its descendant';
};

subtest 'a failing completion callback releases the other job' => sub {
    my $marker      = "$dir/other.pid";
    my $until_ready = q{use Time::HiRes (); Time::HiRes::sleep(0.01) until -e "$ARGV[0].ready"; print "1..1\nok 1\n"};
    my $wait;
    like dies {
        run_tasks(
            sub ($result) {
                die "the observer task failed\n" unless $result->{passed};
                $wait = observe_descendant($marker);
                die "completion failed\n";
            },
            task( $spawn_child, [ $marker, 1 ] ),
            task( $until_ready, [$marker] )
        );
    }, qr/completion failed/, 'the exception reaches the caller';
    ok $wait && $wait->(1_000), 'an independent running job also released its descendant';
};

done_testing;
