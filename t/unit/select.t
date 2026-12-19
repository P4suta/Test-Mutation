use v5.36;
use Test2::V0;
use Config            qw(%Config);
use Cwd               ();
use Digest::SHA       ();
use File::Spec        ();
use File::Spec::Win32 ();
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Capability;
use Fixture qw(copy_of with_driver_shims write_file);
use Raised;
use Test::Mutation::Merge;
use Test::Mutation::Select;
use Test::Mutation::Selection;
use Test::Mutation::Runner;
use Test::Mutation::Settings;

my $root  = PhysicalPath::temporary();
my @files = qw(lib/A.pm lib/Nested/B.pm library/C.pm);
push @files, 'lib/Nested/lib/Again.pm';
push @files, 'lib/Time:Now.pm' if $Config{osname} ne 'MSWin32';
write_file( "$root/$_", "1;\n" ) for @files, 'lib/other.txt';

sub selection (@operands) {
    return Test::Mutation::Select::paths( $root, \@operands, \@files );
}

subtest 'a source operand must resolve before its name can match the inventory' => sub {
    my $operand  = 'lib/A.pm:2';
    my $file     = Test::Mutation::Tree::absolute( 'lib/A.pm', $root );
    my $physical = Test::Mutation::Tree->can('physical');
    no warnings 'redefine';
    local *Test::Mutation::Tree::physical = sub ($path) {
        return if $path eq $file;
        return $physical->($path);
    };
    is Raised::error( sub { selection($operand) } ),
      [ 'usage', 'path-selector-invalid', "invalid path selection $operand: the path does not exist" ],
      'an existing source with an unavailable physical path reports the original operand';
};

subtest 'directory and file links select source paths under their physical project' => sub {
    my $directory = PhysicalPath::temporary();
    my $project   = "$directory/project";
    write_file( "$project/lib/Linked.pm", "package Linked;\nsub value { 7 }\n1;\n" );
    my $location = $project;
    my $dirs     = Capability::has_directory_symlinks();
    if ($dirs) {
        $location = "$directory/alias";
        symlink $project, $location or die "link project: $!";
    }
    my $files   = Capability::has_file_symlinks();
    my $operand = 'lib/Linked.pm:2';
    if ($files) {
        symlink 'lib/Linked.pm', "$project/picked" or die "link source: $!";
        $operand = 'picked:2';
    }
    my $config = Test::Mutation::Settings::of_call( { root => $location } );
    my $wanted = { 'lib/Linked.pm' => [ [ 2, 2 ] ] };
    is Test::Mutation::Select::paths( $location, [$operand], ['lib/Linked.pm'] ), $wanted,
      'path selection resolves the root and the source';
    is Test::Mutation::Select::operand_paths( $config, [$operand] ), $wanted,
      'the command can select an operand before acquiring a workspace';
    my $selected = Test::Mutation::Select::resolve( config => $config, operands => [$operand] );
    is $selected->project,            $project, 'the public selection identifies the physical project';
    is $selected->selection->{paths}, $wanted,  'the resolved selection retains the requested source line';

    write_file( "$project/shared/Real.pm", "package Real;\nsub value { 7 }\n1;\n" );
    if ($dirs) {
        symlink "$project/shared", "$project/mounted" or die "link source directory: $!";
        is Test::Mutation::Select::paths( $project, ['mounted/Real.pm:2'], ['shared/Real.pm'] ),
          { 'shared/Real.pm' => [ [ 2, 2 ] ] },
          'a path through an undiscovered directory link selects its resolved source';
    }
    return unless $files;
    symlink '../shared/Real.pm', "$project/lib/Alias.pm" or die "link discovered source: $!";
    my $linked = { 'lib/Alias.pm' => [ [ 2, 2 ] ] };
    is Test::Mutation::Select::paths( $project, ['lib/Alias.pm:2'], [qw(lib/Alias.pm shared/Real.pm)] ), $linked,
      'the discovered link name takes precedence when both names appear';
    is Test::Mutation::Select::operand_paths( $config, ['lib/Alias.pm:2'] ), $linked,
      'a discovered file link can be selected when its target is outside the source globs';
};

is selection(), {}, 'no operands';
is selection( 'lib/A.pm:1-2,4', './lib/A.pm:7' ),
  { 'lib/A.pm' => [ [ 1, 2 ], [ 4, 4 ], [ 7, 7 ] ] }, 'repeated file operands combine ranges';
is selection("$root/lib/A.pm"),   { 'lib/A.pm' => [] },           'an absolute file names the same project source';
is selection("$root/lib/A.pm:3"), { 'lib/A.pm' => [ [ 3, 3 ] ] }, 'an absolute path accepts a line range';
my $directory = { map { $_ => [] } grep { m{\Alib/} } @files };
is selection('lib'), $directory, 'the directory stops at a path component boundary';
is selection( 'lib/A.pm:3', 'lib' ),        $directory, 'a directory expands a previous range to the entire file';
is selection( 'lib',        'lib/A.pm:3' ), $directory, 'a range leaves a previous complete file selection intact';
is selection( 'lib/A.pm',   'lib' ), $directory, 'an already selected file leaves later directory matches eligible';
is selection(q{.}), { map { $_ => [] } @files }, 'the project directory includes every source';

if ( $Config{osname} ne 'MSWin32' ) {
    is selection('lib/Time:Now.pm'),   { 'lib/Time:Now.pm' => [] }, 'an existing filename can contain a colon';
    is selection('lib/Time:Now.pm:3'), { 'lib/Time:Now.pm' => [ [ 3, 3 ] ] }, 'only the final colon introduces a range';
}

subtest 'Windows relative paths match the source inventory' => sub {
    no warnings qw(once redefine);
    local *File::Spec::abs2rel  = sub ( $class, @absolute ) { return File::Spec::Win32->abs2rel(@absolute) };
    local *File::Spec::splitdir = sub ( $class, $path ) { return File::Spec::Win32->splitdir($path) };
    is selection('lib/Nested/B.pm:2-4'), { 'lib/Nested/B.pm' => [ [ 2, 4 ] ] }, 'a Windows file keeps its range';
    is selection('lib/Nested'), { 'lib/Nested/B.pm' => [], 'lib/Nested/lib/Again.pm' => [] },
      'a Windows directory selects its descendants';
};

for my $operand ( q{}, qw(absent lib/other.txt lib:1 lib/A.pm: lib/A.pm:0 lib/A.pm:1-0 lib/A.pm:3-2 lib/A.pm:x),
    'lib/A.pm:1,' )
{
    my $error = Raised::error( sub { selection($operand) } );
    is $error->[1], 'path-selector-invalid', "refuse '$operand' as a selection";
    like $error->[2], qr/\Q$operand\E/, 'the diagnostic names the input';
}

subtest 'the selection carries matching files, mutants and the bytes that produced them' => sub {
    my $project = PhysicalPath::temporary();
    my $text    = "package Example;\r\nsub add { return \$_[0] + \$_[1] }\r\n1;\r\n";
    write_file( "$project/lib/Example.pm", $text );
    write_file( "$project/t/one.t",        "use Test::More tests => 1;\nok 1;\n" );
    my $resolve = sub (%settings) {
        return Test::Mutation::Select::resolve(
            config => Test::Mutation::Settings::of_call( { root => $project, %settings } ) );
    };
    is Raised::error( sub { $resolve->( source_exclude => ['t/one.t'] ) } )->[1], 'glob-unmatched',
      'an existing test outside the source selection cannot satisfy a source exclusion';
    is Raised::error( sub { $resolve->( test_exclude => ['lib/Example.pm'] ) } )->[1], 'glob-unmatched',
      'an existing source outside the test selection cannot satisfy a test exclusion';
    my $whole = $resolve->();
    is $whole->project, $project,    'the project is absolute';
    is $whole->tests,   ['t/one.t'], 'tests are project relative';
    is $whole->digests, { 'lib/Example.pm' => Digest::SHA::sha256_hex($text) },
      'the digest includes the original CRLF bytes';
    is $whole->narrowed, 0, 'defaults cover the project';
    is $whole->matches, {}, 'no explicit pattern was supplied';
    my ($add)  = grep { $_->description eq 'replaced + with -' } $whole->mutants->@*;
    my $prefix = substr $add->id, 0, 8;
    my $part   = $resolve->( source => ['lib/**/*.pm'], mutant => [ $prefix, $add->id ], shard => '2/2' );
    is $part->narrowed, 1, 'a chosen prefix narrows a measurement';
    is $part->selection, { mutants => [ $prefix, $add->id ] }, 'the report retains each requested identifier in order';
    is $part->matches,
      {
        source => { 'lib/**/*.pm' => ['lib/Example.pm'] },
        mutant => { $prefix       => [ $add->id ], $add->id => [ $add->id ] }
      },
      'the selection keeps the matches for every explicit request';
    is $part->inventory, { mutants => 1, digest => Digest::SHA::sha256_hex( $add->id ) },
      'both prefixes identify one mutant before sharding';
    is $part->mutants,                                              [], 'the other shard has no work';
    is $resolve->( source_exclude => ['lib/Example.pm'] )->mutants, [], 'a matched exclusion can remove every source';
    is Raised::error( sub { $resolve->( source => [ 'lib/Example.pm', 'lib/Gone.pm' ] ) } )->[1], 'glob-unmatched',
      'each explicit pattern must match';
    is Raised::error( sub { $resolve->( test_exclude => ['t/gone.t'] ) } )->[1], 'glob-unmatched',
      'an unmatched test exclusion fails as well';
    is Raised::error( sub { $resolve->( mutant => [ $add->id, 'z' ] ) } )->[1], 'mutant-unknown',
      'an earlier match cannot hide a bad prefix';
    my $clean    = PhysicalPath::temporary();
    my $defaults = Test::Mutation::Settings::of_call( { root => $clean } );
    is Test::Mutation::Select::resolve( config => $defaults )->mutants, [], 'the default globs may select nothing';
    my $explicit = Test::Mutation::Settings::of_call( { root => $clean, source => $defaults->source } );
    is Raised::error( sub { Test::Mutation::Select::resolve( config => $explicit ) } )->[1], 'glob-unmatched',
      'writing the default pattern explicitly requires a match';
    {
        my @lookups;
        no warnings 'redefine';
        local *Test::Mutation::Git::changed = sub ( $directory, $revision ) {
            push @lookups, [ $directory, $revision ];
            return {};
        };
        for my $since ( undef, '0' ) {
            my $config =
              Test::Mutation::Settings::of_call( { root => $project, defined $since ? ( since => $since ) : () } );
            my $prepared =
              Test::Mutation::Select::resolve( config => $config, changed => { 'lib/Example.pm' => [ [ 2, 2 ] ] } );
            is $prepared->inventory, $whole->inventory, 'prepared changed lines select the mutants on that line';
            is Test::Mutation::Select::resolve( config => $config, changed => {} )->mutants, [],
              'a prepared empty diff selects no mutants';
            my $discovered = Test::Mutation::Select::resolve( config => $config );
            is $discovered->mutants, defined $since ? [] : $whole->mutants,
              'a revision without prepared lines uses the Git diff';
            is $discovered->selection, defined $since ? { since => $since } : {},
              'the report identifies the requested revision';
        }
        is \@lookups, [ [ $project, '0' ] ], 'only the revision without prepared lines requires Git';
    }
    my $as_output = sub ( $format, $directory, $summary = undef ) {
        my $config = Test::Mutation::Settings::of_call(
            {
                root       => $project,
                format     => [ $format eq 'github' ? () : $format ],
                github     => $format eq 'github',
                report_dir => $directory
            }
        );
        return Test::Mutation::Select::resolve( config => $config, reports => 1, summary => $summary );
    };
    is Raised::error( sub { $as_output->( 'json', 'lib/Example.pm/reports' ) } )->[1], 'directory-uncreatable',
      'an ordinary file cannot contain the report directory';
    is Raised::error( sub { $as_output->( 'github', 'reports', 'absent/summary.md' ) } )->[1], 'file-unwritable',
      'the summary must have an existing writable parent';
    is $as_output->( 'json', 'future/nested' )->inventory, $whole->inventory, 'a future report directory is valid';
    ok !-e "$project/future", 'validation creates no directory';
    {
        my $probes = 0;
        no warnings 'redefine';
        local *Test::Mutation::Pool::capture = sub { ++$probes; return { exit => 1 } };
        my $missing = './absent-perl';
        is Raised::error( sub { $resolve->( perl => $missing ) } ),
          [ 'usage', 'interpreter-invalid', qq{cannot use "$missing" as the Perl interpreter} ],
          'selection rejects a missing interpreter by its requested name';
        is $probes, 0, 'selection never attempts to execute a missing interpreter';
    }
    {
        local $ENV{PATH} = 'tools';
        my $suffix  = $Config{osname} eq 'MSWin32' ? '.exe' : q{};
        my $program = File::Spec->rel2abs( "tools/perl-under-test$suffix", $project );
        write_file( "$project/tools/perl-under-test$suffix", 'interpreter stub' );
        chmod 0755, $program or die "chmod: $!";
        my $version = "$]";
        no warnings 'redefine';
        local *Test::Mutation::Pool::capture = sub ( $command, $cwd ) {
            is $command, [ $program, '-e', 'print $]' ], 'the version probe uses the located executable';
            ok !exists $ENV{PERL5OPT}, 'the probe removes application switches';
            return { exit => 0, signal => 0, errors => q{}, output => $version };
        };
        is $resolve->( perl => 'perl-under-test' )->perl, $program, 'relative PATH entries follow the project root';
        my $program_operand = File::Spec->catfile( 'tools', 'perl-under-test' );
        is $resolve->( perl => $program_operand )->perl, $program, 'a native relative path resolves from the project';
        $version = '5.008009';
        is Raised::error( sub { $resolve->( perl => 'perl-under-test' ) } )->[1], 'interpreter-invalid',
          'the test interpreter must support the Perl 5.10 shim';
        $version = '5.010000';
        local $ENV{PERL5OPT} = '-Mstrict';
        is $resolve->( perl => 'perl-under-test' )->perl, $program,
          'the supported lower boundary is probed without loading application switches';

        for my $bound (qw(timed_out overflowed)) {
            local *Test::Mutation::Pool::capture = sub ( $command, $cwd ) {
                return { exit => 0, signal => 0, errors => q{}, output => $version, $bound => 1 };
            };
            is Raised::error( sub { $resolve->( perl => 'perl-under-test' ) } ),
              [ 'usage', 'interpreter-invalid', 'cannot use "perl-under-test" as the Perl interpreter' ],
              "a version probe with $bound set selects no interpreter";
        }
    }
    $whole->verify_copy($project);
    my @phases;
    my $failure = Raised::error(
        sub {
            Test::Mutation::Runner::run(
                Test::Mutation::Settings::of_call( { root => $project } ),
                sub ( $event, $data ) {
                    return if $event ne 'phase';
                    push @phases, $data->{name};
                    write_file( "$project/lib/Example.pm", $text =~ s/\+/-/r ) if $data->{name} eq 'acquire';
                }
            );
        }
    );
    is [ $failure->@[ 0, 1 ] ], [ 'environment', 'source-changed' ],
      'a same-length change between analysis and copy stops the run';
    ok !grep( { $_ eq 'baseline' } @phases ), 'no test starts on different bytes';
    is $phases[-1], 'release', 'the failed copy releases its workspace';
};

subtest 'an exclusion needs a match only among the files that its own layer or an earlier one chose' => sub {
    my $project = PhysicalPath::temporary();
    write_file( "$project/lib/Example.pm",       "package Example;\nsub add { return \$_[0] + \$_[1] }\n1;\n" );
    write_file( "$project/lib/Vendored/Copy.pm", "package Vendored::Copy;\nsub one { return 1 }\n1;\n" );
    write_file( "$project/t/one.t",              "use Test::More tests => 1;\nok 1;\n" );
    write_file( "$project/t/fixtures/two.t",     "use Test::More tests => 1;\nok 1;\n" );
    write_file( "$project/mutation.toml",
        qq{source-exclude = ["lib/Vendored/**"]\ntest-exclude = ["t/fixtures/**"]\n} );
    my $resolve = sub (%settings) {
        return Test::Mutation::Select::resolve(
            config => Test::Mutation::Settings::of_call( { root => $project, %settings } ) );
    };
    my $whole = $resolve->();
    is $whole->tests, ['t/one.t'], 'the file excludes its fixtures from its own test patterns';
    is [ sort map { $_->path } $whole->mutants->@* ], array { all_items 'lib/Example.pm'; etc },
      'the file excludes its vendored copy from its own source patterns';
    is $resolve->( test => ['t/one.t'] )->tests, ['t/one.t'],
      'a call that names a test keeps the exclusion of the file without a match';
    is [ sort map { $_->path } $resolve->( source => ['lib/Example.pm'] )->mutants->@* ],
      array { all_items 'lib/Example.pm'; etc },
      'a call that names a source keeps the exclusion of the file without a match';
    is Raised::error( sub { $resolve->( test => ['t/one.t'], test_exclude => ['t/fixtures/**'] ) } )->[1],
      'glob-unmatched', 'an exclusion beside its include patterns still has to remove a file';
    my $error;
    is warnings {
        $error = Raised::error( sub { $resolve->( test_exclude => ['t/gone.t'] ) } )
    }, [], 'the default include patterns rank below every exclusion without a warning';
    is $error->[1], 'glob-unmatched', 'an unmatched exclusion beside the default include patterns still fails';
    write_file( "$project/mutation.toml", qq{test = ["t/one.t"]\n} );
    is Raised::error( sub { $resolve->( test_exclude => ['t/fixtures/**'] ) } )->[1], 'glob-unmatched',
      'an exclusion of a later layer still has to remove a file of the earlier patterns';
};

subtest 'an interruption after parsing stops the file before mutant generation' => sub {
    require Test::Mutation::Syntax::PPI;
    require Test::Mutation::Mutant::Generator;
    my $config   = Test::Mutation::Settings::of_call( { root => $root, source => ['lib/A.pm'], cache => 0 } );
    my $parse    = Test::Mutation::Syntax::PPI->can('analyze');
    my $generate = Test::Mutation::Mutant::Generator->can('generate');
    my @stages;
    no warnings 'redefine';
    local *Test::Mutation::Syntax::PPI::analyze = sub ($source) {
        my $analysis = $parse->($source);
        push @stages, 'parsed';
        $SIG{INT}->('INT');
        return $analysis;
    };
    local *Test::Mutation::Mutant::Generator::generate = sub (@arguments) {
        push @stages, 'generated';
        return $generate->(@arguments);
    };
    isa_ok dies {
        Test::Mutation::Signals::watch( sub { Test::Mutation::Select::resolve( config => $config ) } )
    }, ['Test::Mutation::Interrupted'], 'selection reports the pending interruption';
    is \@stages, ['parsed'], 'generation has not started when selection stops';
};

subtest 'the analysis identifies both parsers when only one version is loaded' => sub {
    require PPI;
    require PPIx::Regexp;
    my ( $ppi, $regexp ) = ( PPI->VERSION, PPIx::Regexp->VERSION );
    my $versions = Test::Mutation::Select->can('_parser_versions');
    local @INC = grep { !ref } @INC;
    for my $case ( [ undef, undef ], [ '9.001', undef ], [ undef, '9.002' ], [ '9.001', '9.002' ] ) {
        local ( $PPI::VERSION, $PPIx::Regexp::VERSION ) = @$case;
        is [ $versions->() ], [ $case->[0] // $ppi, $case->[1] // $regexp ],
          'the ordered version pair preserves loaded values and fills missing values from disk';
    }
};

subtest 'the Windows executable suffix is resolved in search path order' => sub {
    my $project = PhysicalPath::temporary();
    my $first   = write_file( "$project/first/task-perl.exe",  'first interpreter' );
    my $later   = write_file( "$project/second/task-perl.exe", 'second interpreter' );
    chmod 0755, $first, $later or die "chmod: $!";
    local $ENV{PATH} = join $Config{path_sep}, 'first', 'second';
    local $^O        = 'MSWin32';
    no warnings 'redefine';
    local *Test::Mutation::Tree::physical = sub ($path) { return Cwd::abs_path($path) };
    local *Test::Mutation::Pool::capture  = sub ( $command, $cwd ) {
        is $command->[0], File::Spec->rel2abs( 'first/task-perl.exe', $project ),
          'the first directory that supplies the executable wins';
        return { exit => 0, signal => 0, errors => q{}, output => '5.010001' };
    };
    my $config = Test::Mutation::Settings::of_call( { root => $project, perl => 'task-perl' } );
    is Test::Mutation::Select::resolve( config => $config )->perl,
      File::Spec->rel2abs( 'first/task-perl.exe', $project ), 'the selected interpreter carries its actual path';
};

subtest 'a report identifies the requested lines and the inputs that support them' => sub {
    my $project = PhysicalPath::temporary();
    my $first   = 'lib/A.pm';
    my $chosen  = 'lib/Z.pm';
    write_file( "$project/$first",   "package A;\nsub one { return 1 + 1 }\n1;\n" );
    write_file( "$project/$chosen",  "package Z;\nsub two { return 2 + 2 }\n1;\n" );
    write_file( "$project/t/pass.t", "use Test::More tests => 1;\nok 1;\n" );
    my %rules;
    for my $cache ( 0, 1 ) {
        for my $reports ( 0, 1 ) {
            my $config   = Test::Mutation::Settings::of_call( { root => $project, cache => $cache } );
            my $selected = Test::Mutation::Select::resolve(
                config   => $config,
                operands => ["$chosen:2"],
                reports  => $reports
            );
            is $selected->selection, { paths => { $chosen => [ [ 2, 2 ] ] } }, 'the report retains the requested range';
            is [ sort keys $selected->sources->%* ], [$chosen], 'an earlier file cannot hide the selected source';
            is [ sort keys $selected->digests->%* ], $cache || $reports ? [ $first, $chosen ] : [$chosen],
              "cache $cache and reports $reports retain the required input digests";
            $rules{ $selected->analysis_rules_digest }++;
        }
    }
    is [ values %rules ], [4], 'all four selections use the same analysis rules';
    my $whole = Test::Mutation::Select::resolve( config => Test::Mutation::Settings::of_call( { root => $project } ) );
    my %attributes = $whole->%*;
    delete $attributes{selection};
    is Test::Mutation::Selection->new(%attributes)->selection, {},
      'an unfiltered selection constructed without an explicit filter records the whole project';
    delete $attributes{analysis_rules_digest};
    is Test::Mutation::Selection->new(%attributes)->analysis_rules_digest, $whole->catalog_digest,
      'a selection supplied without separate analysis rules retains its catalog identity';
};

subtest 'a prepared shard and a resolved shard can measure the same source lines' => sub {
    my $project = copy_of('calc');
    write_file( "$project/lib/Other.pm", "package Other; 1;\n" );
    my $paths = { 'lib/Calc.pm' => [ [ 7, 7 ] ] };
    my ( $first_config, $peer_config ) =
      map { Test::Mutation::Settings::of_call( { root => $project, shard => "$_/2", cache => $_ - 1 } ); } 1, 2;
    my $run = sub ( $config, $scope ) {
        return with_driver_shims(
            sub {
                Test::Mutation::Runner::run( $config, sub { }, $scope );
            }
        );
    };
    my $peer    = $run->( $peer_config, { paths => $paths } );
    my $measure = sub ( $selection, $config ) {
        my %inputs = $selection->%*;
        delete $inputs{analysis_rules_digest};
        my $prepared = Test::Mutation::Selection->new(%inputs);
        return $run->( $config, { selection => $prepared } );
    };
    my $selected = Test::Mutation::Select::resolve( config => $first_config, paths => $paths );
    my $merge    = sub ( $part, $other ) {
        return Test::Mutation::Merge::merge(
            [ { name => 'prepared', result => $part }, { name => 'peer', result => $other } ] );
    };
    my $part   = $measure->( $selected, $first_config );
    my $merged = $merge->( $part, $peer );
    is scalar( $merged->entries->@* ), $selected->inventory->{mutants}, 'both parts restore the selected inventory';
    ok $merged->tally->{counts}{Killed}, 'the merged report contains an observed test failure';
    my $previous;
    {
        local $Test::Mutation::Select::ANALYSIS_REVISION = $Test::Mutation::Select::ANALYSIS_REVISION - 1;
        $previous = Test::Mutation::Select::resolve( config => $first_config, paths => $paths );
    }
    my $old_part = $measure->( $previous, $first_config );
    like dies { $merge->( $old_part, $peer ) }, qr/measurement inputs differ/,
      'a catalog from an earlier analyzer revision cannot identify the current rules';
    my $strict = Test::Mutation::Settings::of_call(
        { root => $project, shard => '2/2', cache => 1, suppress_require_reason => 1 } );
    my $other_rules = Test::Mutation::Select::resolve( config => $strict, paths => $paths );
    my $strict_peer = $measure->( $other_rules, $peer_config );
    like dies { $merge->( $part, $strict_peer ) }, qr/measurement inputs differ/,
      'a different suppression policy cannot identify the current rules';
    like dies { $merge->( $old_part, $strict_peer ) }, qr/measurement inputs differ/,
      'shards from two different prepared catalogs retain their own identities';
};

done_testing;
