use strict;
use warnings;
use Test::More;
use Cwd ();
use lib 't/shim/lib', 't/lib';
use ShimHarness qw(project write_file run_bare run_command run_perl has);

# The experiments observe the interpreter itself, so their helper keeps the modules of the environment out of a probe.
# A test that needs a tool of the platform goes through the helper too, which fails where a job requires the tool.

my $root    = project();
my $harness = Cwd::abs_path('t/shim/lib');

sub capture_result {
    my (%result) = @_;
    no warnings qw(once redefine);
    local *ShimHarness::capture_owned_process = sub {
        return {
            exit                       => 0,
            signal                     => 0,
            stdout                     => 'captured output',
            stderr                     => 'captured error',
            overflowed                 => 0,
            timed_out                  => 0,
            descendant_cleanup_signals => 0,
            cleanup_errors             => [],
            %result,
        };
    };
    my ( $run, $error );
    eval {
        $run = run_command( root => $root, command => [ $^X, '-e', 'print q{uncaptured}; exit 3' ] );
        1;
    } or $error = $@;
    return ( $run, $error );
}

subtest 'the POSIX harness rejects containment failures' => sub {
    has( 'posix-processes', $^O ne 'MSWin32', 'the POSIX harness owns a process group', 1 ) or return;
    my ($captured) = capture_result( exit => 7 );
    is_deeply [ @{$captured}{qw(status signal stdout stderr)} ], [ 7, 0, 'captured output', 'captured error' ],
      'a contained nonzero exit keeps the command result';
    ok !exists $captured->{descendant_cleanup_signals},
      'the contained command result consumes verified cleanup evidence';

    my ( undef, $signal ) = capture_result( signal => 9 );
    like $signal, qr/terminated by signal 9/, 'a signal is a containment failure';
    my ( undef, $overflow ) = capture_result( overflowed => 1 );
    like $overflow, qr/output limit exceeded/, 'an output overflow is a containment failure';
    my ( undef, $timeout ) = capture_result( timed_out => 1 );
    like $timeout, qr/time limit exceeded/, 'a timeout is a containment failure';
    my ( undef, $cleanup ) = capture_result( cleanup_errors => ['close failed'] );
    like $cleanup, qr/cleanup failed: close failed/, 'a cleanup error is a containment failure';
    my ( undef, $descendant ) = capture_result( descendant_cleanup_signals => 2 );
    like $descendant, qr/descendant cleanup required 2 signal requests/,
      'outer descendant cleanup is a containment failure';
    my ($unobserved) = capture_result( descendant_cleanup_signals => undef );
    ok !exists $unobserved->{descendant_cleanup_signals},
      'the contained command result consumes unknown cleanup evidence';
};

subtest 'the Windows harness uses its test-owned boundary' => sub {
    has( 'windows-native', $^O eq 'MSWin32', 'the Windows harness requires native Windows', 1 ) or return;
    require BoundedWindowsProcessCapture;
    require Test::Mutation::Pool;
    no warnings qw(once redefine);
    local *Test::Mutation::Pool::capture                         = sub { die "mutable production capture used\n" };
    local *BoundedWindowsProcessCapture::capture_windows_process = sub {
        return {
            exit       => 7,
            stdout     => "captured output\r\n",
            stderr     => "captured error\r\n",
            overflowed => 0,
            timed_out  => 0,
        };
    };
    my $run = ShimHarness::_run_windows( $root, { ONLY => 'value' }, [ 'perl.exe', '-e', '1' ] );    ## no critic (Subroutines::ProtectPrivateSubs)
    is_deeply [ @{$run}{qw(status signal stdout stderr)} ],
      [ 7, 0, "captured output\n", "captured error\n" ],
      'the unchanged Windows helper supplies the normalized command result';
    ok !exists $run->{descendant_cleanup_signals}, 'the Windows command result preserves the contained-result boundary';

    local *BoundedWindowsProcessCapture::capture_windows_process = sub {
        return { exit => 9, stdout => q{}, stderr => q{}, overflowed => 1, timed_out => 0 };
    };
    my $error;
    eval { ShimHarness::_run_windows( $root, {}, ['noisy.exe'] ); 1 }                                ## no critic (Subroutines::ProtectPrivateSubs)
      or $error = $@;
    like $error, qr/output limit exceeded/, 'the Windows harness rejects output beyond its test-owned limit';

    local *BoundedWindowsProcessCapture::capture_windows_process = sub {
        die BoundedWindowsProcessCapture::LaunchFailure->new(2);
    };
    my $missing = ShimHarness::_run_windows( $root, {}, ['missing.exe'] );                           ## no critic (Subroutines::ProtectPrivateSubs)
    is $missing->{status}, 127, 'the Windows harness maps a launch failure to command-not-found';

    local *BoundedWindowsProcessCapture::capture_windows_process = sub {
        die "Windows capture cleanup failed\n";
    };
    $error = undef;
    eval { ShimHarness::_run_windows( $root, {}, ['perl.exe'] ); 1 }                                 ## no critic (Subroutines::ProtectPrivateSubs)
      or $error = $@;
    like $error, qr/\AWindows capture cleanup failed/, 'the Windows harness propagates a capture failure';
};

write_file( "$root/environment.pl", <<'PERL' );
print join q{,}, map { defined $ENV{$_} ? $ENV{$_} : 'none' } qw(PERL5OPT PERL5LIB KEPT ADDED);
print {*STDERR} "a diagnostic\n";
exit 3;
PERL
{
    local $ENV{PERL5OPT} = '-MNo::Such::Module';
    local $ENV{PERL5LIB} = "$root/outer";
    local $ENV{KEPT}     = 'kept';
    my $bare = run_bare( root => $root, env => { ADDED => 'added' }, args => ['environment.pl'] );
    is $bare->{stdout}, 'none,none,kept,added', 'a probe gets the environment without the modules that it names';
    is $bare->{stderr}, "a diagnostic\n",       'the standard error of a probe is kept';
    is $bare->{status}, 3,                      'the exit status of a probe is kept';
    is $bare->{signal}, 0,                      'a probe that exits ended by no signal';
    is run_perl( root => $root, args => ['environment.pl'] )->{signal}, 0, 'a shim probe keeps its clean signal state';

    my $cleared = run_bare( root => $root, clear => 1, env => { ADDED => 'added' }, args => ['environment.pl'] );
    is $cleared->{stdout}, 'none,none,none,added', 'a probe with a cleared environment gets the named variables alone';

    my $named = run_bare( root => $root, env => { PERL5OPT => '-Mstrict' }, args => ['environment.pl'] );
    is $named->{stdout}, '-Mstrict,none,kept,none', 'a probe gets the modules that the case itself names';

    my $removed = run_bare( root => $root, env => { KEPT => undef }, args => ['environment.pl'] );
    is $removed->{stdout}, 'none,none,none,none',
      'an undefined value removes a variable from the environment of a probe';

    # A user may preset the layers of every handle, which would change what a probe of the interpreter reads.
    write_file( "$root/settings.pl",
        "print join q{,}, map { defined \$ENV{\$_} ? \$ENV{\$_} : 'none' } qw(PERL_UNICODE PERLIO PERLLIB PERL5DB);\n"
    );
    local $ENV{PERL_UNICODE} = 'SD';
    local $ENV{PERLIO}       = ':crlf';
    local $ENV{PERLLIB}      = "$root/outer";
    local $ENV{PERL5DB}      = 'sub DB::DB {}';
    is run_bare( root => $root, args => ['settings.pl'] )->{stdout}, 'none,none,none,none',
      'a probe gets no setting of the interpreter from the environment';
}

write_file( "$root/arguments.pl", <<'PERL' );
if ($^O eq 'MSWin32') {
    require Win32;
    die "probe is not an independent process\n" if $$ != Win32::GetCurrentProcessId();
}
print join ',', map { unpack 'H*', $_ } @ARGV;
PERL
my @arguments = ( 'space and "quote"', 'a\\path\\', q{}, 'literal|ampersand&percent%' );
my $arguments = run_bare( root => $root, args => [ 'arguments.pl', @arguments ] );
is $arguments->{status}, 0, 'a probe executes in its own interpreter' or diag $arguments->{stderr};
is $arguments->{stdout}, join( q{,}, map { unpack 'H*', $_ } @arguments ),
  'spaces, quotes, backslashes, and metacharacters reach the independent process';
if ( $^O eq 'MSWin32' && $ENV{TEST_MUTATION_SECOND_PERL} ) {
    my $alternate = run_bare(
        root => $root,
        perl => $ENV{TEST_MUTATION_SECOND_PERL},
        args => [ 'arguments.pl', @arguments ],
    );
    is_deeply [ @$alternate{qw(status stdout stderr)} ], [ 0, $arguments->{stdout}, q{} ],
      'the native launcher preserves arguments and distinct streams for the alternate Perl';
}

if ( $^O eq 'MSWin32' ) {
    write_file( "$root/abrupt.pl", "use POSIX ();\nPOSIX::_exit(21);\n" );
    my $abrupt = run_bare( root => $root, args => ['abrupt.pl'] );
    is_deeply [ @$abrupt{qw(status signal)} ], [ 21, 0 ], 'the native abrupt exit retains its process status';
}
else {
    write_file( "$root/signal.pl", "kill 'KILL', \$\$;\nsleep 5;\n" );
    my $error;
    eval { run_bare( root => $root, args => ['signal.pl'] ); 1 } or $error = $@;
    like $error, qr/terminated by signal 9/, 'the signal that ended a probe is rejected';
}

mkdir "$root/elsewhere" or die "mkdir: $!";
write_file( "$root/where.pl", "use Cwd ();\nprint Cwd::getcwd();\n" );
is run_command( root => $root, command => [ $^X, 'where.pl' ] )->{stdout}, $root,
  'a command runs in the directory of the project';
is run_command( root => $root, cwd => "$root/elsewhere", command => [ $^X, "$root/where.pl" ] )->{stdout},
  "$root/elsewhere", 'or in the directory that the case names';
my $missing = run_command( root => $root, command => ["$root/no-such-command"] );
is $missing->{status}, 127, 'a command that cannot start ends with the status of a command that was not found';
my $launch_error = $^O eq 'MSWin32' ? 'mutation: cannot start' : 'exec';
like $missing->{stderr}, qr/\A\Q$launch_error $root\E\/no-such-command: \S[^\n]*\n\z/,
  'and its standard error names the command and the reason in one line';

write_file( "$root/need.pl", <<'PERL' );
use strict;
use warnings;
use Test::More;
use ShimHarness qw(need);
need( $ARGV[0], $ARGV[1], 'the platform has no such tool' );
ok 1, 'the test ran';
done_testing;
PERL

sub needing {
    my ( $required, $name, $present ) = @_;
    return run_bare(
        root => $root,
        env  => { TEST_MUTATION_REQUIRE => $required },
        args => [ "-I$harness", 'need.pl', $name, $present ],
    );
}

like needing( q{}, 'toolchain', 1 )->{stdout}, qr/^ok 1 - the test ran$/m, 'a test with its tool runs';
like needing( 'toolchain', 'toolchain', 1 )->{stdout}, qr/^ok 1 - the test ran$/m,
  'a test with a tool that the job requires runs';

my $absent = needing( 'git,class', 'toolchain', 0 );
like $absent->{stdout}, qr/\A1[.][.]0 # skip\S* the platform has no such tool$/mi,
  'a test without its tool leaves the run and states the reason';
is $absent->{status}, 0, 'and the run goes on';

my $refused = needing( 'git, toolchain', 'toolchain', 0 );
isnt $refused->{status}, 0, 'the helper rejects a missing tool that the job requires';
like $refused->{stderr}, qr/^TEST_MUTATION_REQUIRE lists toolchain, and the platform has no such tool$/m,
  'and the message names the capability and the reason';
unlike $refused->{stdout}, qr/^ok 1/m, 'and the test does not run';
isnt needing( ' toolchain ', 'toolchain', 0 )->{status}, 0,
  'spaces around the name of a required capability change nothing';

my $misspelt = needing( q{}, 'toolchian', 1 );
isnt $misspelt->{status}, 0, 'the helper rejects a capability that it does not list';
like $misspelt->{stderr}, qr/^no capability is named toolchian$/m, 'and the message names it';

done_testing;
