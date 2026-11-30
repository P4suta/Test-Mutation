use v5.36;
use Test2::V0;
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

my $formatted = BoundedOutput->new( limit => 7 );
my ($format_handle) = $formatted->handles;
ok printf( {$format_handle} '%s:%02d', 'item', 7 ), 'the output handle accepts formatted text';
is $formatted->stdout, 'item:07', 'formatted text is retained';

my $sliced = BoundedOutput->new( limit => 5 );
my ( undef, $write_handle ) = $sliced->handles;
is syswrite( $write_handle, 'xxERRyy', 3, 2 ), 3,     'the error handle accepts a byte slice';
is $sliced->stderr,                            'ERR', 'only the requested byte slice is retained';

done_testing;
