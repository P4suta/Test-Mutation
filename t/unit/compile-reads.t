use v5.36;
use Test2::V0;
use Config qw(%Config);
use Cwd    ();
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Capability;
use Fixture        qw(run_fixture write_file);
use Test::Mutation ();
use Test::Mutation::Store::Key;
use Test::Mutation::Syntax::PPI;

sub reads ($source) {
    return scalar Test::Mutation::Syntax::PPI::compile_reads($source);
}

subtest 'reading a source file constructs one syntax tree for a simple phase block' => sub {
    my $constructor = PPI::Document->can('new');
    my $parses      = 0;
    no warnings 'redefine';
    local *PPI::Document::new = sub {
        ++$parses if caller eq 'Test::Mutation::Syntax::PPI';
        return $constructor->(@_);
    };
    is reads(q{BEGIN { open my $in, '<', 'limits' }}), [ [ file => 'limits' ] ], 'the operand is a literal file';
    is $parses,                                        1, 'the default source mode parses the block once';
};

subtest 'scheduled blocks identify the file operands of read-only open' => sub {
    is reads(q{BEGIN { open my $in, '<', $ENV{TABLE} or die $!; close $in }}), [ [ env => 'TABLE' ] ],
      'the target environment supplies one named input';
    is reads(q{UNITCHECK { CORE::open(my $in, '<:raw', '/data/file') }}), [ [ file => '/data/file' ] ],
      'a literal path and a PerlIO layer identify one input';
    is reads(q{BEGIN;}), undef, 'a phase declaration without a body supplies no read evidence';
    is reads(q{END { 1 } sub CHECK { open my $in, '<', 'limits' }}), [ [ file => 'limits' ] ],
      'a later explicit CHECK subroutine still runs during compilation';
    is reads(q{BEGIN { unshift @INC, $ENV{LIBRARY}; push @INC, '/opt/lib' }}), [],
      'the compiler already records literal and environment-derived include directories';
    is reads(q{sub load { open my $in, '<', make_path() } # BEGIN }), [],
      'runtime statements do not run in the compiler';
};

subtest 'the compiler cannot identify an indirect read from its operands' => sub {
    is reads(q{BEGIN { open my $in, '<', $ENV{TABLE} . '.other' }}), undef,
      'a path expression is not a single variable';
    is reads(q{BEGIN { read_table() }}), undef, 'a helper may run arbitrary code';
    is reads(q{BEGIN { $setting + 1 }}), undef,
      'a standalone arithmetic expression can invoke an overloaded operator during compilation';
    is reads(q{BEGIN { $ENV{TABLE} = '/other'; open my $in, '<', $ENV{TABLE} }}), undef,
      'the launch environment does not determine a reassigned variable';
    is reads(q{use lib (do { $ENV{TABLE} = 'alternate'; 'lib' }); BEGIN { open my $in, '<', $ENV{TABLE} }}), undef,
      'a parenthesized import argument can change the path before a phase block opens it';
};

subtest 'literal numeric guards have no external compiler inputs' => sub {
    is reads(q{BEGIN { my $limit = 2 + 3 * 4 }}),        [], 'a literal arithmetic assignment has no external input';
    is reads(q{BEGIN { die "broken\n" if 3 - 1 != 2 }}), [], 'a fixed arithmetic comparison reads no file';
    is reads(q{BEGIN { CORE::die 'broken' unless 2 <= 3 }}),        [],    'a fixed lower bound reads no file';
    is reads(q{BEGIN { die "broken\n" if 3 - read_limit() != 2 }}), undef, 'a call can read an external limit';
    is reads(q{BEGIN { die "broken\n" if -e '/outside' }}),         undef, 'a file test depends on the filesystem';
    is reads(q{BEGIN { die "@{[read_limit()]}" if 1 }}),            undef, 'the error message can execute code';
};

subtest 'an imported module must preserve an environment-derived file operand' => sub {
    my $at_load = sub ($source) { return scalar Test::Mutation::Syntax::PPI::compile_reads( $source, 1 ) };
    is $at_load->(q{package Data; use strict; sub count { return 3 } 1;}), [],
      'declarations and the module return value do not change a binding';
    is $at_load->(q{package Data; use constant LIMIT => 7; 1;}), [], 'a literal numeric constant has no outside input';
    is $at_load->(q{package Data; use constant LIMIT => read_limit(); 1;}), undef,
      'computing a constant can read an outside file';
    is $at_load->(q{package Data; use lib $ENV{CUSTOM}, $ENV{FALLBACK}; 1;}), [],
      'the target records both include directories supplied by named environment variables';
    is $at_load->(q{package Data; use lib $ENV{CUSTOM}, fallback(); 1;}), undef,
      'a computed fallback directory can read an outside file';
    is $at_load->(q{package Data; $ENV{TABLE} = 'other'; 1;}), undef, 'a file-scope assignment runs on import';
    is $at_load->(q{package Data; apply_settings(); 1;}),      undef, 'a file-scope helper can alter the environment';
    is $at_load->(q{package Data; require $ENV{SETTINGS_MODULE}; 1;}), undef,
      'a module selected by an environment variable can run load-time code';
    is $at_load->(q{package Data; use strict; sub choose { $ENV{TABLE} = 'other' } choose; 1;}), undef,
      'a bare call after a fixed import runs when the compiler loads the module';
    is $at_load->(q{package Data; sub import { $ENV{TABLE} = 'other' } 1;}), undef, 'an import hook executes on use';
    is $at_load->(q{package Data; use Settings apply_settings(); 1;}), undef, 'an import argument can execute a helper';
};

subtest 'a declaration of literal values gives one program under every setting' => sub {
    my $at_load =
      sub ($text) { return scalar Test::Mutation::Syntax::PPI::compile_reads( "package Data; $text 1;", 1 ) };
    is $at_load->($_), [], "$_ holds literal values"
      for q{our $VERSION = '0.01';}, q{our $VERSION = 0.01;}, q{my $name = "data";}, q{our @ISA = qw(Exporter);},
      q{our @EXPORT_OK = ( 'size', "name" );}, q{my $table = [ 'size' => 3 ];}, q{our $NAME = q(data);};
    is $at_load->($_), undef, "$_ holds another value"
      for q{our $VERSION = "$ENV{VERSION}";}, q{our $LIMIT = $ENV{LIMIT};}, q{our $SIZE = size();},
      q{our $SIZE = 1 + 2;}, q{our ($SIZE) = 3;}, q{local $ENV{TABLE} = 'other';}, q{our $VERSION;},
      q{$VERSION = '0.01';}, q{use Settings "$ENV{NAME}";};
};

subtest 'lexical changes to other features preserve native class declarations' => sub {
    my $reads = sub ($change) {
        my $source = "use experimental 'class'; $change class Model { method value { 7 } } 1;";
        return scalar Test::Mutation::Syntax::PPI::compile_reads( $source, 1 );
    };
    for my $change (
        q{use feature 'say';},
        q{no feature 'say';},
        q{use experimental 'signatures';},
        q{no experimental 'signatures';},
        q{no feature ();},
        q{no experimental;},
        q{require feature;},
        q{use feature ':5.36';},
        q{no v100.0;}
      )
    {
        is $reads->($change), [], "the class remains enabled after $change";
    }
    for my $change (
        q{no feature 'class';},
        q{no experimental 'class';},
        q{no feature;}, q{no feature ':all';},
        q{use v5.38;}
      )
    {
        is $reads->($change), undef, "the class syntax is no longer enabled after $change";
    }
    is $reads->(q{no experimental 'class'; use feature qw(say class);}), [], 'an explicit import enables class again';
};

subtest 'a compiler search path inside the project can resolve to an external library' => sub {
    local $ENV{PERL5OPT} = '-Mstrict';
    my $area     = PhysicalPath::temporary();
    my $project  = "$area/project";
    my $external = "$area/external";
    write_file( "$project/a-local/Local.pm", "package Local; sub floor () { 1 } 1;\n" );
    write_file( "$external/Defaults.pm",     "package Defaults; sub limit () { 3 } 1;\n" );
    my $search = $external;
    if ( Capability::has_directory_symlinks() ) {
        $search = "$project/z-defaults";
        symlink $external, $search or die "link compiler library: $!";
    }
    local $ENV{TEST_LOCAL_LIBRARY}  = "$project/a-local";
    local $ENV{TEST_LINKED_LIBRARY} = $search;
    my $source = <<'PERL';
package Bounds;
BEGIN { unshift @INC, $ENV{TEST_LOCAL_LIBRARY}, $ENV{TEST_LINKED_LIBRARY} }
use Local ();
use Defaults ();
sub inside { return Local::floor() < Defaults::limit() }
1;
PERL
    write_file( "$project/lib/Bounds.pm", $source );
    write_file( "$project/t/pass.t",      "use Test::More tests => 1; pass 'ready';\n" );
    my %compiled;
    my $compile = \&Test::Mutation::Runner::_compile_task;    ## no critic (Variables::ProtectPrivateVars)
    no warnings 'redefine';
    local *Test::Mutation::Runner::_compile_task = sub ( $run, $job, $kind, $file, $switch ) {    ## no critic (Variables::ProtectPrivateVars)
        die "repeated $kind for $file\n" if $compiled{$kind}{$file}++;
        return $compile->( $run, $job, $kind, $file, $switch );
    };
    my ($result) = run_fixture( $project, cache => 0, jobs => 1 );
    ok !exists $result->compiler_inputs->{ Test::Mutation::Store::Key::digest("$project/a-local") },
      'the ordinary library is already part of the project';
    is $result->compiler_inputs->{ Test::Mutation::Store::Key::digest($search) },
      Test::Mutation::Store::Key::tree( $external, [] ),
      'the compiler keeps the search binding and digests its physical target';
    if ( $search ne $external ) {
        ok !exists $result->compiler_inputs->{ Test::Mutation::Store::Key::digest($external) },
          'the physical target does not replace the observed binding';
    }

    my $vendor = "$area/distribution";
    local $ENV{PERL5LIB}               = join $Config{path_sep}, $vendor, grep { defined } $ENV{PERL5LIB};
    local $ENV{REAL_PERL_CONFIG}       = $INC{'Config.pm'};
    local $ENV{TEST_DISTRIBUTION_FILE} = write_file( "$area/distribution-data", "setting\n" );
    write_file( "$vendor/Config.pm", "require \$ENV{REAL_PERL_CONFIG};\nrequire DistributionDefaults;\n1;\n" );
    write_file( "$vendor/DistributionDefaults.pm", <<'PERL' );
package DistributionDefaults;
sub settings_file { return $ENV{TEST_DISTRIBUTION_FILE} }
open my $settings, '<', settings_file() or die $!;
our $value = <$settings>;
close $settings or die $!;
1;
PERL
    $source =~ s/^BEGIN \{ unshift \@INC, (.+) \}$/use lib $1;/m;
    write_file( "$project/lib/Bounds.pm", $source );
    %compiled = ();
    my ($opaque) = run_fixture( $project, cache => 0, jobs => 1 );
    is $opaque->baseline_failures,  [],    'the target can use the distribution configuration of its lib pragma';
    is $opaque->measurement_digest, undef, 'a file opened indirectly by the distribution prevents input certification';
};

subtest 'the interpreter names the modules that its configuration loads from its own library' => sub {
    my $area        = PhysicalPath::temporary();
    my $interpreter = "$area/interpreter";
    my $vendor      = "$area/vendor";
    write_file( "$vendor/Config.pm", <<'PERL' );
package Config;
our %Config = ( privlibexp => $ENV{TEST_INTERPRETER_LIBRARY}, archlibexp => undef, vendorlibexp => q{} );
require InterpreterSetting;
require OtherSetting;
1;
PERL
    my $setting = write_file( "$interpreter/InterpreterSetting.pm", "package InterpreterSetting; 1;\n" );
    write_file( "$vendor/OtherSetting.pm", "package OtherSetting; 1;\n" );
    local $ENV{TEST_INTERPRETER_LIBRARY} = $interpreter;
    local $ENV{PERL5LIB}                 = join $Config{path_sep}, $vendor, $interpreter;
    local $ENV{PERL5OPT}                 = '-MConfig';
    is Test::Mutation::Runner::_interpreter_configuration( $^X, $area ),    ## no critic (Subroutines::ProtectPrivateSubs)
      { Test::Mutation::Tree::absolute($setting) => 1 },
      'a module from the library of the interpreter belongs to its configuration';
    is Test::Mutation::Runner::_interpreter_configuration( "$area/missing-perl", $area ),    ## no critic (Subroutines::ProtectPrivateSubs)
      {}, 'an interpreter that cannot start names no module';
    write_file( "$vendor/Config.pm", "print qq{d$interpreter\\0m$setting};\ndie qq{broken configuration\\n};\n" );
    is Test::Mutation::Runner::_interpreter_configuration( $^X, $area ),                     ## no critic (Subroutines::ProtectPrivateSubs)
      {}, 'a configuration that fails names no module';

    # A probe that passed a bound ended early, so its list may lack a library that holds a listed module.
    my $listing = "d$interpreter\0m$setting";
    for my $bound ( undef, qw(timed_out overflowed) ) {
        no warnings 'redefine';
        local *Test::Mutation::Pool::capture = sub (@) {
            return {
                exit   => 0,
                signal => 0,
                output => $listing,
                errors => q{},
                ( defined $bound ? ( $bound => 1 ) : () )
            };
        };
        is Test::Mutation::Runner::_interpreter_configuration( $^X, $area ),    ## no critic (Subroutines::ProtectPrivateSubs)
          defined $bound ? {} : { Test::Mutation::Tree::absolute($setting) => 1 },
          defined $bound ? "a probe with $bound set names no module" : 'a complete listing names its module';
    }
};

subtest 'a module of the interpreter configuration keeps its reads outside the inputs' => sub {
    my $area = PhysicalPath::temporary();
    my $source =
      "package Defaults;\nsub settings_file { return 'settings' }\nopen my \$in, '<', settings_file() or die;\n1;\n";
    my $listed = write_file( "$area/listed/Defaults.pm", $source );
    my $other  = write_file( "$area/other/Defaults.pm",  $source );
    my $run    = { interpreter_configuration => { Test::Mutation::Tree::absolute($listed) => 1 } };
    ## no critic (Subroutines::ProtectPrivateSubs)
    is Test::Mutation::Runner::_loaded_read_operands( $run, $other ), q{?},
      'another module that shows a read stays unknown';
    is Test::Mutation::Runner::_loaded_read_operands( $run, $listed ), q{}, 'the configuration module shows no read';

    my $phase        = "package Settings;\nBEGIN { observe() if 2 > 1 }\n1;\n";
    my $phase_other  = write_file( "$area/other/Settings.pm",  $phase );
    my $phase_listed = write_file( "$area/listed/Settings.pm", $phase );
    $run->{interpreter_configuration}{ Test::Mutation::Tree::absolute($phase_listed) } = 1;
    is Test::Mutation::Runner::_loaded_read_operands( $run, $phase_other ), q{q},
      'another module with code beyond declarations keeps its mark';
    is Test::Mutation::Runner::_loaded_read_operands( $run, $phase_listed ), q{},
      'the configuration module adds no mark, as a core module adds none';
    ## use critic
};

subtest 'a file opened by the configuration of the interpreter leaves the inputs known' => sub {
    local $ENV{PERL5OPT} = '-Mstrict';
    my $area      = PhysicalPath::temporary();
    my $project   = "$area/project";
    my $vendor    = "$area/vendor";
    my $library   = "$area/interpreter-vendor";
    my $libraries = join $Config{path_sep}, $vendor, $library, grep { defined } $ENV{PERL5LIB};
    local $ENV{PERL5LIB}                 = $libraries;
    local $ENV{REAL_PERL_CONFIG}         = $INC{'Config.pm'};
    local $ENV{TEST_INTERPRETER_LIBRARY} = $library;
    local $ENV{TEST_DISTRIBUTION_FILE}   = write_file( "$area/distribution-data", "setting\n" );
    write_file( "$vendor/Config.pm", <<'PERL' );
require $ENV{REAL_PERL_CONFIG};
my %copy = %Config::Config;
untie %Config::Config;
%Config::Config = ( %copy, vendorarchexp => $ENV{TEST_INTERPRETER_LIBRARY} );
require InterpreterDefaults;
1;
PERL
    write_file( "$library/InterpreterDefaults.pm", <<'PERL' );
package InterpreterDefaults;
sub settings_file { return $ENV{TEST_DISTRIBUTION_FILE} }
open my $settings, '<', settings_file() or die $!;
our $value = <$settings>;
close $settings or die $!;
1;
PERL
    write_file( "$project/lib/Bounds.pm",
        "package Bounds;\nuse lib \$ENV{TEST_INTERPRETER_LIBRARY};\nsub inside { return \$_[0] < 3 }\n1;\n" );
    write_file( "$project/t/bounds.t", "use Test::More tests => 1;\nuse Bounds;\nok Bounds::inside(1);\n" );
    my ($result) = run_fixture( $project, cache => 0, jobs => 1 );
    is $result->baseline_failures,    [],    'the target can use the configuration of the interpreter';
    isnt $result->measurement_digest, undef, 'the read of the interpreter configuration leaves the inputs known';
};

subtest 'a mutant that empties the file operand supplies its own compile-time inputs' => sub {
    my $root = PhysicalPath::temporary();
    write_file( "$root/limit.dat",    "7\n" );
    write_file( "$root/lib/Bound.pm", <<'MODULE' );
package Bound;
BEGIN {
    open my $input, '<', 'limit.dat';
    my $limit = 0 + <$input>;
    close $input;
    require constant;
    constant->import('LIMIT', $limit);
}
sub limit { return LIMIT() }
1;
MODULE
    write_file( "$root/t/check.t", "use Test::More tests => 1; use Bound; ok defined Bound::limit();\n" );
    my $changes = Test::Mutation::mutants( root => $root, enable => ['string-literal'] );
    my ($emptied) = grep { $_->original eq q{'limit.dat'} && $_->replacement eq q{''} } @$changes;
    my ($result) =
      run_fixture( $root, cache => 0, jobs => 1, enable => ['string-literal'], mutant => [ $emptied->id ] );
    my $entry = $result->entries->[0];
    is $entry->{status}, 'Survived', 'the test accepts the default value after the open fails';
    ok defined $result->measurement_digest, 'the original program has a known file operand';
    is $entry->{compiled_digest}, undef, 'the mutant cannot certify its empty operand with the original file';
};

subtest 'a job without tests leaves the original compilation in the project' => sub {
    my $root = PhysicalPath::temporary();
    write_file( "$root/limit.dat",    "7\n" );
    write_file( "$root/lib/Bound.pm", <<'MODULE' );
package Bound;
BEGIN {
    open my $input, '<', 'limit.dat';
    my $limit = 0 + <$input>;
    close $input;
    require constant;
    constant->import('LIMIT', $limit);
}
sub unreached { return 1 + 1 }
sub limit { return LIMIT() + 1 }
1;
MODULE
    write_file( "$root/t/check.t", "use Test::More tests => 1; use Bound; ok defined Bound::limit();\n" );
    my %sum =
      map { $_->from->[0] => $_ } grep { $_->mutator eq 'arithmetic' } Test::Mutation::mutants( root => $root )->@*;
    my ( $unreached, $survivor ) = @sum{ 9, 10 };

    # The job of the unreached mutant asks for the original compilation first, and the survivor reads its result.
    my ($result) = run_fixture( $root, cache => 0, jobs => 1, mutant => [ $unreached->id, $survivor->id ] );
    my %entry = map { $_->{mutant}->id => $_ } $result->entries->@*;
    is [ map { $entry{ $_->id }{status} } $unreached, $survivor ], [ 'NoCoverage', 'Survived' ],
      'no test reaches the first mutant, and the test accepts the second';
    ok defined $result->measurement_digest,              'the original program keeps its known file operand';
    ok defined $entry{ $survivor->id }{compiled_digest}, 'the survivor gets the code of its compilation';
    is $entry{ $unreached->id }{compiled_digest}, undef, 'the unreached mutant compiles away from the file';
};

subtest 'standalone compilation records the external file used by an explicit BEGIN subroutine' => sub {
    my $area = PhysicalPath::temporary();
    my $root = "$area/project";
    local $ENV{PERL5OPT}            = '-Mstrict';
    local $ENV{TEST_COMPILER_LIMIT} = write_file( "$area/limit", "4\n" );
    write_file( "$root/lib/Bound.pm", <<'PERL' );
package Bound;
use warnings 'numeric', 'uninitialized';
sub BEGIN {
    open my $input, '<', $ENV{TEST_COMPILER_LIMIT} or die $!;
    my $limit = 0 + <$input>;
    close $input or die $!;
    require constant;
    constant->import('LIMIT', $limit);
}
sub below { return $_[0] < LIMIT }
1;
PERL
    write_file( "$root/t/check.t", "use Test::More tests => 1; use Bound; ok Bound::below(3);\n" );
    my ($result) = run_fixture( $root, cache => 0, jobs => 1 );
    is $result->baseline_failures, [], 'the target Perl compiles and uses the constant';
    is $result->compiler_inputs->{ Test::Mutation::Store::Key::digest("$area/limit") },
      Test::Mutation::Store::Key::file("$area/limit"), 'the report binds the external bytes used for the constant';
};

subtest 'an import can redirect a relative input before the compiler opens it' => sub {
    my $area = PhysicalPath::temporary();
    my $root = "$area/project";
    local $ENV{TEST_LIMIT_DIRECTORY} = "$area/data";
    write_file( "$root/limit", "3\n" );
    my $enter = q{$ENV{TEST_PREVIOUS_DIRECTORY} = Cwd::getcwd(); chdir $ENV{TEST_LIMIT_DIRECTORY} or die $!};
    my $leave = q{chdir $ENV{TEST_PREVIOUS_DIRECTORY} or die $!};
    my $read  = <<'PERL';
BEGIN {
    open my $input, '<', 'limit' or die $!;
    my $limit = 0 + <$input>;
    close $input or die $!;
    require constant;
    constant->import('LIMIT', $limit);
}
PERL
    my $source = sub ( $before, $after ) {
        write_file( "$root/lib/Bound.pm", join "\n", 'package Bound;',
            'use Cwd ();', $before, $read, $after, 'sub below { return $_[0] < LIMIT }', "1;\n" );
    };
    $source->( "use warnings do { $enter; 'numeric' };", "use warnings do { $leave; 'numeric' };" );
    write_file( "$root/t/check.t", "use Test::More tests => 1; use Bound; ok !Bound::below(7);\n" );
    my $boundary = sub ($cache) {
        my ($result) = run_fixture(
            $root,
            cache   => $cache,
            jobs    => 1,
            shard   => '1/1',
            enable  => ['comparison-boundary'],
            disable => [qw(@removal arithmetic comparison-negation logical)]
        );
        my ($entry) = grep { $_->{mutant}->mutator eq 'comparison-boundary' } $result->entries->@*;
        return [ $entry->{status}, $result->cache_mismatch, $entry->{compiled_digest} ];
    };
    write_file( "$area/data/limit", "7\n" );
    is $boundary->(1), [ 'Killed', 0, undef ], 'the test distinguishes strict comparison at seven';
    write_file( "$area/data/limit", "5\n" );
    is $boundary->(1), [ 'Survived', 0, undef ], 'the changed limit invalidates the old verdict before cache sampling';
    is $boundary->(0), [ 'Survived', 0, undef ], 'fresh tests agree with the cached run';

    local $ENV{PERL5LIB} = join $Config{path_sep}, "$area/imports", grep { defined } $ENV{PERL5LIB};
    write_file( "$area/imports/Enter.pm", "package Enter; use Cwd (); $enter; 1;\n" );
    write_file( "$area/imports/Leave.pm", "package Leave; $leave; 1;\n" );
    $source->( 'use Enter ();', 'use Leave ();' );
    is $boundary->(1), [ 'Survived', 0, undef ], 'an imported module can redirect the same literal input';
    write_file( "$area/data/limit", "7\n" );
    is $boundary->(1), [ 'Killed', 0, undef ], 'the previous survival cannot be reused after the data changes';
};

subtest 'a detecting test depends on the file read by an imported constant' => sub {
    my $area = PhysicalPath::temporary();
    my $root = "$area/project";
    local $ENV{PERL5OPT}          = '-Mstrict';
    local $ENV{PERL5LIB}          = join $Config{path_sep}, "$area/modules", grep { defined } $ENV{PERL5LIB};
    local $ENV{TEST_IMPORTED_MAX} = write_file( "$area/data/limit", "7\n" );
    write_file( "$area/modules/Threshold.pm", <<'PERL' );
package Threshold;
BEGIN {
    open my $input, '<', $ENV{TEST_IMPORTED_MAX} or die $!;
    my $limit = 0 + <$input>;
    close $input or die $!;
    require constant;
    constant->import('LIMIT', $limit);
}
1;
PERL
    write_file( "$root/lib/Bound.pm", <<'PERL' );
package Bound;
use Threshold ();
sub first { return $_[0] < Threshold::LIMIT() }
sub second { return $_[0] < Threshold::LIMIT() }
1;
PERL
    write_file( "$root/lib/Plain.pm", q{package Plain; sub below { return $_[0] < 1 } 1;} );
    write_file( "$root/t/check.t",    <<'PERL' );
use Test::More tests => 3;
use Bound;
use Plain;
ok !Bound::first(7);
ok !Bound::second(7);
ok !Plain::below(1);
PERL
    my $measure = sub ($cache) {
        my ($result) = run_fixture(
            $root,
            cache   => $cache,
            jobs    => 2,
            shard   => '1/1',
            enable  => ['comparison-boundary'],
            disable => [qw(@removal arithmetic comparison-negation logical)]
        );
        return $result;
    };
    my $statuses = sub ($result) {
        return [ map { $_->{status} } $result->entries->@* ];
    };
    my $cold = $measure->(1);
    is $statuses->($cold), [ ('Killed') x 3 ], 'the test detects each changed boundary';
    is $cold->compiler_inputs->{ Test::Mutation::Store::Key::digest( $ENV{TEST_IMPORTED_MAX} ) },
      Test::Mutation::Store::Key::file( $ENV{TEST_IMPORTED_MAX} ), 'the report identifies the external operand';
    is $cold->stats->{compiles}, 2, 'the reader shares its discovery and binding and the plain source needs neither';
    my $same = $measure->(1);
    is [ $same->reused, $same->stats->{compiles} ], [ 3, 0 ], 'verified inputs need no repeat compiler process';
    write_file( $ENV{TEST_IMPORTED_MAX}, "5\n" );
    my $warm  = $measure->(1);
    my $fresh = $measure->(0);
    is $statuses->($fresh), [ 'Survived', 'Survived', 'Killed' ], 'the new limit changes the two dependent verdicts';
    is $statuses->($warm),  $statuses->($fresh),           'cached and fresh runs agree after the external change';
    is [ $warm->reused, $warm->cache_mismatch ], [ 1, 0 ], 'only the independent verdict is eligible for sampling';
};

subtest 'a run names the sources whose compiler inputs stay unknown' => sub {
    my $warning = Test::Mutation::Message::warning('compiler-inputs-unknown');
    my $root    = PhysicalPath::temporary();
    write_file( "$root/lib/Fixed.pm", "package Fixed;\nuse strict;\nsub one { return \$_[0] + 1 }\n1;\n" );
    write_file( "$root/t/sum.t",      "use Test::More tests => 1; use Fixed; is Fixed::one(1), 2;\n" );
    my ($known) = run_fixture( $root, cache => 0, jobs => 1 );
    is $known->unknown_compiler_inputs,                  undef, 'a run of known compiler inputs lists no source';
    is [ grep { $_ eq $warning } $known->warnings->@* ], [],    'and the run prints no warning for them';
    ok defined $known->measurement_digest, 'and the run keeps its measurement digest';

    for my $name (qw(Sized Measured)) {
        my $module = "package $name;\nuse strict;\nour \$SIZE = -s __FILE__;\nsub two { return \$_[0] + 2 }\n1;\n";
        write_file( "$root/lib/$name.pm", $module );
    }
    write_file( "$root/t/sum.t", <<'PERL' );
use Test::More tests => 3;
use Fixed;
use Sized;
use Measured;
is Fixed::one(1),    2;
is Sized::two(1),    3;
is Measured::two(1), 3;
PERL
    my ($unknown) = run_fixture( $root, cache => 0, jobs => 1 );
    is $unknown->unknown_compiler_inputs, [ 'lib/Measured.pm', 'lib/Sized.pm' ],
      'a read that a source shows leaves its compiler inputs unknown, and the result lists the sources in order';
    is [ grep { $_ eq $warning } $unknown->warnings->@* ], [$warning], 'the run prints one warning for both sources';
    is $unknown->measurement_digest,                       undef,      'and the run drops its measurement digest';
};

subtest 'the compilation of a mutant alone can leave the compiler inputs unknown' => sub {
    my $reader   = \&Test::Mutation::Runner::_unknown_compiler_inputs;    ## no critic (Variables::ProtectPrivateVars)
    my %compiled = ( 'lib/A.pm' => { inputs => {} } );
    is scalar $reader->( { original_compile => \%compiled } ), undef, 'a run that keeps its digest lists nothing';
    is $reader->( { original_compile => \%compiled, missing_compiler_inputs => 1 } ), [],
      'a run that drops its digest for a mutant lists no source';
};

done_testing;
