use v5.36;
use Test2::V0;
use File::Spec::Win32 ();
use Test::Mutation::Launch;
use Test::Mutation::Settings;
use Test::Mutation::Store;
use Test::Mutation::Workspace::Slot;

my $name   = "\x83\x5c";
my $config = Test::Mutation::Settings::of_call( { cache_dir => "Q:/project/$name" } );
local $^O              = 'MSWin32';
local @File::Spec::ISA = ('File::Spec::Win32');    ## no critic (Variables::ProtectPrivateVars)
local $INC{'Win32.pm'} = __FILE__;
no warnings qw(once redefine);
local *Win32::GetACP = sub { return 932 };
local $File::Basename::Fileparse_fstype = 'MSWin32';    ## no critic (Variables::ProhibitPackageVars)

is Test::Mutation::Launch::interpreter_options( 'Q:/project', ["$name/lib"], [] )->{lib},
  ["Q:\\project\\$name\\lib"], 'a child interpreter receives the full library path';
my $command = Test::Mutation::Launch::test_command(
    perl => 'perl', root => 'Q:/project', lib => ["${name}blib/lib"], switch => [], env => {},
    program => 't/probe.t', tmp => 'Q:/tmp'
);
ok !exists $command->{env}{PERL_DL_NONLAZY}, 'a directory whose name ends in blib is an ordinary library';
is Test::Mutation::Store::path( $config, 0 ), "Q:\\project\\$name\\measurement.sqlite",
  'the SQLite file is a child of the requested cache directory';

my @resolved;
local *Test::Mutation::Tree::physical = sub ($path) { push @resolved, $path; return };
like dies { Test::Mutation::Workspace::Slot::install( 'Q:/project', "$name/input.pm", 'change', {} ) },
  qr/outside the job copy/, 'an unresolved placement parent is refused';
is \@resolved, [ 'Q:/project', "Q:/project/$name" ], 'placement checks the complete parent of its source file';

done_testing;
