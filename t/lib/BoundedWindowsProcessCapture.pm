package BoundedWindowsProcessCapture;
use v5.36;
use Carp                                        ();
use BoundedWindowsProcessCapture::LaunchFailure ();
use Cwd                                         ();
use Encode                                      ();
use Exporter 'import';
use File::Spec::Win32 ();
use Time::HiRes       ();
use XSLoader          ();

our @EXPORT_OK       = qw(capture_windows_process);
our $NOW             = sub { return Time::HiRes::clock_gettime( Time::HiRes::CLOCK_MONOTONIC() ) };
our $CLEANUP_TIMEOUT = 5;

my $VERSION     = '0.001';
my $INPUT_LIMIT = 1024 * 1024;

sub is_launch_failure ($error) {
    return ref($error) && eval { $error->isa('BoundedWindowsProcessCapture::LaunchFailure') } ? 1 : 0;
}

sub _characters ($value) {
    return $value if utf8::is_utf8($value) || $value !~ /[^\x00-\x7f]/;
    require Win32;
    return Encode::decode( 'cp' . Win32::GetACP(), $value );
}

sub _wide ($value) {
    return Encode::encode( 'UTF-16LE', _characters($value) . "\0" );
}

sub _quote ($argument) {
    return $argument if length($argument) && $argument !~ /[\s"]/;
    $argument                                          =~ s{(\\*)"}{$1$1\\"}g;
    $argument                                          =~ s{(\\+)\z}{$1$1};
    return qq{"$argument"};
}

sub _command_line ($command) {
    return join q{ }, map { _quote($_) } @$command;
}

sub _launch_arguments ( $command, $cwd, $environment ) {
    $cwd = _characters($cwd);
    my %variables = map { uc( _characters($_) ) => _characters( $ENV{$_} ) } grep { defined $ENV{$_} } keys %ENV;
    my @changes;
    for my $key ( keys %$environment ) {
        my $value = $environment->{$key};
        push @changes, [ uc( _characters($key) ), defined $value ? _characters($value) : undef ];
    }
    for my $change (@changes) {
        delete $variables{ $change->[0] } if !defined $change->[1];
    }
    for my $change (@changes) {
        $variables{ $change->[0] } = $change->[1] if defined $change->[1];
    }
    my @command = map { _characters($_) } @$command;
    my $program = $command[0];
    if ( $program =~ m{[/:\\]} ) {
        $program = File::Spec::Win32->rel2abs( $program, $cwd );
        $command[0] = $program;
    }
    my $search = defined $variables{PATH} ? $variables{PATH} : q{};
    my $path   = join q{;}, map { File::Spec::Win32->rel2abs( $_, $cwd ) } $cwd, split /;/, $search;
    my $block  = join "\0", map { "$_=$variables{$_}" } sort keys %variables;
    return ( _wide($program), _wide($path), _wide( _command_line( \@command ) ), _wide( $block . "\0" ), _wide($cwd) );
}

sub _retain ( $state, $index, $chunk ) {
    my $kept = length($chunk) < $state->{remaining} ? length($chunk) : $state->{remaining};
    $state->{bytes}[$index] .= substr $chunk, 0, $kept if $kept;
    $state->{remaining} -= $kept;
    return length($chunk) > $kept ? 1 : 0;
}

sub _drain_streams ( $process, $state ) {
    for my $index ( 0, 1 ) {
        next if !$state->{open}[$index];
        my @read = $process->read_stream($index);
        next if !@read;
        if ( !defined $read[0] ) {
            $state->{open}[$index] = 0;
            next;
        }
        $state->{overflowed} = 1 if _retain( $state, $index, $read[0] );
    }
    return;
}

sub _end_job ($process) {
    $process->end_job;
    return $NOW->() + $CLEANUP_TIMEOUT;
}

sub _cleanup_wait ( $remaining, $cleanup_deadline ) {
    return $remaining if !defined $cleanup_deadline;
    my $cleanup_remaining = $cleanup_deadline - $NOW->();
    Carp::croak("Windows capture cleanup deadline expired\n") if $cleanup_remaining <= 0;
    return $cleanup_remaining                                 if $remaining <= 0 || $cleanup_remaining < $remaining;
    return $remaining;
}

sub _validate (%arg) {
    Carp::croak("a command is required\n")               if ref $arg{command} ne 'ARRAY' || !@{ $arg{command} };
    Carp::croak("a positive output limit is required\n") if !$arg{output_limit}          || $arg{output_limit} <= 0;
    Carp::croak("a positive timeout is required\n")      if !$arg{timeout}               || $arg{timeout} <= 0;
    my $input = $arg{input};
    Carp::croak("Windows capture input must contain bytes\n")
      if defined $input && utf8::is_utf8($input);
    Carp::croak("Windows capture input exceeds ${INPUT_LIMIT}-byte limit\n")
      if defined $input && length($input) > $INPUT_LIMIT;
    Carp::croak("on_start must be code\n") if defined $arg{on_start} && ref $arg{on_start} ne 'CODE';
    return $input;
}

sub _start ( $arg, $input ) {
    ## no critic (Subroutines::ProtectPrivateSubs)
    XSLoader::load( 'Test::Mutation', $VERSION ) unless Test::Mutation::Pool::Windows->can('_new_port');
    my $cwd  = defined $arg->{cwd} ? $arg->{cwd} : Cwd::getcwd();
    my $port = Test::Mutation::Pool::Windows::_new_port();
    my ( $program, $path, $command, $environment, $directory ) =
      _launch_arguments( $arg->{command}, $cwd, $arg->{env} || {} );
    my ( $process, $error ) =
      Test::Mutation::Pool::Windows::_launch( $port, $program, $path, $command, $environment, $directory, 0, 0,
        $input );
    ## use critic
    die BoundedWindowsProcessCapture::LaunchFailure->new($error) if !$process;
    return ( $process, $port );
}

sub _capture ( $process, $port, $arg ) {
    my $state = {
        bytes      => [ q{}, q{} ],
        open       => [ 1,   1 ],
        remaining  => $arg->{output_limit},
        overflowed => 0,
        timed_out  => 0,
    };
    my $deadline = $NOW->() + $arg->{timeout};
    my ( $exit, $ended_job, $primary, $cleanup_deadline );
    my $completed = eval {
        $arg->{on_start}->() if $arg->{on_start};
        while ( !defined $exit || grep { $_ } @{ $state->{open} } ) {
            my $remaining = $deadline - $NOW->();
            if ( !$ended_job && ( $state->{overflowed} || $remaining <= 0 ) ) {
                $state->{timed_out} = 1 if !$state->{overflowed};
                $cleanup_deadline   = _end_job($process);
                $ended_job          = 1;
            }
            my $wait         = _cleanup_wait( $remaining, $cleanup_deadline );
            my $milliseconds = $wait <= 0 ? 0 : $wait < 0.05 ? int( $wait * 1000 ) : 50;
            Test::Mutation::Pool::Windows::_wait( $port, $milliseconds );    ## no critic (Subroutines::ProtectPrivateSubs)
            _drain_streams( $process, $state );
            $exit = $process->exit_code if !defined $exit;
            if ( defined $exit && !$ended_job ) {
                $cleanup_deadline = _end_job($process);
                $ended_job        = 1;
            }
        }
        1;
    };
    $primary = $@ if !$completed;
    if ( !$completed ) {
        my @cleanup_errors;
        if ( !$ended_job ) {
            my $ended = eval { $process->end_job; 1 };
            push @cleanup_errors, $@ if !$ended;
        }
        my $released = eval { $process->release; 1 };
        push @cleanup_errors, $@ if !$released;
        for my $cleanup_error (@cleanup_errors) {
            next if !eval { Carp::carp("Windows capture cleanup: $cleanup_error"); 1 };
        }
        Carp::croak($primary);
    }
    $process->release;
    return {
        exit       => $exit,
        stdout     => $state->{bytes}[0],
        stderr     => $state->{bytes}[1],
        overflowed => $state->{overflowed},
        timed_out  => $state->{timed_out},
    };
}

sub capture_windows_process (%arg) {
    my $input = _validate(%arg);
    my ( $process, $port ) = _start( \%arg, $input );
    return _capture( $process, $port, \%arg );
}

1;
