use v5.36;
use Test2::V0;
use Errno      ();
use Fcntl      qw(LOCK_SH);
use File::Temp ();
use lib 't/lib', 't/contract/lib', 't/e2e/lib';
use Capability;
use Fixture qw(write_file);
use Samples;
use Test::Mutation::CLI;
use Test::Mutation::Source;
use Test::Mutation::Report::Json;
use Test::Mutation::Report::Publication;

my $directory = File::Temp::tempdir( CLEANUP => 1 );
my $path      = "$directory/mutation.json";
my $result    = Samples::result( statuses => ['Killed'] );
write_file( $path, Test::Mutation::Report::Json::render( $result, high => 80, low => 60 ) );

subtest 'a missing or non-directory parent cannot supply an unlocked merge input' => sub {
    my $reads = 0;
    no warnings 'redefine';
    local *Test::Mutation::CLI::_read_report_file = sub (@) {    ## no critic (Variables::ProtectPrivateVars)
        $reads++;
        return $result;
    };
    for my $case ( [ 'absent/part.json', Errno::ENOENT() ], [ 'mutation.json/part.json', Errno::ENOTDIR() ] ) {
        my ( $input, $errno ) = @$case;
        my $reason = do { local $! = $errno; "$!" };
        my $error  = dies { Test::Mutation::CLI->can('_read_report')->( $input, $directory ) };
        is $error, object {
            call id      => 'input-unreadable';
            call message => "cannot read $input: $reason";
        }, 'the merge preserves the requested path and the filesystem error';
    }
    is $reads, 0, 'the merge never opens a report without its parent lock';
};

subtest 'a parent that can be searched but not listed fails against the requested input' => sub {
    Capability::has(
        'unprivileged',
        $^O ne 'MSWin32' && $> != 0,
        'only an unprivileged POSIX account observes directory read permission'
    ) or return;
    my $hidden = "$directory/hidden";
    write_file( "$hidden/part.json", Test::Mutation::Source::read_bytes($path) );
    chmod oct '300', $hidden or die "restrict listing: $!";
    my $reads = 0;
    no warnings 'redefine';
    local *Test::Mutation::CLI::_read_report_file = sub (@) {    ## no critic (Variables::ProtectPrivateVars)
        $reads++;
        return $result;
    };
    my $error  = dies { Test::Mutation::CLI->can('_read_report')->( 'hidden/part.json', $directory ) };
    my $reason = do { local $! = Errno::EACCES(); "$!" };
    chmod oct '700', $hidden or die "restore listing: $!";

    is $error, object {
        call id      => 'input-unreadable';
        call message => "cannot read hidden/part.json: $reason";
    }, 'the shared lock needs a readable parent, and the failure names the requested input';
    is $reads, 0, 'the merge never reads a report that its lock cannot order';
};

my $lock = File::Temp->new();
my ( @request, @validation );
no warnings 'redefine';
local *Test::Mutation::Report::Publication::release_lock = sub ( $held, $display ) {
    close $held or Test::Mutation::Error::raise( 'file-unclosable', path => $display, reason => "$!" );
    return 1;
};
local *Test::Mutation::Report::Publication::blocking_directory_lock = sub (@arguments) {
    @request = @arguments;
    return $lock;
};
local *Test::Mutation::Report::Publication::validate_reader = sub (@arguments) {
    push @validation, \@arguments;
    return 1;
};
local *Test::Mutation::Report::Publication::complete = sub (@) { return 1 };

my $read = Test::Mutation::CLI->can('_read_report')->( $path, $directory );
is $read->entries->[0]{status}, 'Killed', 'the merge reader returns the parsed report';
is \@request, [ $directory, LOCK_SH, $directory ], 'the merge reader holds a shared parent-directory lock';
is \@validation, [ [ $lock, $directory, $directory ], [ $lock, $directory, $directory ] ],
  'the merge reader validates its directory generation before and after inspection';
is fileno($lock), undef, 'the merge reader explicitly releases its directory lock';

{

    ## no critic (Modules::RequireFilenameMatchesPackage)
    package Local::ObservedReportLock;
    ## use critic
    sub TIEHANDLE ( $class, $failure ) { return bless { failure => $failure }, $class }

    sub CLOSE ($self) {
        $main::lock_released = 1;    ## no critic (Variables::ProhibitPackageVars)
        return 1 unless $self->{failure};
        $! = Errno::EIO();           ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    }
}

our $lock_released = 0;    ## no critic (Variables::ProhibitPackageVars)
write_file( $path, "not a report\n" );
tie *observed_lock, 'Local::ObservedReportLock', 0;
local *Test::Mutation::Report::Publication::blocking_directory_lock = sub (@) { return \*observed_lock };
like dies { Test::Mutation::CLI->can('_read_report')->( $path, $directory ) },
  qr/\Q$path\E: the text is no JSON document/,
  'a malformed report remains the primary read failure';
is $lock_released, 1, 'the merge reader releases its lock after a primary failure';

$lock_released = 0;
write_file( $path, Test::Mutation::Report::Json::render( $result, high => 80, low => 60 ) );
tie *failed_lock, 'Local::ObservedReportLock', 1;
local *Test::Mutation::Report::Publication::blocking_directory_lock = sub (@) { return \*failed_lock };
like dies { Test::Mutation::CLI->can('_read_report')->( $path, $directory ) }, qr/cannot close \Q$directory\E:/,
  'a failed merge-reader lock release reaches the command';
is $lock_released, 1, 'the failed close was attempted';

$lock_released = 0;
write_file( $path, "not a report\n" );
tie *combined_lock, 'Local::ObservedReportLock', 1;
local *Test::Mutation::Report::Publication::blocking_directory_lock = sub (@) { return \*combined_lock };
my $combined = dies { Test::Mutation::CLI->can('_read_report')->( $path, $directory ) };
isa_ok $combined, ['Test::Mutation::Report::Publication::Failure'];
is $combined->outcome, 'Unchanged', 'a failed read changes no report generation';
like $combined->primary, qr/\Q$path\E: the text is no JSON document/, 'the read failure remains primary';
like $combined->release, qr/cannot close \Q$directory\E:/,            'the release failure remains secondary context';
is $lock_released, 1, 'the combined failure still attempts release';

done_testing;
