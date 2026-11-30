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

done_testing;
