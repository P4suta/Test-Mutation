use v5.36;
use Test2::V0;
use Fcntl      qw(LOCK_SH);
use File::Temp ();
use lib 't/contract/lib', 't/e2e/lib';
use Fixture qw(write_file);
use Samples;
use Test::Mutation::CLI;
use Test::Mutation::Report::Json;
use Test::Mutation::Report::Publication;

my $directory = File::Temp::tempdir( CLEANUP => 1 );
my $result    = Samples::result( statuses => ['Killed'] );
write_file( "$directory/mutation.json", Test::Mutation::Report::Json::render( $result, high => 80, low => 60 ) );

my $lock = File::Temp->new();
my @request;
no warnings 'redefine';
local *Test::Mutation::Report::Publication::directory_lock = sub (@arguments) {
    @request = @arguments;
    return { outcome => 'Acquired', handle => $lock };
};

my $status =
  Test::Mutation::CLI->can('_previous_report')->( $directory, sub ($prior) { return $prior->entries->[0]{status} } );
is $status,       'Killed',                            'the reader returns the selected prior measurement';
is \@request,     [ $directory, LOCK_SH, $directory ], 'the reader holds a shared directory lock';
is fileno($lock), undef,                               'the reader explicitly releases its directory lock';

done_testing;
