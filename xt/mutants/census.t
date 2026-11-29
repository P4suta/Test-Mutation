use v5.36;
use Test2::V0;
use List::Util qw(sum0);
use lib 't/lib';
use Census;
use Gate;
use Library;
use Oracle;
use Test::Mutation::Host;

# The census of every installed module.
# The fast gate holds the keys that the corpus, the fixtures, and the tool itself show, and this run adds the keys of real code.

my $workers = Test::Mutation::Host::processors()->{count};

sub census_of (@paths) {
    return Census::summary(
        Oracle::each_file( \@paths, $workers, sub ($path) { return Census::records( Oracle::file_source($path) ) } ) );
}

subtest 'the census rejects a construct of real code that the fast gate never reads' => sub {
    my %near = ( observed => { 'operator +' => 9, 'word elsif' => 2 }, claimed => { 'operator +' => 9 } );
    my %far  = ( observed => { 'operator +' => 5, 'word elsif' => 4, 'word wantarray' => 1 }, claimed => {} );
    is Census::installed_gaps( \%far, \%near, {} ), ['no mutant covers word wantarray, and no reason declines it'],
      'only the uncovered word absent from the fast corpus needs a reason here';
    is Census::installed_gaps( \%far, \%near,
        { 'word wantarray' => 'fixture reason', 'word absent' => 'fixture reason' } ),
      [], 'a reason for the installed word covers it and an absent word belongs to the fast census';
};

my @files = Library::modules('local/lib/perl5')->@*;
my $near  = census_of( map { Library::modules($_)->@* } 't/corpus', 't/fixtures', 'lib' );
my $far   = census_of(@files);

note sprintf '%-28s %8d observed, %8d claimed', $_, $far->{observed}{$_}, $far->{claimed}{$_} || 0
  for sort keys $far->{observed}->%*;
note sprintf '%-28s %7d statements, %7d without a change, %7d with every change refused', $_,
  $far->{statements}{$_}->@{qw(all bare refused)}
  for sort keys $far->{statements}->%*;
note sprintf '%s: %d of %d statements without a change', $_->@* for Census::barest_files( $far, 20 );
note "$far->{unplaced} tokens stand where PPI does not place them";
note
  "PPIx::Regexp read $far->{patterns} patterns and fails on $far->{unparsed}, and the analysis counts $far->{dropped} as left out";

is Census::installed_gaps( $far, $near, Census::declined() ), [],
  'every new construct has a decision and each installed mutant agrees with the declined table';
Gate::findings( 'mutants-statements-installed',
    [ map { "no mutant touches a statement of the class $_" } Census::bare_classes($far)->@* ] );
Gate::findings(
    'mutants-dropped-installed',
    [
        ( $far->{unplaced} ? 'PPI places a token on another text, and the census leaves it out' : () ),
        Census::uncounted($far)->@*,
    ]
);
Gate::checked( 'patterns that PPIx::Regexp read', $far->{patterns},                    at_least => 4000 );
Gate::checked( 'files',                           scalar @files,                       at_least => 1200 );
Gate::checked( 'keys',                            scalar keys $far->{observed}->%*,    at_least => 200 );
Gate::checked( 'tokens',                          sum0( values $far->{observed}->%* ), at_least => 2_000_000 );
Gate::checked( 'statements', sum0( map { $_->{all} } values $far->{statements}->%* ),  at_least => 250_000 );

done_testing;
