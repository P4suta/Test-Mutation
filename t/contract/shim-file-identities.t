use v5.36;
use Test2::V0;
use lib 't/shim/lib', 't/lib';
use BoundedProcessCapture qw(capture_owned_process);
use ShimHarness           qw(all_records project write_file);
use Test::Mutation::Runner;
use Test::Mutation::Workspace;

my $root      = project();
my $workspace = Test::Mutation::Workspace::acquire($root);
my $run       = { workspace => $workspace };
Test::Mutation::Runner::_prepare_work($run);    ## no critic (Subroutines::ProtectPrivateSubs)
my $generation = $run->{generation};
my $target     = $ENV{TEST_MUTATION_SECOND_PERL} || $^X;
my $child      = write_file( "$root/load.pl", <<'PERL' );
BEGIN {
    unless ($^O eq 'MSWin32' && $] < 5.034) {
        *CORE::GLOBAL::stat = sub (;$) {
            my @actual = CORE::stat($_[0]);
            $actual[1] = 0 if @actual && caller =~ /\ATest::Mutation::Shim::G/;
            return wantarray ? @actual : scalar @actual;
        };
    }
}
my ($generation, $original, $fresh) = @ARGV;
my $shim = "Test/Mutation/Shim/G$generation.pm";
require $shim;
my $package = "Test::Mutation::Shim::G$generation";
$package->import;
if (length $fresh) {
    rename $original, "$original.saved" or die "save file: $!";
    rename $fresh, $original or die "replace file: $!";
}
require Shared;
print Shared::answer();
PERL

for my $case (qw(alias replaced observed-alias observed-replaced)) {
    my $dir      = project();
    my $original = write_file( "$dir/original/Shared.pm", "package Shared; sub answer { 3 } 1;\n" );
    my $mutant   = write_file( "$dir/mutant",             "package Shared; sub answer { 5 } 1;\n" );
    my $fresh    = write_file( "$dir/fresh",              "package Shared; sub answer { 7 } 1;\n" );
    mkdir "$dir/alias" or die "create alias directory: $!";
    link $original, "$dir/alias/Shared.pm" or die "create hard link: $!";
    my $observe = $case =~ /observed/;
    my $alias   = $case =~ /alias/;
    my $spec =
      write_file( "$dir/spec", ( $observe ? "observe\t1\nplaced\t1\n" : q{} ) . "target\t$original\t$mutant\n" );
    my $include = $alias ? "$dir/alias" : "$dir/original";
    local %ENV = %ENV;
    delete @ENV{qw(PERL5OPT PERL5LIB PERLLIB)};
    local $ENV{"TEST_MUTATION_SPEC_G$generation"}   = $spec;
    local $ENV{"TEST_MUTATION_RECORD_G$generation"} = "$dir/records";
    my @command =
      ( $target, "-I$run->{work}/shim", "-I$include", $child, $generation, $original, $alias ? q{} : $fresh );
    my $result = capture_owned_process(
        output_limit => 4 * 1024 * 1024,
        timeout      => 30,
        code         => sub { exec { $command[0] } @command or die "run target Perl: $!" },
    );
    is [ $result->@{qw(exit signal overflowed timed_out cleanup_errors)} ], [ 0, 0, 0, 0, [] ],
      "the $case load completes inside its boundary";
    my $printed = $result->{stdout};
    is $printed, $alias ? ( $observe ? '3' : '5' ) : '7', 'only the registered physical file supplies the replacement';
    my $observation = $observe ? 'blind' : 'seen';
    my @seen        = grep { $_->[0] eq $observation } all_records($dir)->@*;
    is !!@seen, !!$alias, 'the physical input establishes compilation evidence';
}
ok $workspace->release(0), 'the private workspace can be released';
done_testing;
