use v5.36;
use Test2::V0;
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Fixture qw(write_file);
use Raised;
use Test::Mutation::Mutant::Generator;
use Test::Mutation::Select;
use Test::Mutation::Settings;

# A runner entry, a verdict, and a saved result each belong to one identifier, so two mutants with one would share them.
subtest 'a run whose mutants share an identifier stops before any test runs' => sub {
    my $root = PhysicalPath::temporary();
    write_file( "$root/lib/Pair.pm", "package Pair;\nsub one { return 1 + 2 }\n\nsub two { return 3 + 4 }\n1;\n" );
    write_file( "$root/t/pair.t",    "use Test::More;\nok 1;\ndone_testing;\n" );
    my $config  = Test::Mutation::Settings::of_call( { root => $root, cache => 0 } );
    my @mutants = Test::Mutation::Select::resolve( config => $config )->mutants->@*;
    my ($first) = grep { $_->from->[0] == 2 } @mutants;
    my ($later) = grep { $_->from->[0] == 4 } @mutants;
    ok $first && $later, 'both subroutines hold mutants with distinct identifiers';

    # The later subroutine gets the identifier of the first mutant, and every other mutant keeps its own.
    my $id = \&Test::Mutation::Mutant::Generator::_id;    ## no critic (Variables::ProtectPrivateVars)
    no warnings 'redefine';
    local *Test::Mutation::Mutant::Generator::_id = sub (@site) {    ## no critic (Variables::ProtectPrivateVars)
        my $given = $id->(@site);
        return $given eq $later->id ? $first->id : $given;
    };
    is Raised::error( sub { Test::Mutation::Select::resolve( config => $config ) } ),
      'lib/Pair.pm:2 and lib/Pair.pm:4 share the mutant identifier ' . $first->id . "\n",
      'the two mutants name their own lines and stop the selection as a defect of the tool';
};

done_testing;
