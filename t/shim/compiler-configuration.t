use strict;
use warnings;
use Config ();
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(lib_dir project write_file);

my $root   = project();
my $vendor = "$root/vendor";
my $module = write_file( "$vendor/DistributionConfig.pm", "package DistributionConfig; 1;\n" );
write_file( "$vendor/Config.pm", <<'PERL' );
require $ENV{DISTRIBUTION_CONFIG};
require DistributionConfig;
1;
PERL
for my $case (
    [ 'observer',  'use Test::Mutation::CompilerInputs ();',                0 ],
    [ 'source',    'use Test::Mutation::CompilerInputs (); use Config ();', 1 ],
    [ 'preloaded', 'use Config (); use Test::Mutation::CompilerInputs ();', 1 ],
  )
{
    my ( $name, $source, $expected ) = @$case;
    my $script = write_file( "$root/$name.pl", "$source\n" );
    my $record = "$root/records/$name";
    local $ENV{DISTRIBUTION_CONFIG}           = $INC{'Config.pm'};
    local $ENV{TEST_MUTATION_COMPILER_INPUTS} = $record;
    local $ENV{TEST_MUTATION_COMPILER_READS}  = q{};
    delete local $ENV{PERL5LIB};
    delete local $ENV{PERL5OPT};
    is system( {$^X} $^X, "-I$vendor", '-I' . lib_dir(), '-c', $script ), 0, "$name compiles";
    open my $in, '<:raw', $record or die "read $name compiler record: $!";
    chomp( my @lines = <$in> );
    my %entries = map { $_ => 1 } @lines;
    close $in or die "close $name record: $!";
    ok $entries{q{.}}, 'the compiler finished recording its inputs';
    is !!$entries{ 'm' . unpack( 'H*', $module ) }, !!$expected, 'only modules loaded by the target are measured';
}
done_testing;
