use v5.36;
use Test2::V0;
use Cwd        ();
use Encode     ();
use File::Copy ();
use File::Temp ();
use lib 't/lib';
use Capability;
use Gate;

Capability::need( 'windows-native', $^O eq 'MSWin32', 'Windows job objects require native Windows' );

require BoundedWindowsProcessCapture;
BoundedWindowsProcessCapture->import('capture_windows_process');

my $basic = capture_windows_process(
    command => [
        $^X, '-e',
        'binmode STDIN; binmode STDOUT; my $input = <STDIN>; print uc $input; print STDERR "diagnostic"; exit 7'
    ],
    cwd          => Cwd::getcwd(),
    input        => "payload\n",
    output_limit => 64,
    timeout      => 5,
);
is $basic,
  {
    exit       => 7,
    stdout     => "PAYLOAD\n",
    stderr     => 'diagnostic',
    overflowed => 0,
    timed_out  => 0,
  },
  'the Windows capture preserves input, bounded streams, and the root exit status';

my $overflow = capture_windows_process(
    command      => [ $^X, '-e', 'print STDERR "warning" x 1024 while 1' ],
    cwd          => Cwd::getcwd(),
    input        => q{},
    output_limit => 64,
    timeout      => 5,
);
is $overflow->{overflowed}, 1, 'output beyond the shared limit ends the Windows job';
is length( $overflow->{stdout} ) + length( $overflow->{stderr} ), 64,
  'both Windows streams retain no more than one limit';

my $timeout = capture_windows_process(
    command      => [ $^X, '-e', 'sleep 30' ],
    cwd          => Cwd::getcwd(),
    input        => q{},
    output_limit => 64,
    timeout      => 0.1,
);
is $timeout->{timed_out}, 1, 'the deadline ends a quiet Windows job';

subtest 'omitted stdin does not require writable temporary storage' => sub {
    my $unavailable = File::Temp::tempdir( CLEANUP => 1 ) . '/missing';
    local @ENV{qw(TEMP TMP)} = ( $unavailable, $unavailable );
    my $without_input = capture_windows_process(
        command      => [ $^X, '-e', 'print eof(STDIN) ? q{eof} : q{open}' ],
        cwd          => Cwd::getcwd(),
        output_limit => 64,
        timeout      => 5,
    );
    is $without_input->{stdout}, 'eof', 'the absent input stream reads EOF from the null device';
};

subtest 'native cwd bytes combine with Unicode relative search paths' => sub {
    require Win32;
    my $page = 'cp' . Win32::GetACP();
    my ( $character, $bytes );
    for my $candidate ( map { chr } 0x6e2c, 0x3b1, 0x416, 0x5d0, 0x627, 0xe01, 0xe9 ) {
        utf8::upgrade($candidate);
        my $encoded = eval { Encode::encode( $page, $candidate, Encode::FB_CROAK() | Encode::LEAVE_SRC() ) };
        next if !defined $encoded;
        ( $character, $bytes ) = ( $candidate, $encoded );
        last;
    }
    ok defined $character, "a non-ASCII directory name is available in $page" or return;

    my $root = File::Temp::tempdir( CLEANUP => 1 );
    my $cwd  = "$root/$bytes cwd";
    mkdir $cwd or die "create native cwd: $!";
    my $tools = "$cwd/$bytes-tools";
    mkdir $tools                                                    or die "create native tool directory: $!";
    File::Copy::copy( $ENV{COMSPEC}, "$tools/capture-command.exe" ) or die "copy native command: $!";

    my ( $searched, $search_error );
    $searched = eval {
        capture_windows_process(
            command      => [ 'capture-command', '/d', '/c', 'exit', '23' ],
            cwd          => $cwd,
            env          => { PATH => "$character-tools" },
            input        => q{},
            output_limit => 64,
            timeout      => 5,
        );
    };
    $search_error = $@;
    is $search_error, q{}, 'the character PATH entry resolves against the decoded native cwd';
    is [ $searched->@{qw(exit overflowed timed_out)} ], [ 23, 0, 0 ], 'the PATH command runs inside the native cwd'
      if $searched;

    my ( $relative, $relative_error );
    $relative = eval {
        capture_windows_process(
            command      => [ "$character-tools/capture-command.exe", '/d', '/c', 'exit', '29' ],
            cwd          => $cwd,
            input        => q{},
            output_limit => 64,
            timeout      => 5,
        );
    };
    $relative_error = $@;
    is $relative_error, q{}, 'the character executable resolves against the decoded native cwd';
    is [ $relative->@{qw(exit overflowed timed_out)} ], [ 29, 0, 0 ], 'the relative command runs inside the native cwd'
      if $relative;
};

subtest 'Windows quoting preserves every supported argument shape' => sub {
    my @arguments = ( q{}, 'a b', "trail \\", 'a"b' );
    my $quoted    = capture_windows_process(
        command => [
            $^X, '-e', 'binmode STDOUT; print join q{|}, map { length($_) . q{:} . unpack(q{H*}, $_) } @ARGV',
            @arguments
        ],
        cwd          => Cwd::getcwd(),
        input        => q{},
        output_limit => 128,
        timeout      => 5,
    );
    is $quoted->{stdout}, '0:|3:612062|7:747261696c205c|3:612262',
      'empty, spaced, trailing-backslash, and embedded-quote arguments arrive unchanged';
};

Gate::checked( 'bounded Windows process capture cases', 4, at_least => 4 );
done_testing;
