use v5.36;
use Test2::V0;
use lib 't/e2e/lib';
use Fixture qw(copy_of);
use Test::Mutation::Runner;
use Test::Mutation::Select;
use Test::Mutation::Settings;
use Test::Mutation::Store::History;

## no critic (Modules::RequireFilenameMatchesPackage)
{

    package Local::ExplicitSelection;

    sub matches ($self) { return $self->{matches} }
}
## use critic

my $root       = copy_of('calc');
my $config     = Test::Mutation::Settings::of_call( { root => $root } );
my $resolved   = Test::Mutation::Select::resolve( config => $config );
my $mutant     = $resolved->mutants->[0];
my $id         = $mutant->id;
my $historical = { $id => $mutant->path };

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'recheck preserves report output validation' => sub {
    my $arguments;
    no warnings qw(redefine);    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Store::History::undetected_scope = sub ( $actual_config, $paths ) {
        return { selected => [ { id => $id, path => $mutant->path } ], identifiers => [$id] };
    };
    local *Test::Mutation::Select::resolve = sub (%given) {
        $arguments = \%given;
        return $resolved;
    };

    my ( $named, $selection ) = Test::Mutation::Runner::_recheck( $config, { reports => 1 } );
    is $arguments->{reports}, 1, 'a report-producing recheck validates its output paths';
    isa_ok $named,                  ['Test::Mutation::Config'];
    isa_ok $selection->{selection}, ['Test::Mutation::Selection'];
};

## no critic (Subroutines::ProtectPrivateSubs)
subtest 'an unrelated explicit prefix does not hide a later historical mutant' => sub {
    my $outside  = 'ffffffffffff';
    my $request  = [ $outside, $id ];
    my $explicit = Test::Mutation::Settings::of_call( { root => $root, mutant => $request } );
    my $forwarded;
    no warnings qw(redefine);    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Test::Mutation::Settings::for_mutants = sub ( $actual_config, $ids, $since = undef ) {
        $forwarded = [@$ids];
        return $actual_config;
    };
    local *Test::Mutation::Select::resolve = sub (%given) {
        return bless { matches => { mutant => { requested => [$id] } } }, 'Local::ExplicitSelection';
    };

    my %wanted = Test::Mutation::Runner::_explicit_gaps( $explicit, $historical, $request );
    is $forwarded, [$id], 'only the historical prefix reaches selection';
    is \%wanted, { $id => 1 }, 'the later historical mutant remains requested';
};

done_testing;
