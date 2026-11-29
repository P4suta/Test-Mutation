use v5.36;
use Test2::V0;
use Test::Mutation::Pool::Windows;

my @cases = (
    [ [ 'program', q{},        'two words' ], 'program "" "two words"' ],
    [ [ 'a b',     'trail \\', 'a"b' ],       '"a b" "trail \\\\" "a\\"b"' ],
    [ [ 'program', 'plain\\', 'a\\"b', 'x&y' ], 'program plain\\ "a\\\\\\"b" x&y' ],
);
for my $case (@cases) {
    is Test::Mutation::Pool::Windows::command_line( $case->[0] ), $case->[1],
      'the child receives empty arguments, spaces, quotes, and backslashes literally';
}

done_testing;
