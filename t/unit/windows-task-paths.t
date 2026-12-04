use v5.36;
use Test2::V0;
use DBI               ();
use File::Spec::Win32 ();
use File::Temp        ();
use Test::Mutation::Launch;
use Test::Mutation::Settings;
use Test::Mutation::Store;
use Test::Mutation::Windows::Path;
use Test::Mutation::Workspace;
use Test::Mutation::Workspace::Slot;

my $name   = "\x83\x5c";
my $config = Test::Mutation::Settings::of_call( { cache_dir => "Q:/project/$name" } );
my $folder = File::Temp::tempdir( 'mutation-store-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
local $^O              = 'MSWin32';
local @File::Spec::ISA = ('File::Spec::Win32');    ## no critic (Variables::ProtectPrivateVars)
local $INC{'Win32.pm'} = __FILE__;
no warnings qw(once redefine);
local *Win32::GetACP                    = sub { return 932 };
local $File::Basename::Fileparse_fstype = 'MSWin32';            ## no critic (Variables::ProhibitPackageVars)

is Test::Mutation::Launch::interpreter_options( 'Q:/project', ["$name/lib"], [] )->{lib},
  ["Q:\\project\\$name\\lib"], 'a child interpreter receives the full library path';
my $command = Test::Mutation::Launch::test_command(
    perl    => 'perl',
    root    => 'Q:/project',
    lib     => ["${name}blib/lib"],
    switch  => [],
    env     => {},
    program => 't/probe.t',
    tmp     => 'Q:/tmp'
);
ok !exists $command->{env}{PERL_DL_NONLAZY}, 'a directory whose name ends in blib is an ordinary library';
is Test::Mutation::Store::path( $config, 0 ), "Q:\\project\\$name\\measurement.sqlite",
  'the SQLite file is a child of the requested cache directory';

my $version;
is dies {
    Test::Mutation::Store::database("$folder/cache-$name.sqlite")->disconnect;
    my $db = DBI->connect( "dbi:SQLite:uri=file:$folder/cache-\xe3\x82\xbd.sqlite?mode=ro",
        undef, undef, { RaiseError => 1, PrintError => 0 } );
    $version = $db->selectrow_array('PRAGMA user_version');
}, undef, 'SQLite can reopen the cache by its UTF-8 filename';
is $version, 1, 'the reopened database contains the measurement schema';

subtest 'placement stages the mutation beside a source in a CP932 directory' => sub {
    my $slot = "$folder/\xc2$name";
    mkdir $slot or die "create slot: $!";
    open my $source, '>:raw', "$slot/input.pm" or die "create source: $!";
    print {$source} 'original';
    close $source or die "close source: $!";

    local *Test::Mutation::Tree::physical = sub ($path) { return $path };
    my $new = File::Temp->can('new');
    my $staged;
    local *File::Temp::new = sub (@args) {
        my $file = $new->(@args);
        $staged = $file->filename;
        return $file;
    };
    is dies { Test::Mutation::Workspace::Slot::install( $slot, 'input.pm', 'changed', {} ) }, undef,
      'the replacement completes in the source directory';
    my $parent = Test::Mutation::Windows::Path::forward_slashes($slot);
    like Test::Mutation::Windows::Path::forward_slashes( $staged // q{} ), qr{\Q$parent\E/[.]mutation-[^/]+\z},
      'the staging file has the same parent as the source';
};

my @resolved;
local *Test::Mutation::Tree::physical = sub ($path) { push @resolved, $path; return };
like dies { Test::Mutation::Workspace::Slot::install( 'Q:/project', "$name/input.pm", 'change', {} ) },
  qr/outside the job copy/, 'an unresolved placement parent is refused';
is \@resolved, [ 'Q:/project', "Q:/project/$name" ], 'placement checks the complete parent of its source file';

subtest 'workspace selection preserves a CP932 temporary directory' => sub {
    my $temporary = "$folder/tmp-\xc2$name";
    mkdir $temporary or die "create temporary parent: $!";
    local @ENV{qw(TMPDIR TEMP TMP)} = ($temporary) x 3;
    local *Test::Mutation::Tree::physical = sub ($path) { return $path };
    my $selected = Test::Mutation::Workspace->can('_temporary_parent')->('Q:/project');
    my $expected = Test::Mutation::Windows::Path::forward_slashes($temporary);
    like Test::Mutation::Windows::Path::forward_slashes($selected), qr{(?:\A|/)\Q$expected\E\z},
      'the name from the environment remains intact after selection';
};

subtest 'a private cache uses the same temporary parent for its lifetime' => sub {
    my $temporary = "$folder/cache-\xc2$name";
    mkdir $temporary or die "create temporary parent: $!";
    my $created   = "$temporary/private-cache";
    my $read_only = Test::Mutation::Settings::of_call( { root => 'Q:/read-only-project' } );
    local @ENV{qw(TMPDIR TEMP TMP)} = ($temporary) x 3;
    my $parent;
    local *Test::Mutation::Tree::temporary = sub ( $path, $ ) {
        $parent = Test::Mutation::Windows::Path::forward_slashes($path);
        mkdir $created or die "create private cache: $!";
        return $created;
    };
    my $copy;
    is dies { $copy = Test::Mutation::Store::path($read_only) }, undef,
      'the private cache can use the configured parent';
    my $expected = Test::Mutation::Windows::Path::forward_slashes($temporary);
    like $parent // q{}, qr{(?:\A|/)\Q$expected\E\z}, 'the private cache preserves the complete directory name';
    like Test::Mutation::Windows::Path::forward_slashes( $copy // q{} ), qr{/private-cache/measurement\.sqlite\z},
      'the database remains in the private directory';
    is Test::Mutation::Store::path($read_only), $copy, 'one configuration reuses its private directory'
      if defined $copy;
    undef $read_only;
    ok !-d $created, 'dropping the configuration removes its private directory';
};

done_testing;
