use v5.36;
use Test2::V0;
use Errno      ();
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
my ( @request, @validation );
no warnings 'redefine';
local *Test::Mutation::Report::Publication::release_lock = sub ( $held, $display ) {
    close $held or Test::Mutation::Error::raise( 'file-unclosable', path => $display, reason => "$!" );
    return 1;
};
local *Test::Mutation::Report::Publication::directory_lock = sub (@arguments) {
    @request = @arguments;
    return { outcome => 'Acquired', lock => $lock };
};
local *Test::Mutation::Report::Publication::validate_reader = sub (@arguments) {
    push @validation, \@arguments;
    return 1;
};

my $status =
  Test::Mutation::CLI->can('_previous_report')->( $directory, sub ($prior) { return $prior->entries->[0]{status} } );
is $status,       'Killed',                            'the reader returns the selected prior measurement';
is \@request,     [ $directory, LOCK_SH, $directory ], 'the reader holds a shared directory lock';
is \@validation, [ [ $lock, $directory, $directory ], [ $lock, $directory, $directory ] ],
  'the prior-report reader validates its directory generation before and after inspection';
is fileno($lock), undef,                               'the reader explicitly releases its directory lock';

{

    ## no critic (Modules::RequireFilenameMatchesPackage)
    package Local::FailingReportLock;
    ## use critic
    sub TIEHANDLE ( $class, @ ) { return bless {}, $class }

    sub CLOSE ($self) {
        $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    }
}

tie *failed_lock, 'Local::FailingReportLock';
local *Test::Mutation::Report::Publication::directory_lock =
  sub (@) { return { outcome => 'Acquired', lock => \*failed_lock } };
like dies {
    Test::Mutation::CLI->can('_previous_report')->( $directory, sub ($prior) { return $prior->entries->[0]{status} } );
}, qr/cannot close \Q$directory\E:/, 'a failed reader lock release reaches the command';

my $primary = dies {
    Test::Mutation::Error::raise( 'input-malformed', path => 'prior report', reason => 'injected primary' );
};
tie *combined_lock, 'Local::FailingReportLock';
local *Test::Mutation::Report::Publication::directory_lock =
  sub (@) { return { outcome => 'Acquired', lock => \*combined_lock } };
my $combined = dies {
    Test::Mutation::CLI->can('_previous_report')->( $directory, sub ($prior) { die $primary } );
};
isa_ok $combined, ['Test::Mutation::Report::Publication::Failure'];
is $combined->outcome, 'Unchanged', 'a failed prior-report read changes no report generation';
is $combined->primary, $primary,    'the selector failure remains primary';
like $combined->release, qr/cannot close \Q$directory\E:/, 'the release failure remains secondary context';

done_testing;
