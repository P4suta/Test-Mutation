use v5.36;
use Test2::V0;
use Cwd        ();
use File::Copy ();
use File::Temp ();
use lib 't/lib';
use BoundedCommandCapture qw(capture_command);

# The harness loads NoVanishedSharedTemporaries into each test process.
# A path that File::Temp registered in the shared temporary directory must stay until File::Temp removes it.

my $helper = Cwd::abs_path('t/lib');
my $root   = File::Temp::tempdir( CLEANUP => 1 );

sub run_test_process ( $code, %environment ) {
    my $shared = File::Temp::tempdir( DIR => $root );
    my $result = capture_command(
        command      => [ $^X, "-I$helper", '-MNoVanishedSharedTemporaries', '-e', $code ],
        cwd          => Cwd::getcwd(),
        environment  => { HARNESS_PERL_SWITCHES => undef, TMPDIR => $shared, %environment },
        output_limit => 64 * 1024,
        timeout      => 30,
    );
    return { %$result, shared => Cwd::abs_path($shared) };
}

# Windows spells the separator either way, so the comparison uses one spelling.
sub reports ( $result, $kind ) {
    my $shared = $result->{shared} =~ tr{\\}{/}r;
    my $line =
      qr/^# A temporary path in the shared directory vanished before File::Temp removed it: \Q$shared\E\/\S+ \(\Q$kind\E\)$/m;
    return $result->{stderr} =~ tr{\\}{/}r =~ $line;
}

# Windows can't remove an open file, so each case closes its handle first.
my $remove_file = q{close $file or die "close: $!"; unlink $file->filename or die "unlink: $!";};
my %vanishing   = (
    'tempdir'  => q{my $path = File::Temp::tempdir( CLEANUP => 1 ); rmdir $path or die "rmdir: $!";},
    'tempfile' =>
      q{my ( $fh, $path ) = File::Temp::tempfile( UNLINK => 1 ); close $fh or die "close: $!"; unlink $path or die "unlink: $!";},
    'File::Temp object'    => qq{my \$file = File::Temp->new; $remove_file undef \$file;},
    'File::Temp directory' => q{my $dir = File::Temp->newdir; rmdir $dir->dirname or die "rmdir: $!"; undef $dir;},
);
for my $kind ( sort keys %vanishing ) {
    subtest "a $kind path that vanishes in the shared directory fails the test process" => sub {
        my $result = run_test_process("use File::Temp (); $vanishing{$kind} print qq{ran\\n};");
        is $result->{exit},   255,     'the process fails';
        is $result->{stdout}, "ran\n", 'the test body ran to its end';
        ok reports( $result, $kind ), 'the log names the vanished path' or diag $result->{stderr};
        like $result->{stderr}, qr/^# Point TMPDIR at a temporary root that the test owns[.]$/m,
          'the log names the remedy';
    };
}

subtest 'an object that is still alive at exit is checked' => sub {
    my $result = run_test_process(qq{use File::Temp (); our \$file = File::Temp->new; $remove_file});
    is $result->{exit}, 255, 'the process fails';
    ok reports( $result, 'File::Temp object' ), 'the log names the vanished path' or diag $result->{stderr};
};

subtest 'a removal under a root that the test owns passes' => sub {
    my $result = run_test_process(
        qq{use File::Temp (); my \$own = File::Temp::tempdir( CLEANUP => 1 ); my \$path = File::Temp::tempdir( DIR => \$own, CLEANUP => 1 ); rmdir \$path or die "rmdir: \$!"; my \$file = File::Temp->new( DIR => \$own ); $remove_file undef \$file;}
    );
    is [ $result->@{qw(exit stderr)} ], [ 0, q{} ], 'paths below the shared directory stay outside the audit';
};

subtest 'File::Temp still removes the paths that stay' => sub {
    my $result = run_test_process(
        q{use File::Temp (); print File::Temp::tempdir( CLEANUP => 1 ), qq{\n}; our $file = File::Temp->new; print $file->filename, qq{\n};}
    );
    is [ $result->@{qw(exit stderr)} ], [ 0, q{} ], 'the process passes';
    my @paths = split /\n/, $result->{stdout};
    is scalar @paths, 2, 'the process printed both paths';
    ok !-e $_, "File::Temp removed $_" for @paths;
};

subtest 'an explicit File::Temp cleanup leaves no vanished path' => sub {
    my $result = run_test_process(q{use File::Temp (); File::Temp::tempdir( CLEANUP => 1 ); File::Temp::cleanup();});
    is [ $result->@{qw(exit stderr)} ], [ 0, q{} ], 'File::Temp removed its own path';
};

subtest 'a path that vanishes before an explicit cleanup fails the test process' => sub {
    my $result = run_test_process(
        q{use File::Temp (); my $path = File::Temp::tempdir( CLEANUP => 1 ); rmdir $path or die "rmdir: $!"; File::Temp::cleanup();}
    );
    is $result->{exit}, 255, 'the process fails';
    ok reports( $result, 'tempdir' ), 'the log names the vanished path' or diag $result->{stderr};
};

subtest 'a failing test keeps its own exit status' => sub {
    my $result =
      run_test_process(q{use File::Temp (); my $path = File::Temp::tempdir( CLEANUP => 1 ); rmdir $path; exit 3;});
    is $result->{exit}, 3, 'the earlier failure stays the reported status';
};

subtest 'a forked child leaves the audit to the test process' => sub {
    my $result = run_test_process(
        q{use File::Temp (); my $path = File::Temp::tempdir( CLEANUP => 1 ); my $pid = fork; die "fork: $!" if !defined $pid; if (!$pid) { rmdir $path; exit 0 } waitpid $pid, 0; print $? >> 8, qq{\n};}
    );
    is $result->{stdout}, "0\n", 'the child exits as it chose';
    is $result->{exit},   255,   'the test process reports the path that its child removed';
    ok reports( $result, 'tempdir' ), 'the log names the vanished path' or diag $result->{stderr};
};

subtest 'processes that the test starts run without the audit' => sub {
    my $own = run_test_process(
        q{print defined $ENV{HARNESS_PERL_SWITCHES} ? "kept\n" : "removed\n"},
        HARNESS_PERL_SWITCHES => "-Mlib=$helper -MNoVanishedSharedTemporaries"
    );
    is $own->{stdout}, "removed\n", 'a nested harness no longer loads the audit';
    my $other = run_test_process( q{print defined $ENV{HARNESS_PERL_SWITCHES} ? "kept\n" : "removed\n"},
        HARNESS_PERL_SWITCHES => '-MDevel::Cover' );
    is $other->{stdout}, "kept\n", 'switches that name another module stay';
    my $mixed = run_test_process( q{print $ENV{HARNESS_PERL_SWITCHES} // 'removed', "\n"},
        HARNESS_PERL_SWITCHES => "-MDevel::Cover -Mlib=$helper -MNoVanishedSharedTemporaries -w" );
    is $mixed->{stdout}, "-MDevel::Cover -w\n",
      'a nested harness keeps the other switches without the audit or its library';

    my $spaced = Cwd::abs_path($root) . '/helper library';
    mkdir $spaced                                                         or die "create $spaced: $!";
    File::Copy::copy( "$helper/NoVanishedSharedTemporaries.pm", $spaced ) or die "copy the helper: $!";
    my $from_spaced = capture_command(
        command =>
          [ $^X, "-I$spaced", '-MNoVanishedSharedTemporaries', '-e', q{print $ENV{HARNESS_PERL_SWITCHES}, "\n"} ],
        cwd          => Cwd::getcwd(),
        environment  => { HARNESS_PERL_SWITCHES => "-MDevel::Cover -Mlib=$spaced -MNoVanishedSharedTemporaries -w" },
        output_limit => 64 * 1024,
        timeout      => 30,
    );
    is $from_spaced->{stdout}, "-MDevel::Cover -w\n", 'a library path with a space leaves the switches whole';
};

done_testing;
