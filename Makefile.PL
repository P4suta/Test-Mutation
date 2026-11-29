use 5.036;
use strict;
use warnings;
use ExtUtils::MakeMaker;

# cpanfile is the one place that declares requirements, and these two subroutines read its phases.
my %requirements = ( runtime => {}, test => {} );
my $phase        = 'runtime';

sub requires {
    my ( $module, $version ) = @_;
    $requirements{$phase}{$module} = defined $version ? $version : 0 if $requirements{$phase};
    return;
}

sub on {
    my ( $name, $declare ) = @_;
    my $outer = $phase;
    $phase = $name;
    $declare->();
    $phase = $outer;
    return;
}

do './cpanfile';
die "cannot read cpanfile: $@\n"                 if $@;
die "cpanfile declares no runtime requirement\n" if !%{ $requirements{runtime} };

my $windows = $^O eq 'MSWin32';

# An installation runs the quick tests, and EXTENDED_TESTING adds the end-to-end tests, which start many processes.
my @tests = ( 't/unit/*.t', 't/shim/*.t', 't/assumptions/*.t', $ENV{EXTENDED_TESTING} ? 't/e2e/*.t' : () );
my $home  = 'https://github.com/P4suta/Test-Mutation';

WriteMakefile(
    NAME             => 'Test::Mutation',
    ABSTRACT         => 'Measure which changes a Perl test suite detects',
    AUTHOR           => 'Yasunobu Sakashita',
    VERSION_FROM     => 'lib/Test/Mutation.pm',
    XS               => $windows ? { 'native/Mutation.xs.MSWin32' => 'Mutation.c' } : {},
    C                => $windows ? ['Mutation.c']                                   : [],
    H                => $windows ? ['native/job.h']                                 : [],
    MIN_PERL_VERSION => delete $requirements{runtime}{perl},
    EXE_FILES        => ['bin/mutation'],
    PREREQ_PM        => $requirements{runtime},
    TEST_REQUIRES    => $requirements{test},
    META_MERGE       => {
        'meta-spec' => { version => 2 },
        resources   => {
            repository => { type => 'git', url => "$home.git", web => $home },
            bugtracker => { web  => "$home/issues" },
        },
    },

    # The shim adds code to the debugger package of Perl, which the index must leave to Perl.
    META_ADD => {
        license  => [ 'mit', 'apache_2_0' ],
        no_index => { directory => [ 't', 'xt' ], package => ['DB'] },
    },
    test => { TESTS => join q{ }, @tests },

    # macOS records extended attributes in the archive, and GNU tar warns about each one when it unpacks.
    dist => { TARFLAGS => '--no-xattrs -cvf', COMPRESS => 'gzip --best --force' },
);

sub MY::postamble {
    return q{} unless $windows;
    return <<'MAKE';
Mutation.c : native/Mutation.xs.MSWin32 native/report.xsi $(XSUBPPDEPS)
	$(XSUBPPRUN) $(XSPROTOARG) $(XSUBPPARGS) $(XSUBPP_EXTRA_ARGS) native/Mutation.xs.MSWin32 > Mutation.xsc
	$(MV) Mutation.xsc Mutation.c
MAKE
}
