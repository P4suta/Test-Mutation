use v5.36;
use Test2::V0;
use Time::HiRes ();
use lib 't/lib';
use BoundedWindowsCaptureProcess;
use BoundedWindowsProcessCapture ();

my $capture = BoundedWindowsProcessCapture->can('_capture');

sub observe ( $job, %arg ) {
    no warnings qw(once redefine);
    my $clock = delete $arg{clock};
    local *Test::Mutation::Pool::Windows::_wait = sub { return };                                 ## no critic (Variables::ProtectPrivateVars)
    local $BoundedWindowsProcessCapture::NOW    = $clock || $BoundedWindowsProcessCapture::NOW;
    return $capture->( $job, bless( {}, 'BoundedWindowsCapturePort' ), { output_limit => 8, timeout => 2, %arg } );
}

my $overflow = BoundedWindowsCaptureProcess->new(
    streams => [ [ ['abcde'], [undef] ], [ ['WXYZ'], [undef] ] ],
    pending => [1],
    exit    => 9,
);
my $result = observe($overflow);

is $result,
  {
    exit       => 9,
    stdout     => 'abcde',
    stderr     => 'WXY',
    overflowed => 1,
    timed_out  => 0,
  },
  'both Windows streams spend one output budget before overflow';
is $overflow->ended, 1, 'overflow ends the whole Windows job once';

my @ticks   = ( 0, 1, 1, 1 );
my $timeout = BoundedWindowsCaptureProcess->new(
    streams => [ [ [undef] ], [ [undef] ] ],
    pending => [1],
    exit    => 9,
);
my $timed = observe( $timeout, timeout => 0.5, clock => sub { return shift @ticks } );
is [ $timed->@{qw(timed_out overflowed)}, $timeout->ended ], [ 1, 0, 1 ],
  'the deadline ends the whole Windows job once';

my $completed = BoundedWindowsCaptureProcess->new(
    streams => [ [ ['o'], ['ut'], [undef] ], [ ['e'], ['rr'], [undef] ] ],
    exit    => 7,
);
my $normal = observe($completed);
is [ $normal->@{qw(exit stdout stderr timed_out overflowed)}, $completed->ended ],
  [ 7, 'out', 'err', 0, 0, 1 ], 'root exit ends the whole Windows job once';
is $completed->released, 1, 'normal completion releases native ownership once';

my $failed = BoundedWindowsCaptureProcess->new(
    read_error    => "observation failed\n",
    release_error => "release failed\n",
);
my ( $failure, @cleanup_warnings );
{
    local $SIG{__WARN__} = sub { push @cleanup_warnings, @_ };
    $failure = dies { observe($failed) };
}
like $failure, qr/\Aobservation failed\n/, 'the observation exception remains primary';
is $failed->ended,    1, 'an observation exception ends the whole Windows job once';
is $failed->released, 1, 'an observation exception still releases native ownership once';
like join( q{}, @cleanup_warnings ), qr/Windows capture cleanup: release failed/,
  'a release failure is reported without replacing the observation exception';

my $throwing_warning = BoundedWindowsCaptureProcess->new(
    read_error    => "primary observation failed\n",
    release_error => "secondary release failed\n",
);
my $preserved_failure;
{
    local $SIG{__WARN__} = sub { die "warning hook failed\n" };
    $preserved_failure = dies { observe($throwing_warning) };
}
like $preserved_failure, qr/\Aprimary observation failed\n/,
  'a throwing warning hook cannot replace the primary observation exception';
is $throwing_warning->released, 1, 'a throwing warning hook runs after native ownership release';

my $stuck = BoundedWindowsCaptureProcess->new( exit => 0 );
my $tick  = 0;
my ( $error, $elapsed );
{
    local $BoundedWindowsProcessCapture::CLEANUP_TIMEOUT = 0.05;
    local $SIG{ALRM} = sub { die "Windows stream cleanup stalled\n" };
    my $started = Time::HiRes::time();
    alarm 2;
    $error = dies {
        observe( $stuck, clock => sub { $tick += 0.02; return $tick } )
    };
    $elapsed = Time::HiRes::time() - $started;
    alarm 0;
}
like $error, qr/Windows capture cleanup deadline expired/, 'open streams cannot outlive the Job cleanup deadline';
cmp_ok $elapsed, '<', 1, 'Windows stream cleanup returns before the outer alarm';

done_testing;
