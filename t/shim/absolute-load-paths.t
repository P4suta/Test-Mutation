use strict;
use warnings;
use Cwd        ();
use File::Path ();
use File::Spec ();
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(all_records lib_dir project record_files run_bare write_file);

my $root = project() . '/load [inputs]';
File::Path::mkpath("$root/records");
my $target  = write_file( "$root/lib/Located.pm", "package Located; sub result { 43 } 1;\n" );
my $library = File::Spec->canonpath("$root/lib");
my $native  = File::Spec->canonpath($target);
write_file( "$root/spec",    "includes\t1\nobserve\t1\nplaced\t1\ntarget\t$target\t$target\n" );
write_file( "$root/load.pl", <<'PERL' );
my $path = shift;
require $path;
print Located::result();
PERL
my $run = ShimHarness::run_bare(
    root => $root,
    args => [ '-I' . lib_dir(), "-I$library", '-MTest::Mutation::Shim', 'load.pl', $native ],
    env  => { TEST_MUTATION_SPEC => "$root/spec", TEST_MUTATION_RECORD => "$root/records" }
);
is $run->{status}, 0,    'Perl loads the module by its native absolute path' or diag $run->{stderr};
is $run->{stdout}, '43', 'the target supplies the value';
is_deeply [ grep { $_->[0] eq 'blind' } @{ all_records($root) } ], [ [ 'blind', $target, 'loaded-at-exit' ] ],
  'the recorded target is the file that Perl loaded';
my ($name) = record_files( "$root/records", qr/\.inc\z/ );
open my $list, '<:raw', $name or die "read includes: $!";
my @lines = <$list>;
chomp @lines;
my @includes = map { pack 'H*', $_ } @lines;
close $list or die "close includes: $!";
ok scalar( grep { -d $_ && Cwd::abs_path($_) eq Cwd::abs_path($library) } @includes ),
  'a native absolute include directory still locates the library';
done_testing;
