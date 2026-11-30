use v5.36;
use Test2::V0;
use Cwd ();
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

Gate::checked( 'bounded Windows process capture cases', 4, at_least => 4 );
done_testing;
