package BoundedCommandCapture;
use v5.36;
use Carp   ();
use Cwd    ();
use Encode ();
use Exporter 'import';
use Scalar::Util ();
use utf8         ();

our @EXPORT_OK = qw(capture_command);
our $WINDOWS   = $^O eq 'MSWin32' ? 1 : 0;

sub _valid_signal_interval ($interval) {
    return 0 if ref $interval || !Scalar::Util::looks_like_number($interval);
    my $number = 0 + $interval;
    return 0 if "$number" =~ /\A[+-]?(?:inf(?:inity)?|nan)\z/i;
    return $number > 0 ? 1 : 0;
}

sub _bounded_diagnostic ( $diagnostic, $limit ) {
    my $bytes      = utf8::is_utf8($diagnostic) ? Encode::encode_utf8($diagnostic) : $diagnostic;
    my $overflowed = length($bytes) > $limit    ? 1                                : 0;
    return ( substr( $bytes, 0, $limit ), $overflowed );
}

sub _capture_posix (%arg) {
    require BoundedProcessCapture;
    return BoundedProcessCapture::capture_owned_process(
        output_limit    => $arg{output_limit},
        timeout         => $arg{timeout},
        signal_when     => $arg{signal_when},
        signal_interval => $arg{signal_interval},
        code            => sub {
            chdir $arg{cwd} or die "chdir $arg{cwd}: $!\n";
            my %environment =
              map { defined $arg{environment}{$_} ? ( $_ => $arg{environment}{$_} ) : () } keys $arg{environment}->%*;
            %ENV = %environment;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            {
                no warnings 'exec';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
                exec { $arg{command}[0] } $arg{command}->@*;
            }
            print {*STDERR} "exec $arg{command}[0]: $!\n" or 1;
            return 127;
        },
    );
}

sub _capture_windows (%arg) {
    require BoundedWindowsProcessCapture;
    my %environment = map { $_ => undef } keys %ENV;
    @environment{ keys $arg{environment}->%* } = values $arg{environment}->%*;
    my ( $result, $error );
    my $completed = eval {
        $result = BoundedWindowsProcessCapture::capture_windows_process(
            command      => $arg{command},
            cwd          => $arg{cwd},
            env          => \%environment,
            output_limit => $arg{output_limit},
            timeout      => $arg{timeout},
        );
        1;
    };
    $error = $@    if !$completed;
    return $result if $completed;
    die $error     if !BoundedWindowsProcessCapture::is_launch_failure($error);
    my $message = "$error";
    $message =~ s/\n\z//;
    my ( $diagnostic, $overflowed ) =
      _bounded_diagnostic( "exec $arg{command}[0]: $message\n", $arg{output_limit} );
    return {
        exit       => 127,
        stdout     => q{},
        stderr     => $diagnostic,
        overflowed => $overflowed,
        timed_out  => 0,
    };
}

sub _normalize ($result) {
    my %normalized = (
        exit                       => $result->{exit},
        signal                     => defined $result->{signal} ? $result->{signal} : 0,
        stdout                     => defined $result->{stdout} ? $result->{stdout} : q{},
        stderr                     => defined $result->{stderr} ? $result->{stderr} : q{},
        overflowed                 => $result->{overflowed}     ? 1                 : 0,
        timed_out                  => $result->{timed_out}      ? 1                 : 0,
        descendant_cleanup_signals => $result->{descendant_cleanup_signals},
        cleanup_errors             => $result->{cleanup_errors} || [],
    );
    s/\r\n/\n/g for @normalized{qw(stdout stderr)};
    return \%normalized;
}

sub capture_command (%arg) {
    Carp::croak("a command is required\n")               if ref $arg{command} ne 'ARRAY' || !$arg{command}->@*;
    Carp::croak("a positive output limit is required\n") if !$arg{output_limit}          || $arg{output_limit} <= 0;
    Carp::croak("a positive timeout is required\n")      if !$arg{timeout}               || $arg{timeout} <= 0;
    Carp::croak("environment must be a hash\n") if defined $arg{environment} && ref $arg{environment} ne 'HASH';
    Carp::croak("signal_when must be code\n")
      if defined $arg{signal_when} && ref $arg{signal_when} ne 'CODE';
    Carp::croak("a positive finite signal observation interval is required\n")
      if defined $arg{signal_interval} && !_valid_signal_interval( $arg{signal_interval} );
    Carp::croak("signal observation requires POSIX\n") if $WINDOWS && defined $arg{signal_when};
    $arg{cwd}         = Cwd::getcwd() if !defined $arg{cwd};
    $arg{environment} = {%ENV}        if !defined $arg{environment};
    my $result = $WINDOWS ? _capture_windows(%arg) : _capture_posix(%arg);
    return _normalize($result);
}

1;
