use v5.36;
use Test2::V0;
use Cwd        ();
use File::Temp ();
use lib 't/e2e/lib';
use Fixture qw(copy_of run_fixture write_file);
use Test::Mutation;
use Test::Mutation::Pool;
use Test::Mutation::Runner;
use Test::Mutation::Settings;
use Test::Mutation::Source;
use Test::Mutation::Workspace;

my $root      = copy_of('calc');
my $workspace = Test::Mutation::Workspace::acquire($root);
my ($mutant)  = Test::Mutation::mutants( root => $root )->@*;
my $path      = $mutant->path;
my $vendor    = $workspace->directory . '/vendor';
my $module    = write_file( "$vendor/DistributionConfig.pm", "package DistributionConfig; 1;\n" );
write_file( "$vendor/Config.pm", "require \$ENV{REAL_PERL_CONFIG};\nrequire DistributionConfig;\n1;\n" );
my $source = $workspace->directory . '/target.pl';
my $run    = { root => $root, project => $root, workspace => $workspace };
Test::Mutation::Runner::_prepare_work($run);    ## no critic (Subroutines::ProtectPrivateSubs)
my $job = { mutant => $mutant, tests => ['t/add.t'] };

delete local $ENV{PERL5LIB};
delete local $ENV{PERL5OPT};
for my $perl ( $^X, grep { defined && length } $ENV{TEST_MUTATION_SECOND_PERL} ) {
    subtest "$perl compiles the measured source" => sub {
        my $config = Test::Mutation::Pool::capture( [ $perl, '-MConfig', '-e', 'print $INC{q{Config.pm}}' ], $root );
        is $config->{exit}, 0, 'the selected interpreter supplies its own configuration' or diag $config->{errors};
        local $ENV{REAL_PERL_CONFIG} = $config->{output};
        $run->{perl} = $perl;
        for my $entry (
            [ plain  => q{package Example; sub small { $_[0] < 3 } 1;},                                        0 ],
            [ blocks => q{BEGIN { print "begin\n" } CHECK { print "check\n" } sub small { $_[0] < 3 }},        undef ],
            [ config => q{package Example; use Config (); sub version { return $Config::Config{version} } 1;}, 1 ],
            [ syntax => q{my $broken = ;},                                                                     undef ],
            [ phase  => q{BEGIN { die "phase failure\n" }},                                                    undef ],
          )
        {
            my ( $case, $text, $expected ) = @$entry;
            write_file( $source, "$text\n" );
            $run->{sources}{$path} = Test::Mutation::Source->from_bytes( path => $path, bytes => $text );
            delete $run->{source_reads}{$path};
            for my $option ( '-c', '-MO=Deparse', $case eq 'plain' ? ('-MO=Deparse,-p') : () ) {
                my $deparse = $option ne '-c';
                $run->{config} = Test::Mutation::Settings::of_call( { root => $root, equivalence => $deparse } );
                my $task    = Test::Mutation::Runner::_compile_task( $run, $job, 'syntax-original', $source, '-c' );   ## no critic (Subroutines::ProtectPrivateSubs)
                my @command = $task->{command}->@*;
                if ( $option =~ /,(-p)\z/ ) {
                    my $argument = $1;
                    $_ .= ",$argument" for grep { /\A-MO=/ } @command;
                }
                splice @command, 1, 0, "-I$vendor";
                local %ENV = ( %ENV, $task->{env}->%* );
                my $native = Test::Mutation::Pool::capture( [ $perl, "-I$vendor", $option, $source ], $task->{cwd} );
                my $actual = Test::Mutation::Pool::capture( \@command,                                $task->{cwd} );
                is $actual, $native, "$case preserves the output, warnings and exit of $option";
                next unless defined $expected;
                is $actual->{exit}, 0, "$case compiles successfully" or diag $actual->{errors};
                my $file = $task->{env}{TEST_MUTATION_COMPILER_INPUTS};
                next unless ok -f $file, "$case produces a compiler input record";
                my $record = Test::Mutation::Source::read_bytes($file);
                my $needle = 'm' . unpack( 'H*', $module );
                is !!( $record =~ /^\Q$needle\E$/m ), !!$expected, "$case records only the program's configuration";
            }
        }
    };
}
subtest 'a later compiler callback cannot certify an operand redirected by the source' => sub {
    my $library = $workspace->directory . '/callback';
    my $native  = Test::Mutation::Pool::capture( [ $^X, '-MB::Deparse', '-e', 'print $INC{q{B/Deparse.pm}}' ], $root );
    is $native->{exit}, 0, 'the selected Perl supplies the underlying deparser';
    local $ENV{REAL_PERL_DEPARSER}   = $native->{output};
    local $ENV{TEST_STARTING_INPUT}  = write_file( "$library/original",  "original\n" );
    local $ENV{TEST_ALTERNATE_INPUT} = write_file( "$library/alternate", "alternate\n" );
    local $ENV{TEST_CALLBACK_INPUT}  = $ENV{TEST_STARTING_INPUT};
    local $ENV{TEST_CALLBACK_NOTE}   = "$library/observed";
    write_file( "$library/RedirectInput.pm", "\$ENV{TEST_CALLBACK_INPUT} = \$ENV{TEST_ALTERNATE_INPUT};\n1;\n" );
    write_file( "$library/B/Deparse.pm",     <<'PERL' );
open my $note, '>', $ENV{TEST_CALLBACK_NOTE} or die $!;
print {$note} $ENV{TEST_CALLBACK_INPUT} or die $!;
close $note or die $!;
$ENV{TEST_CALLBACK_INPUT} = $ENV{TEST_STARTING_INPUT};
require $ENV{REAL_PERL_DEPARSER};
1;
PERL
    my $code = <<'PERL';
package Reads;
use RedirectInput ();
BEGIN {
    open my $in, '<', $ENV{TEST_CALLBACK_INPUT} or die $!;
    close $in or die $!;
}
1;
PERL
    write_file( $source, $code );
    $run->{perl}           = $^X;
    $run->{config}         = Test::Mutation::Settings::of_call( { root => $root } );
    $run->{sources}{$path} = Test::Mutation::Source->from_bytes( path => $path, bytes => $code );
    delete $run->{source_reads}{$path};
    my $task    = Test::Mutation::Runner::_compile_task( $run, $job, 'code-original', $source, '-MO=Deparse' );    ## no critic (Subroutines::ProtectPrivateSubs)
    my @command = $task->{command}->@*;
    splice @command, 1, 0, "-I$library";
    local %ENV = ( %ENV, $task->{env}->%* );
    is $ENV{TEST_MUTATION_COMPILER_READS}, 'e' . unpack( 'H*', 'TEST_CALLBACK_INPUT' ), 'the source names a file';
    my $measured = Test::Mutation::Pool::capture( \@command, $task->{cwd} );
    is $measured->{exit}, 0, 'the source and deparser both complete' or diag $measured->{errors};
    is Test::Mutation::Source::read_bytes( $ENV{TEST_CALLBACK_NOTE} ), $ENV{TEST_ALTERNATE_INPUT},
      'the deparser restores the original path after the source redirected it';
    ok !-e $ENV{TEST_MUTATION_COMPILER_INPUTS}, 'restoring the name after compilation leaves the input unbound';
};
ok $workspace->release(0), 'the inputs and generated backend can be removed';

subtest 'a source that checks for the deparser cannot certify its compiler comparison' => sub {
    my $project = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
    write_file( "$project/lib/Limit.pm", <<'PERL' );
package Limit;
BEGIN {
    require constant;
    constant->import('LIMIT', exists $INC{'B/Deparse.pm'} ? 100 : 7);
}
sub below { return $_[0] < LIMIT }
1;
PERL
    write_file( "$project/t/check.t", "use Test::More tests => 1; use Limit; ok Limit::below(1);\n" );
    for ( 1 .. 2 ) {
        my ($result) = run_fixture(
            $project,
            jobs    => 1,
            cache   => 1,
            shard   => '1/1',
            enable  => ['comparison-boundary'],
            disable => [qw(@removal arithmetic comparison-negation logical)]
        );
        my ($entry) = grep { $_->{mutant}->mutator eq 'comparison-boundary' } $result->entries->@*;
        is $entry->{status},            'Survived', 'the covering test can accept a changed boundary';
        is $entry->{compiled_digest},   undef,      'the program can distinguish the compile-time module set';
        is $result->measurement_digest, undef,      'the source cannot certify a report for merging';
        is $result->reused,             0,          'each run measures the comparison again';
    }
};
done_testing;
