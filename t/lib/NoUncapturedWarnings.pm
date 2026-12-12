package NoUncapturedWarnings;
use strict;
use warnings;

# The harness loads this module into every test process through HARNESS_PERL_SWITCHES.
# A warning that the test process doesn't capture fails the test file, so a test that reads a wrong value can't keep passing.
# A test captures a warning on purpose with its own handler, such as a local $SIG{__WARN__} or the warnings tools of Test2.

my $owner    = $$;
my $switches = $ENV{HARNESS_PERL_SWITCHES};
my $count    = 0;

# Processes that the test starts, such as a nested prove in a fixture project, run without this module and its library.
# The library switch goes first and whole, since its directory can hold a space.
if ( defined $switches && $switches =~ /-MNoUncapturedWarnings\b/ ) {
    ( my $library = $INC{'NoUncapturedWarnings.pm'} ) =~ s{/NoUncapturedWarnings[.]pm\z}{};
    ( my $others  = $switches )                       =~ s{(?:\A|\s)-Mlib=\Q$library\E(?=\s|\z)}{ }g;
    my @kept = grep { $_ ne '-MNoUncapturedWarnings' } split q{ }, $others;
    if (@kept) { $ENV{HARNESS_PERL_SWITCHES} = join q{ }, @kept }    ## no critic (Variables::RequireLocalizedPunctuationVars)
    else       { delete $ENV{HARNESS_PERL_SWITCHES} }
}

# The handler stays for the whole process, so a later local handler of a test replaces it only for its own scope.
$SIG{__WARN__} = sub {    ## no critic (Variables::RequireLocalizedPunctuationVars)
    $count++ if $$ == $owner;
    print STDERR @_;
};

# A forked child keeps its own exit status, so only the test process itself fails.
END {
    if ( $$ == $owner && $count ) {
        print STDERR "# The test process printed $count uncaptured warning" . ( $count == 1 ? q{} : 's' ) . ".\n";
        $? = 255 if !$?;    ## no critic (Variables::RequireLocalizedPunctuationVars)
    }
}

1;
