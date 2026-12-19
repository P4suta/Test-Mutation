use v5.36;
use Test2::V0;
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Fixture qw(run_fixture write_file);

my $root = PhysicalPath::temporary();
write_file( "$root/lib/Adder.pm", "package Adder;\nsub sum { return \$_[0] + \$_[1] }\n1;\n" );
my $strong = "use Test::More tests => 1;\nuse Adder;\nis Adder::sum(4, 1), 5;\n";
my $weak   = "use Test::More tests => 1;\nuse Adder;\nis Adder::sum(4, 0), 4;\n";
write_file( "$root/t/z.t", $strong );

# A cached run without detector trials must report what a fresh run reports.
sub witness ( $cache, %settings ) {
    my ($result) = run_fixture( $root, cache => $cache, jobs => 1, equivalence => 0, detector_trials => 0, %settings );
    my ($addition) = grep { $_->{mutant}->mutator eq 'arithmetic' } $result->entries->@*;
    return [ $addition->@{qw(status reason by tests_run observations)} ];
}

is witness(1)->[2], 't/z.t', 'the only test detects the change';
write_file( "$root/t/a.t", $weak );
is witness(1), witness(0), 'a new earlier covering test contributes its observation before the detector';
write_file( "$root/t/a.t", $strong );
is witness(1), witness(0), 'an earlier test that now detects the change becomes the reported witness';
unlink "$root/t/a.t" or die $!;
is witness(1), witness(0), 'removing the first witness restores the next detecting test';

write_file( "$root/t/a.t", $weak );
witness(1);
write_file( "$root/t/a.t", $strong );
is [ witness( 1, detector_trials => 1 )->@[ 0, 2, 3 ] ], [ 'Killed', 't/z.t', 1 ],
  'a trial keeps the recorded detector when an earlier test now detects the change';

# The verification of a reused trial verdict runs its detector alone, as the trial did.
my ($verified) = run_fixture( $root, cache => 1, jobs => 1, equivalence => 0, detector_trials => 1 );
ok !$verified->cache_mismatch, 'the verification of the trial verdict finds no change';
cmp_ok $verified->reused, '>',  0, 'the run reuses the stored verdicts';
cmp_ok $verified->reused, '<=', 3, 'every reused verdict enters the verification sample';
my ($addition) = grep { $_->{mutant}->mutator eq 'arithmetic' } $verified->entries->@*;
is [ $addition->@{qw(status by tests_run)} ], [ 'Killed', 't/z.t', 1 ], 'the trial verdict stays reused';
is $verified->stats->{trials},                0, 'a reused verdict and its verification try no detector';

done_testing;
