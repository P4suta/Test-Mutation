use strict;
use warnings;
use File::Temp ();
use Test::More;
use Time::HiRes ();
use lib 't/lib';
use BoundedProcessCapture qw(capture_owned_process);

die "capture isolation requires a private PID namespace\n" if !$ENV{TEST_MUTATION_CAPTURE_ISOLATED};

my $marker    = File::Temp->new;
my $unrelated = fork;
die "fork unrelated child: $!\n" if !defined $unrelated;
if ( !$unrelated ) {
    Time::HiRes::sleep(30);
    exit 0;
}

my $result = capture_owned_process(
    output_limit => 4096,
    timeout      => 2,
    code         => sub {
        my $descendant = fork;
        die "fork captured descendant: $!\n" if !defined $descendant;
        if ( !$descendant ) {
            Time::HiRes::sleep(30);
            exit 0;
        }
        open my $record, '>', $marker->filename or die "write descendant marker: $!\n";
        print {$record} $descendant or die "record descendant: $!\n";
        close $record               or die "close descendant marker: $!\n";
        while (1) {
            syswrite STDERR, 'warning' x 1024;
        }
    },
);

is $result->{overflowed},       1,    'overflow stops the captured process group';
is length( $result->{stderr} ), 4096, 'the shared capture retains only its configured limit';
is $result->{signal},           9,    'the captured root receives SIGKILL';

open my $record, '<', $marker->filename or die "read descendant marker: $!\n";
my $descendant = readline $record;
close $record or die "close descendant marker: $!\n";

for ( 1 .. 100 ) {
    last if !kill 0, $descendant;
    Time::HiRes::sleep(0.01);
}
ok !kill( 0, $descendant ), 'the owned group stop reaches a captured descendant';
ok kill( 0,  $unrelated ),  'the owned group stop leaves an unrelated child alive';

kill 'KILL', $unrelated;
waitpid $unrelated, 0;

done_testing;
