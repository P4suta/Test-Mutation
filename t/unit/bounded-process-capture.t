use v5.36;
use Test2::V0;
use lib 't/lib';
use BoundedProcessCapture qw(capture_owned_process);
use Capability;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'owned process groups require POSIX' );

my $result = capture_owned_process(
    output_limit => 64,
    timeout      => 2,
    code         => sub {
        print STDOUT "alpha\0omega\n";
        print STDERR "diagnostic\n";
        return 7;
    },
);

is $result,
  {
    exit           => 7,
    signal         => 0,
    stdout         => "alpha\0omega\n",
    stderr         => "diagnostic\n",
    overflowed     => 0,
    timed_out      => 0,
    cleanup_errors => [],
  },
  'capture preserves bounded binary streams and the child exit status';

done_testing;
