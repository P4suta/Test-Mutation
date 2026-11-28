use v5.36;
use Test2::V0;
use Encode     ();
use File::Temp ();
use IPC::Open3 ();
use JSON::PP   ();
use Symbol     ();
use lib 't/e2e/lib', 't/lib';
use Capability;
use Fixture qw(copy_of write_file);

Capability::need( 'windows-native', $^O eq 'MSWin32', 'Windows job objects require native Windows' );
require Win32::Process;

my $root = copy_of('calc');
my $dir  = File::Temp::tempdir( CLEANUP => 1 );

sub command ( $input, @command ) {
    my $error = Symbol::gensym();
    my $pid   = IPC::Open3::open3( my $in, my $out, $error, @command );
    print {$in} $input or die "write command input: $!";
    close $in          or die "close command input: $!";
    local $/ = undef;
    my $output = readline $out;
    my $errors = readline $error;
    waitpid $pid, 0;
    return { exit => $? >> 8, output => $output // q{}, errors => $errors // q{} };
}

my @driver = ( $^X, '-Mblib', 'bin/mutation', '-C', $root );
my $listed = command( q{}, @driver, 'list' );
my ($id)   = $listed->{output} =~ /^([0-9a-f]{12})/m;
ok $id, 'the public command listed the fixture mutants' or diag $listed->{errors};

my $child = write_file( "$dir/descendant.pl", <<'PERL' );
%ENV = ();
close STDIN;
close STDOUT;
close STDERR;
open my $out, '>', $ARGV[0] or die $!;
print {$out} $$;
close $out or die $!;
sleep 30;
PERL
my $script = write_file( "$dir/command.pl", <<'PERL' );
use Time::HiRes ();
my ($child, $marker) = @ARGV;
system(1, $^X, $child, $marker) > 0 or die "spawn: $!";
Time::HiRes::sleep(0.01) until -s $marker;
my $input = <STDIN>;
chomp $input;
print "standard output: $input";
print STDERR "standard error";
exit 37;
PERL
my $marker = "$dir/descendant.pid";
my $result = command( "from stdin\n", @driver, 'exec', $id // 'missing', '--', $^X, $script, $child, $marker );
is $result, { exit => 37, output => 'standard output: from stdin', errors => 'standard error' },
  'exec passes all three standard streams and the exit status';
ok -s $marker, 'the command started its descendant';
if ( -s $marker ) {
    open my $file, '<', $marker or die $!;
    my $pid = readline $file;
    close $file or die $!;
    my $process;
    my $running = Win32::Process::Open( $process, $pid, 0 ) && !$process->Wait(0);
    ok !$running, 'the environment-clearing descendant exited before exec returned';
    $process->Kill(1) if $running;
}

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
    my $cli    = command(
        q{},   $^X,      '-Mblib', 'bin/mutation', '-C',            $project,
        'run', '--jobs', '1',      '--no-cache',   '--format=json', '--report-dir',
        $report
    );
    is $cli->{exit}, 0, 'the public command completes the measurement' or diag $cli->{errors};
    open my $json, '<:raw', "$report/mutation.json" or die "open report: $!";
    my $document = JSON::PP->new->utf8->decode( do { local $/ = undef; readline $json } );
    close $json or die "close report: $!";
    is [ map { $_->{status} } $document->{files}{'lib/Arithmetic.pm'}{mutants}->@* ], [ 'Killed', 'Killed' ],
      'both detections reach the published report';
    my $api = Test::Mutation::run( root => $project, jobs => 1, cache => 0 );
    is [ map { $_->{status} } $api->entries->@* ], [ 'Killed', 'Killed' ], 'the API reports the same two detections';
};

done_testing;
