use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(all_records lib_dir project run_bare write_file);

for my $mode (qw(target outside foreign)) {
    my $root = project();
    my $file = write_file( "$root/target/Shared.pm",  "package Shared; sub value { 11 } 1;\n" );
    my $copy = write_file( "$root/copy/Shared.pm",    "package Shared; sub value { 19 } 1;\n" );
    my $away = write_file( "$root/outside/Shared.pm", "package Shared; sub value { 23 } 1;\n" );
    write_file( "$root/foreign/Shared.pm", "package Shared; sub value { 31 } 1;\n" );
    write_file( "$root/spec",              "target\t$file\t$copy\t$away\n" );
    write_file( "$root/load.pl",           <<'PERL' );
BEGIN {
    unless ( $^O eq 'MSWin32' && $] < 5.034 ) {
        *CORE::GLOBAL::stat = sub (;$) {
            my @result = CORE::stat($_[0]);
            $result[1] = 0 if @result && caller eq 'Test::Mutation::Shim';
            return wantarray ? @result : scalar @result;
        };
    }
}
use Test::Mutation::Shim;
require Shared;
print Shared::value();
PERL
    my $ran = run_bare(
        root => $root,
        args => [ '-I' . lib_dir(), "-I$root/$mode", 'load.pl' ],
        env  => { TEST_MUTATION_SPEC => "$root/spec", TEST_MUTATION_RECORD => "$root/records" },
    );
    my %value = ( target => '19', outside => '23', foreign => '31' );
    is $ran->{status}, 0,             "the $mode load finishes" or diag $ran->{stderr};
    is $ran->{stdout}, $value{$mode}, "the $mode source supplies the right code";
    my $records = all_records($root);
    my @outside = grep { $_->[0] eq 'outside' } @$records;
    is !!@outside, !!( $mode eq 'outside' ), 'only the registered outside file is marked as external';
    my @seen = grep { $_->[0] eq 'seen' } @$records;
    is !!@seen, !!( $mode eq 'target' ), 'only the registered source supplies compilation evidence';
}
done_testing;
