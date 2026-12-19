use v5.36;
use Test2::V0;
use File::Glob  ();
use Config      qw(%Config);
use Cwd         ();
use File::Temp  ();
use Time::HiRes ();
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use BoundedProcessCapture qw(capture_owned_process);
use Capability;
use Fixture qw(copy_of write_file);

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the cases send POSIX signals to an exact child' );

my $library      = Cwd::abs_path('lib');
my $command      = Cwd::abs_path('bin') . '/mutation';
my $OUTPUT_LIMIT = 4 * 1024 * 1024;
my $TIMEOUT      = 45;
my $OBSERVES_DESCENDANT_CLEANUP =
     $^O eq 'linux'
  && $Config{ptrsize} == 8
  && $Config{longsize} == 8
  && $Config{intsize} == 4
  && $Config{archname} =~ /\A(?:x86_64|aarch64)-/;
my $EXPECTED_DESCENDANT_CLEANUP_SIGNALS = $OBSERVES_DESCENDANT_CLEANUP ? 0 : undef;

sub processes_under ($root) {
    open my $ps, q{-|}, 'ps', '-axo', 'pid=,command=' or die "ps: $!";
    my @lines = grep { index( $_, $root ) >= 0 } readline $ps;
    close $ps or die "ps: $!";
    return \@lines;
}

sub wait_for ($condition) {
    for ( 1 .. 100 ) {
        return 1 if $condition->();
        Time::HiRes::sleep(0.1);
    }
    return 0;
}

sub text_of ($path) {
    open my $handle, '<', $path or return q{};
    local $/ = undef;
    my $text = readline $handle;
    return defined $text ? $text : q{};
}

my %status_of = ( HUP => 129, INT => 130, QUIT => 131, PIPE => 141, TERM => 143 );

for my $signal ( sort keys %status_of ) {
    subtest "SIG$signal ends the tests and removes the work directory" => sub {
        my $root    = copy_of('calc');
        my $ready   = File::Temp->new;
        my $cleaned = File::Temp->new;
        local $ENV{MUTATION_INTERRUPT_READY}   = $ready->filename;
        local $ENV{MUTATION_INTERRUPT_CLEANED} = $cleaned->filename;
        write_file( "$root/t/slow.t", <<'TEST' );
use Test::More tests => 1;
use Calc;
$SIG{TERM} = sub {
    open my $cleaned, '>', $ENV{MUTATION_INTERRUPT_CLEANED} or die "open cleanup marker: $!";
    print {$cleaned} $$ or die "write cleanup marker: $!";
    close $cleaned or die "close cleanup marker: $!";
    exit 0;
};
open my $ready, '>', $ENV{MUTATION_INTERRUPT_READY} or die "open: $!";
print {$ready} $$ or die "write: $!";
close $ready or die "close: $!";
select undef, undef, undef, 0.05 for 1 .. 600;
ok 1, 'slept';
TEST
        my $scratch = PhysicalPath::temporary();
        local $ENV{TMPDIR} = $scratch;

        my $child;
        my $observed;
        my $run = capture_owned_process(
            output_limit => $OUTPUT_LIMIT,
            timeout      => $TIMEOUT,
            signal_when  => sub {
                $child = text_of( $ready->filename );
                return if $child !~ /\A[1-9][0-9]*\z/ || !kill 0, $child;
                $observed = 1;
                return $signal;
            },
            code => sub {
                chdir $root or die "chdir: $!";
                exec {$^X} $^X, "-I$library", $command, '--jobs', 2, '--format', 'terminal' or die "exec: $!";
            },
        );
        ok $observed, 'the slow test is running before the signal';
        is [ $run->@{qw(exit signal overflowed timed_out descendant_cleanup_signals cleanup_errors)} ],
          [ $status_of{$signal}, 0, 0, 0, $EXPECTED_DESCENDANT_CLEANUP_SIGNALS, [] ],
          'the contained driver exits cleanly with the signal status';
        like $run->{stderr}, qr/^mutation: interrupted by SIG$signal$/m, 'and standard error names the signal';
        is text_of( $cleaned->filename ), $child, 'the driver asks the slow test to stop before outer containment';

        ok wait_for( sub { !( $child && kill 0, $child ) && !processes_under($scratch)->@* } ),
          'no process of the run is left'
          or diag join q{}, processes_under($scratch)->@*;
        is [ File::Glob::bsd_glob("$scratch/*") ], [], 'the workspace and its copies are removed';
    };
}

subtest 'a signal during the mutant runs keeps the finished results' => sub {
    my $root    = copy_of('calc');
    my $scratch = PhysicalPath::temporary();
    local $ENV{TMPDIR} = $scratch;
    write_file( "$root/t/interrupt.t", <<'TEST' );
use Test::More tests => 3;
use Calc;
is Calc::add( 1, 1 ), 2, 'adds';
ok Calc::is_positive(1), 'recognizes positive numbers';
is Calc::describe(-1), 'negative', 'describes a negative number';
TEST

    my $run = capture_owned_process(
        output_limit => $OUTPUT_LIMIT,
        timeout      => $TIMEOUT,
        signal_when  => sub {
            my $stderr = $_[1];
            return $stderr =~ /^\[ *\d+\/\d+\].*\b[1-9]\d* killed\b/m ? 'TERM' : undef;
        },
        code => sub {
            chdir $root or die "chdir: $!";
            exec {$^X} $^X, "-I$library", $command, '--jobs', 1, '--test',
              't/interrupt.t', '--format', 'terminal', '--format', 'json'
              or die "exec: $!";
        },
    );
    is [ $run->@{qw(exit signal overflowed timed_out descendant_cleanup_signals cleanup_errors)} ],
      [ 143, 0, 0, 0, $EXPECTED_DESCENDANT_CLEANUP_SIGNALS, [] ],
      'the contained driver exits cleanly with the signal status';
    like $run->{stderr}, qr/^mutation: interrupted by SIGTERM$/m, 'standard error names the signal';
    my $summary = $run->{stdout};
    like $summary, qr/^\d+ mutants: .*\b[1-9]\d* pending$/m,    'the summary counts the mutants that did not run';
    like $summary, qr/^The run was interrupted by SIGTERM\.$/m, 'the summary names the signal';
    my $json = text_of("$root/mutation-report/mutation.json");
    like $json, qr/"status"\s*:\s*"Killed"/,  'the JSON report keeps a completed verdict';
    like $json, qr/"status"\s*:\s*"Pending"/, 'the JSON report marks the unfinished mutants as pending';
    is [ File::Glob::bsd_glob("$scratch/*") ], [], 'the private workspace is removed';
};

done_testing;
