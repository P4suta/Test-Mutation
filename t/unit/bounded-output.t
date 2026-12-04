use v5.36;
use Test2::V0;
use Encode     ();
use IO::Handle ();
use POSIX      ();
use lib 't/lib';
use BoundedOutput;

my $capture = BoundedOutput->new( limit => 8 );
my ( $stdout, $stderr ) = $capture->handles;

ok print( {$stdout} 'abcd' ), 'the output handle accepts bytes';
ok print( {$stderr} 'WXYZ' ), 'the error handle shares the byte budget';
is [ $capture->stdout, $capture->stderr ], [ 'abcd', 'WXYZ' ], 'each stream keeps its own content';

like dies { print {$stdout} q{!} }, qr/\Acaptured output exceeds 8-byte limit\n\z/,
  'one byte beyond the shared limit is rejected';
is [ $capture->stdout, $capture->stderr ], [ 'abcd', 'WXYZ' ], 'a rejected write retains no partial content';

my $appended = BoundedOutput->new( limit => 4 );
my ($append_handle) = $appended->handles;
print {$append_handle} 'ab';
print {$append_handle} 'cd';
is $appended->stdout, 'abcd', 'successive writes append within one stream';

my $formatted = BoundedOutput->new( limit => 7 );
my ($format_handle) = $formatted->handles;
ok printf( {$format_handle} '%s:%02d', 'item', 7 ), 'the output handle accepts formatted text';
is $formatted->stdout, 'item:07', 'formatted text is retained';

my $formatted_separator = BoundedOutput->new( limit => 8 );
my ($formatted_separator_handle) = $formatted_separator->handles;
{
    local $\ = "\n";
    printf {$formatted_separator_handle} '%s:%02d', 'item', 7;
}
is $formatted_separator->stdout, 'item:07', 'PRINTF does not append the output record separator';

my $sliced = BoundedOutput->new( limit => 5 );
my ( undef, $write_handle ) = $sliced->handles;
is syswrite( $write_handle, 'xxERRyy', 3, 2 ), 3,     'the error handle accepts a byte slice';
is $sliced->stderr,                            'ERR', 'only the requested byte slice is retained';

my $controlled = BoundedOutput->new( limit => 5 );
my ($control_handle) = $controlled->handles;
my ( $autoflush, $autoflush_error, $binmode, $fileno, $fileno_error, $printed, $regular, $terminal );
my @descriptor_warnings;
{
    local *STDOUT = $control_handle;
    local $SIG{__WARN__} = sub { push @descriptor_warnings, @_ };
    $fileno_error    = dies { $fileno = fileno STDOUT };
    $autoflush_error = dies { STDOUT->autoflush(1) };
    $autoflush       = STDOUT->autoflush;
    $regular         = -f STDOUT ? 1 : 0;
    $terminal        = -t STDOUT ? 1 : 0;    ## no critic (InputOutput::ProhibitInteractiveTest)
    $binmode         = binmode STDOUT, ':encoding(UTF-8)';
    $printed         = print STDOUT 'ready';
}
is $fileno_error, undef, 'the CLI can inspect the tied descriptor';
ok defined $fileno, 'the captured stream exposes a descriptor';
is $regular,              0,     'the captured stream is not a regular output file';
is \@descriptor_warnings, [],    'file tests inspect the captured descriptor without a warning';
is $terminal,             0,     'the captured stream is not a terminal descriptor';
is $autoflush_error,      undef, 'the CLI can enable autoflush on the tied handle';
is $autoflush,            1,     'the captured stream reports immediate flushing';
ok $binmode, 'the CLI can select a stream layer on the tied handle';
ok $printed, 'the controlled handle remains writable';
is $controlled->stdout, 'ready', 'the controlled write is retained';

my $closing = BoundedOutput->new( limit => 8 );
my ( $closed_handle, $open_handle ) = $closing->handles;
my $closed_descriptor = fileno $closed_handle;
ok close($closed_handle), 'one captured stream can be closed';
is fileno($closed_handle),           undef, 'a closed captured stream no longer exposes its descriptor';
is POSIX::close($closed_descriptor), undef, 'closing a captured stream closes its backing descriptor';
like dies { print {$closed_handle} 'lost' }, qr/\Acaptured stdout is closed\n\z/,
  'a closed captured stream rejects later writes';
like dies { syswrite $closed_handle, 'lost' }, qr/\Acaptured stdout is closed\n\z/,
  'a closed captured stream rejects later byte writes';
ok print( {$open_handle} 'kept' ), 'closing one stream leaves the other stream open';
is [ $closing->stdout, $closing->stderr ], [ q{}, 'kept' ], 'only content from the open stream is retained';

subtest 'captured close delegates backing descriptor ownership to PerlIO' => sub {
    my $perlio          = BoundedOutput->new( limit => 1 );
    my ($perlio_handle) = $perlio->handles;
    my $descriptor      = fileno $perlio_handle;
    my $raw_closes      = 0;
    my $close_error;
    {
        no warnings 'redefine';
        local *POSIX::close = sub {
            $raw_closes++;
            die "raw descriptor close bypassed PerlIO\n";
        };
        $close_error = dies { close $perlio_handle };
    }
    is $close_error,              undef, 'the tied close completes through its owned PerlIO handle';
    is $raw_closes,               0,     'the tied close never bypasses the backing PerlIO handle';
    is POSIX::close($descriptor), undef, 'the PerlIO close releases the backing descriptor';
};

my $unicode = BoundedOutput->new( limit => 3 );
my ( $unicode_output, $unicode_error ) = $unicode->handles;
my $wide = chr 0x3042;
ok binmode( $unicode_output, ':raw' ), 'the captured stream accepts raw output';
ok print( {$unicode_output} $wide ),   'one three-byte UTF-8 character fits the limit';
like dies { print {$unicode_error} q{!} }, qr/\Acaptured output exceeds 3-byte limit\n\z/,
  'the next byte is rejected after one three-byte character';
is [ $unicode->stdout, $unicode->stderr ], [ $wide, q{} ], 'the captured streams retain the character without overflow';

my $encoded = BoundedOutput->new( limit => 3 );
my ($encoded_output) = $encoded->handles;
ok binmode( $encoded_output, ':raw:encoding(UTF-8)' ), 'the captured stream accepts UTF-8 encoding';
ok print( {$encoded_output} $wide ),                   'the encoded character fits its three-byte limit';
is $encoded->stdout, Encode::encode( 'UTF-8', $wide ), 'the encoding layer stores the emitted bytes';

my $separated = BoundedOutput->new( limit => 11 );
my ($separator_handle) = $separated->handles;
{
    local $, = q{:};
    local $\ = "\n";
    print {$separator_handle} 'alpha', 'beta';
}
is $separated->stdout, "alpha:beta\n", 'PRINT preserves the configured field and record separators';

done_testing;
