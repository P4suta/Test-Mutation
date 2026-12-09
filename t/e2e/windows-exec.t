use v5.36;
use Test2::V0;
use Cwd         ();
use Encode      ();
use File::Temp  ();
use JSON::PP    ();
use Time::HiRes ();
use lib 't/e2e/lib', 't/lib';
use BoundedWindowsProcessCapture qw(capture_windows_process);
use Capability;
use Fixture        qw(copy_of write_file);
use FixtureProcess qw(observe_exit);

Capability::need( 'windows-native', $^O eq 'MSWin32', 'Windows job objects require native Windows' );

my $root  = copy_of('calc');
my $dir   = File::Temp::tempdir( CLEANUP => 1 );
my $lease = write_file( "$dir/live", "waiting\n" );

END { unlink $lease if defined $lease && -e $lease }

sub command ( $input, $running, @command ) {
    my $result = capture_windows_process(
        command      => \@command,
        cwd          => Cwd::getcwd(),
        input        => $input,
        output_limit => 16_777_216,
        timeout      => 120,
        on_start     => $running,
    );
    diag $result->{stderr}                                       if $result->{timed_out};
    die "Windows command exceeded its capture limit: @command\n" if $result->{overflowed};
    die "Windows command timed out: @command\n"                  if $result->{timed_out};
    return { exit => $result->{exit}, output => $result->{stdout}, errors => $result->{stderr} };
}

my @driver = ( $^X, '-Mblib', 'bin/mutation', '-C', $root );
my $listed = command( q{}, undef, @driver, 'list' );
my ($id)   = $listed->{output} =~ /^([0-9a-f]{12})/m;
ok $id, 'the public command listed the fixture mutants' or diag $listed->{errors};

subtest 'exec forwards an inherited Unicode environment name across locales' => sub {
    my $script = write_file( "$dir/inherited-name.ps1", <<'POWERSHELL' );
param([string]$Perl, [string]$Project, [string]$Mutant, [switch]$Read)
$name = 'TM_INHERITED_' + [char]0x65E5
$sharp = 'TM_INHERITED_' + [char]0x00DF
if ($Read) {
    [Console]::Write(([Environment]::GetEnvironmentVariable($name), [Environment]::GetEnvironmentVariable($sharp), $env:TM_INHERITED_SS) -join '|')
    exit 0
}
[Environment]::SetEnvironmentVariable($name, 'from parent')
[Environment]::SetEnvironmentVariable($sharp, 'sharp')
$env:TM_INHERITED_SS = 'double'
$env:LC_ALL = 'English_United States.1252'
$shell = Join-Path $PSHOME 'powershell.exe'
& $Perl -Mblib bin/mutation -C $Project exec $Mutant -- $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -Read
exit $LASTEXITCODE
POWERSHELL
    my $shell = "$ENV{SYSTEMROOT}/System32/WindowsPowerShell/v1.0/powershell.exe";
    my $got   = command( q{}, undef, $shell, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
        $script, '-Perl', $^X, '-Project', $root, '-Mutant', $id );
    is $got, { exit => 0, output => 'from parent|sharp|double', errors => q{} },
      'the child finds all three parent names';
};

my $child = write_file( "$dir/descendant.pl", <<'PERL' );
use Time::HiRes ();
my ($marker, $lease) = @ARGV;
%ENV = ();
close STDIN;
close STDOUT;
close STDERR;
open my $out, '>', $marker or die $!;
print {$out} $$;
close $out or die $!;
open my $ready, '>', "$marker.ready" or die $!;
close $ready or die $!;
my $until = Time::HiRes::time() + 20;
Time::HiRes::sleep(0.01) while -e $lease && Time::HiRes::time() < $until;
PERL
my $script = write_file( "$dir/command.pl", <<'PERL' );
use Time::HiRes ();
my ($child, $marker, $lease) = @ARGV;
my $input = <STDIN>;
chomp $input;
system(1, $^X, $child, $marker, $lease) > 0 or die "spawn: $!";
my $until = Time::HiRes::time() + 15;
Time::HiRes::sleep(0.01) while !-e "$marker.observed" && Time::HiRes::time() < $until;
-e "$marker.observed" or die "the parent did not observe the child";
print "standard output: $input";
print STDERR "standard error";
exit 37;
PERL
my $marker = "$dir/descendant.pid";
my $wait;
my $running = sub {
    my $until = Time::HiRes::time() + 10;
    Time::HiRes::sleep(0.01) while !-e "$marker.ready" && Time::HiRes::time() < $until;
    $wait = eval { observe_exit($marker) };
    ok( $wait && !$wait->(0), 'the descendant is running before the command exits' ) or diag $@;
    write_file( "$marker.observed", q{} );
    return;
};
my $result =
  command( "from stdin\n", $running, @driver, 'exec', $id // 'missing', '--', $^X, $script, $child, $marker, $lease );
is $result, { exit => 37, output => 'standard output: from stdin', errors => 'standard error' },
  'exec passes all three standard streams and the exit status';
ok $wait && $wait->(0), 'the environment-clearing descendant exited before exec returned';
unlink $lease or die "release descendant: $!";
$wait->(2000) if $wait;

subtest 'the command and API measure a project with a non-ASCII name' => sub {
    require Win32;
    require Test::Mutation;
    my $page = 'cp' . Win32::GetACP();
    my ($name) = grep { defined } map {
        eval { Encode::encode( $page, $_, Encode::FB_CROAK() | Encode::LEAVE_SRC() ) }
    } chr(0x6e2c) . chr(0x5b9a), chr(0xe9), chr(0x3b1), chr(0x416), chr(0x5d0), chr(0x627), chr(0xe01);
    ok defined $name, "a non-ASCII project name is available in $page" or return;
    my $project = "$dir/$name project";
    write_file( "$project/lib/Arithmetic.pm", "package Arithmetic;\nsub answer {\n    return 7;\n}\n1;\n" );
    write_file( "$project/t/answer.t",
        "use lib 'lib';\nuse Test::More tests => 1;\nuse Arithmetic;\nis Arithmetic::answer(), 7;\n" );
    my $report = "$dir/report";
    my $cli    = command( q{}, undef, $^X, '-Mblib', 'bin/mutation', '-C', $project,
        'run', '--jobs', '1', '--no-cache', '--format=json', '--report-dir', $report );
    is $cli->{exit}, 0, 'the public command completes the measurement' or diag $cli->{errors};
    open my $json, '<:raw', "$report/mutation.json" or die "open report: $!";
    my $document = JSON::PP->new->utf8->decode( do { local $/ = undef; readline $json } );
    close $json or die "close report: $!";
    is [ map { $_->{status} } $document->{files}{'lib/Arithmetic.pm'}{mutants}->@* ], [ 'Killed', 'Killed' ],
      'both detections reach the published report';
    my $api = Test::Mutation::run( root => $project, jobs => 1, cache => 0 );
    is [ map { $_->{status} } $api->entries->@* ], [ 'Killed', 'Killed' ], 'the API reports the same two detections';
    subtest 'baseline and exec copy the project behind a directory link' => sub {
        my $alias = "$dir/linked-project";
        Capability::has( 'directory-symlinks', symlink( $project, $alias ), 'the account cannot create a project link' )
          or return;
        my @linked   = ( $^X, '-Mblib', 'bin/mutation', '-C', $alias );
        my $baseline = command( q{}, undef, @linked, 'baseline', '--no-cache' );
        is $baseline->{exit}, 0, 'the baseline runs the test in the physical project copy' or diag $baseline->{errors};
        my $arithmetic_id = $document->{files}{'lib/Arithmetic.pm'}{mutants}[0]{id};
        my $inspection    = write_file( "$dir/inspect-source.pl", <<'PERL' );
use Arithmetic;
print Arithmetic::answer() == 7 ? 'original' : 'changed';
PERL
        my $one = command( q{}, undef, @linked, 'exec', $arithmetic_id, '--', $^X, '-Ilib', $inspection );
        is $one, { exit => 0, output => 'changed', errors => q{} }, 'exec runs with the selected source changed';
    };
};

done_testing;
