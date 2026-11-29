use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(project write_file);

my ( $reject_reply_close, $watched_directory, @attempts );

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::close = sub (;*) {
        my $closed = @_ ? CORE::close( $_[0] ) : CORE::close();
        return 0 if $reject_reply_close && caller eq 'Test::Mutation::Shim';
        return $closed;
    };
    *CORE::GLOBAL::mkdir = sub (;$$) {
        my ($path) = @_;
        if ( defined $watched_directory && caller eq 'Test::Mutation::Shim' ) {
            push @attempts, $path;
            die "the reply lookup did not finish\n" if @attempts > 5;
            return 0 unless defined $path && index( $path, "$watched_directory/lookup-" ) == 0;
        }
        return @_ ? CORE::mkdir( $path, @_ > 1 ? $_[1] : oct '777' ) : CORE::mkdir();
    };
}
use Test::Mutation::Shim ();

my $root    = project();
my $records = "$root/records";
my $helper  = write_file( "$root/identity helper.pl", <<'PERL' );
use strict;
use warnings;
my ( $operation, $records, $reply ) = @ARGV;
die "unexpected native lookup" unless $operation eq '--native-record-directory';
die "inherited caller environment" if exists $ENV{SHIM_PARENT_SETTING};
open my $scenario, '<:raw', "$records/scenario" or die "open scenario: $!";
my $mode = <$scenario>;
close $scenario or die "close scenario: $!";
exit 0 if $mode eq 'missing';
open my $output, '>:raw', $reply or die "open reply: $!";
my %body = ( valid => '12-34', failed => '12-34', empty => q{}, invalid => '../12-34', trailing => "12-34\n",
    longer => '12-34trailing' );
print {$output} $body{$mode} or die "write reply: $!";
close $output or die "close reply: $!";
exit 19 if $mode eq 'failed';
PERL

local $ENV{SHIM_PARENT_SETTING} = 'visible only to the caller';
$watched_directory = $records;
write_file( "$records/scenario", 'valid' );
is Test::Mutation::Shim::native_record_directory( $records, $^X, $helper ), "$records/12-34",
  'the helper supplies the identity of the inherited record directory';
$reject_reply_close = 1;
is Test::Mutation::Shim::native_record_directory( $records, $^X, $helper ), q{},
  'a failed close of the reply invalidates its record directory';
$reject_reply_close = 0;

for my $missing ( undef, q{} ) {
    @attempts = ();
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    is Test::Mutation::Shim::native_record_directory( $missing, $^X, $helper ), q{},
      'an unspecified record directory supplies no witness';
    is_deeply \@attempts, [], 'a caller without a record directory creates no reply directory';
    is_deeply \@warnings, [], 'an unspecified record directory does not warn';
}

my $first = "$records/lookup-$$-0";
write_file( $first, 'a file belonging to another call' );
@attempts = ();
{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    is Test::Mutation::Shim::native_record_directory( $records, $^X, $helper ), q{},
      'an occupied filename stops the lookup';
    is_deeply \@warnings, [], 'an occupied filename does not warn';
}
is_deeply \@attempts, [$first], 'a non-directory collision does not advance to a new reply';
ok -f $first, 'the occupied file remains in place';
unlink $first or die "remove collision: $!";
write_file( "$first/key", 'a directory belonging to another call' );
my $available = "$records/lookup-$$-1";

for my $mode (qw(valid failed missing empty invalid trailing)) {
    write_file( "$records/scenario", $mode );
    @attempts = ();
    my @warnings;
    my ( $directory, $number, $status, $exception );
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        local $!             = 5;
        local $?             = 1792;
        local $@             = 'earlier exception';
        $directory = Test::Mutation::Shim::native_record_directory( $records, $^X, $helper );
        ( $number, $status, $exception ) = ( 0 + $!, $?, $@ );
    }
    is $directory, $mode eq 'valid' ? "$records/12-34" : q{}, "$mode reply selects only a successful numeric identity";
    is_deeply \@attempts, [ $first, $available ], "$mode reply uses the first available directory";
    ok !-e $available && -f "$first/key", "$mode reply removes only the directory it created";
    is_deeply [ $number, $status, $exception ], [ 5, 1792, 'earlier exception' ], "$mode reply preserves caller errors";
    is_deeply \@warnings,                       [], "$mode reply leaves the measured program's warnings alone";
}
for my $case ( [ 'valid', 1, "$records/12-34" ], [ 'longer', 5, q{} ] ) {
    my ( $mode, $chunk, $expected ) = @$case;
    @attempts = ();
    write_file( "$records/scenario", $mode );
    my $directory;
    {
        local $/ = \$chunk;
        $directory = Test::Mutation::Shim::native_record_directory( $records, $^X, $helper );
    }
    is $directory, $expected, "the complete $mode reply determines the identity with a $chunk-byte input record";
}
done_testing;
