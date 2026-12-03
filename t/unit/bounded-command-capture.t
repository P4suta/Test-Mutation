use v5.36;
use Test2::V0;
use Cwd          ();
use File::Temp   ();
use POSIX        ();
use Scalar::Util ();
use lib 't/lib';
use BoundedCommandCapture qw(capture_command);
use Capability;

my $root   = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $result = capture_command(
    command =>
      [ $^X, '-e', 'binmode STDOUT; binmode STDERR; print "$ENV{ONLY}\\r\\n"; print STDERR "error\\r\\n"; exit 7' ],
    cwd          => $root,
    environment  => { ONLY => 'value' },
    output_limit => 1024,
    timeout      => 10,
);

ok exists $result->{descendant_cleanup_signals}, 'the portable contract includes the cleanup observation';
ok !defined $result->{descendant_cleanup_signals} || $result->{descendant_cleanup_signals} >= 0,
  'the cleanup observation is unknown or a non-negative count';
is $result,
  {
    exit                       => 7,
    signal                     => 0,
    stdout                     => "value\n",
    stderr                     => "error\n",
    overflowed                 => 0,
    timed_out                  => 0,
    descendant_cleanup_signals => $result->{descendant_cleanup_signals},
    cleanup_errors             => [],
  },
  'the command adapter returns the portable text contract';

subtest 'undefined environment entries delete inherited values' => sub {
    local $ENV{TEST_CAPTURE_DELETE} = 'parent';
    my $deleted = capture_command(
        command => [
            $^X, '-e',
            'print join q{|}, exists $ENV{TEST_CAPTURE_DELETE} ? q{present} : q{absent}, $ENV{TEST_CAPTURE_KEEP}'
        ],
        cwd          => $root,
        environment  => { TEST_CAPTURE_DELETE => undef, TEST_CAPTURE_KEEP => 'child' },
        output_limit => 1024,
        timeout      => 10,
    );
    is [ $deleted->@{qw(exit stdout stderr)} ], [ 0, 'absent|child', q{} ],
      'the explicit child environment removes undefined names instead of defining empty values';
};

subtest 'the POSIX adapter forwards bounded signal observation' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'signal observation sends a POSIX signal' ) or return;
    my $signaled = capture_command(
        command      => [ $^X, '-e', '$| = 1; print "ready\\n"; sleep 5' ],
        cwd          => $root,
        environment  => {%ENV},
        output_limit => 1024,
        timeout      => 2,
        signal_when  => sub ( $stdout, $stderr ) { return $stdout eq "ready\n" && $stderr eq q{} ? 'TERM' : undef },
    );
    is [ $signaled->@{qw(signal timed_out)} ], [ 15, 0 ], 'the signal ends the command without a timeout';
};

subtest 'the POSIX adapter forwards the signal observation interval' => sub {
    my %arguments;
    require BoundedProcessCapture;
    no warnings 'redefine';
    local $BoundedCommandCapture::WINDOWS               = 0;                ## no critic (Variables::ProhibitPackageVars)
    local *BoundedProcessCapture::capture_owned_process = sub (%given) {    ## no critic (Variables::ProtectPrivateVars)
        %arguments = %given;
        return {
            exit                       => 0,
            signal                     => 0,
            stdout                     => q{},
            stderr                     => q{},
            overflowed                 => 0,
            timed_out                  => 0,
            descendant_cleanup_signals => 0,
            cleanup_errors             => [],
        };
    };
    capture_command(
        command         => [ $^X, '-e', '1' ],
        cwd             => $root,
        environment     => {},
        output_limit    => 32,
        timeout         => 2,
        signal_when     => sub { return },
        signal_interval => 0.001,
    );
    is $arguments{signal_interval}, 0.001, 'the POSIX capture receives the requested interval';
};

subtest 'every adapter rejects an invalid signal observation interval before dispatch' => sub {
    my $not_a_number = scalar POSIX::strtod('NaN');
    my $infinity     = scalar POSIX::strtod('Inf');
    my @invalid      = (
        [ zero                         =>  0 ],
        [ negative                     => -0.001 ],
        [ nonnumeric                   => 'immediate' ],
        [ reference                    => [] ],
        [ 'not a number'               => $not_a_number ],
        [ infinity                     => $infinity ],
        [ 'negative infinity'          => scalar POSIX::strtod('-Inf') ],
        [ 'overflowing numeric string' => '1e9999' ],
        [ 'dual infinity'              => Scalar::Util::dualvar( $infinity,     '1' ) ],
        [ 'dual not a number'          => Scalar::Util::dualvar( $not_a_number, '1' ) ],
    );

    for my $windows ( 0, 1 ) {
        for my $case (@invalid) {
            my ( $label, $interval ) = @$case;
            my @warnings;
            my $dispatches = 0;
            my $observer   = $windows ? undef : sub { return };
            no warnings 'redefine';
            local $BoundedCommandCapture::WINDOWS          = $windows;                         ## no critic (Variables::ProhibitPackageVars)
            local *BoundedCommandCapture::_capture_posix   = sub { ++$dispatches; return };    ## no critic (Variables::ProtectPrivateVars)
            local *BoundedCommandCapture::_capture_windows = sub { ++$dispatches; return };    ## no critic (Variables::ProtectPrivateVars)
            local $SIG{__WARN__}                           = sub { push @warnings, @_ };
            like dies {
                capture_command(
                    command         => [ $^X, '-e', '1' ],
                    cwd             => $root,
                    environment     => {},
                    output_limit    => 32,
                    timeout         => 2,
                    signal_when     => $observer,
                    signal_interval => $interval,
                );
            }, qr/positive finite signal observation interval/, "$label is rejected on the selected adapter";
            is \@warnings,  [], "$label produces no numeric warning";
            is $dispatches, 0,  "$label reaches no platform adapter";
        }
    }
};

subtest 'the POSIX adapter preserves observed descendant cleanup' => sub {
    no warnings 'redefine';
    local $BoundedCommandCapture::WINDOWS        = 0;                ## no critic (Variables::ProhibitPackageVars)
    local *BoundedCommandCapture::_capture_posix = sub (%given) {    ## no critic (Variables::ProtectPrivateVars)
        return {
            exit                       => 0,
            signal                     => 0,
            stdout                     => q{},
            stderr                     => q{},
            overflowed                 => 0,
            timed_out                  => 0,
            descendant_cleanup_signals => 2,
            cleanup_errors             => [],
        };
    };
    my $captured = capture_command(
        command      => [ $^X, '-e', '1' ],
        cwd          => $root,
        environment  => {},
        output_limit => 32,
        timeout      => 2,
    );
    is $captured->{descendant_cleanup_signals}, 2, 'the portable result preserves supervisor cleanup intervention';
};

subtest 'the Windows adapter supplies the same contract' => sub {
    my %arguments;
    no warnings 'redefine';
    local $BoundedCommandCapture::WINDOWS          = 1;                ## no critic (Variables::ProhibitPackageVars)
    local *BoundedCommandCapture::_capture_windows = sub (%given) {    ## no critic (Variables::ProtectPrivateVars)
        %arguments = %given;
        return {
            exit       => 9,
            stdout     => "output\r\n",
            stderr     => "diagnostic\r\n",
            overflowed => 1,
            timed_out  => 0,
        };
    };
    my $captured = capture_command(
        command      => [ 'perl.exe', '-e', '1' ],
        cwd          => $root,
        environment  => { ONLY => 'windows' },
        output_limit => 32,
        timeout      => 2,
    );
    is $captured,
      {
        exit                       => 9,
        signal                     => 0,
        stdout                     => "output\n",
        stderr                     => "diagnostic\n",
        overflowed                 => 1,
        timed_out                  => 0,
        descendant_cleanup_signals => undef,
        cleanup_errors             => [],
      },
      'the Windows result fills platform-independent fields and normalizes newlines';
    is $arguments{environment}, { ONLY => 'windows' }, 'the adapter receives the complete child environment';

    like dies {
        capture_command(
            command      => ['perl.exe'],
            cwd          => $root,
            environment  => {},
            output_limit => 32,
            timeout      => 2,
            signal_when  => sub { return 'TERM' },
        );
    }, qr/signal observation requires POSIX/, 'Windows callers must gate signal observation explicitly';
};

subtest 'the Windows adapter distinguishes launch failure from capture failure' => sub {
    require BoundedWindowsProcessCapture;
    no warnings 'redefine';
    local $BoundedCommandCapture::WINDOWS = 1;           ## no critic (Variables::ProhibitPackageVars)
    local *Test::Mutation::Pool::Windows::_new_port =    ## no critic (Variables::ProtectPrivateVars)
      sub { return bless {}, 'TestLaunchPort' };
    local *Test::Mutation::Pool::Windows::_launch =      ## no critic (Variables::ProtectPrivateVars)
      sub { return ( undef, 2 ) };
    local %ENV = ( PATH => q{} );                        ## no critic (Variables::RequireLocalizedPunctuationVars)
    my $missing = capture_command(
        command      => ['missing.exe'],
        cwd          => $root,
        environment  => {},
        output_limit => 32,
        timeout      => 2,
    );
    is $missing->{exit}, 127, 'a launch failure retains the portable command-not-found status';
    is $missing->{stderr}, substr( "exec missing.exe: start Windows capture: Windows error 2\n", 0, 32 ),
      'a launch failure retains only the diagnostic prefix within the shared byte budget';
    is $missing->{overflowed}, 1, 'a launch diagnostic beyond the shared byte budget reports overflow';

    local *BoundedWindowsProcessCapture::capture_windows_process = sub {
        die "Windows capture cleanup failed\n";
    };
    like dies {
        capture_command(
            command      => ['perl.exe'],
            cwd          => $root,
            environment  => {},
            output_limit => 32,
            timeout      => 2,
        );
    }, qr/\AWindows capture cleanup failed/, 'a capture failure reaches the caller';
};

done_testing;
