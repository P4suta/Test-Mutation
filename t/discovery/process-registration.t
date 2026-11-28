use v5.36;
use Test2::V0;
use lib 't/lib', 'xt/discovery/lib';
use Capability;

my @signals;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::kill = sub { push @signals, [@_]; return 1 };
}

use Discovery::Project;

subtest 'a stale PID record cannot identify a running fixture or receive cleanup signals' => sub {
    my $project = Discovery::Project->new;
    my $record  = $project->registry . '/34786';
    open my $handle, '>', $record or die "open $record: $!";
    print {$handle} "a stale process number\n" or die "write $record: $!";
    close $handle                              or die "close $record: $!";
    is $project->living, [], 'the recorded number is independent of any live process';
    $project->reap;
    is \@signals, [], 'registry observation and cleanup perform no PID operation';
    $project->discard;
};

done_testing;
