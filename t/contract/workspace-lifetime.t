use v5.36;
use Test2::V0;
use lib 't/lib';
use PhysicalPath;
use Test::Mutation::Workspace;

my $base    = PhysicalPath::temporary();
my $project = "$base/source";
my $temp    = "$base/temporary";
mkdir $project or die "create project: $!";
mkdir $temp    or die "create temporary directory: $!";
local @ENV{qw(TMP TMPDIR TEMP)} = ($temp) x 3;

my $live      = Test::Mutation::Workspace::acquire($project);
my $abandoned = Test::Mutation::Workspace::acquire($project)->directory;
my $kept      = Test::Mutation::Workspace::acquire($project);
ok -f ( $live->directory . '/owner' ), 'a concurrent measurement keeps its active workspace';
ok !-e $abandoned,                     'the next measurement reclaims the abandoned workspace';
ok $kept->release(1),                  'a retained measurement can release its owner handle';
ok -f ( $kept->directory . '/kept' ),  'a retained workspace has its recovery marker';
ok $live->release(0),                  'the active measurement releases its temporary files';
ok !-e $live->directory,               'closing the measurement removes its workspace';
ok $live->release(0),                  'a completed release can be repeated';
done_testing;
