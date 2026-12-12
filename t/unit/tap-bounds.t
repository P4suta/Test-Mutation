use v5.36;
use Test2::V0;
use TAP::Parser ();
use Test::Mutation::Tap;

# The reader holds a bounded number of bytes, so a test that prints without a newline can't fill the driver.
# A line or a YAML block within the bound keeps the verdict of prove, and one beyond it leaves the verdict unknown.

my $HELD  = Test::Mutation::Tap::held_bytes();
my $PIECE = 65_536;

sub fed (@pieces) {
    my $state = Test::Mutation::Tap::start();
    $state = Test::Mutation::Tap::feed( $state, $_ ) for @pieces;
    return $state;
}

sub pieces ( $text, $size ) {
    return unpack "(a$size)*", $text;
}

sub held ($state) {
    my $block = $state->{block};
    return length( $state->{rest} ) + ( $block ? $block->{bytes} : 0 );
}

# Before Perl 5.38 the engine stops a complex repetition after 65534 rounds and warns.
# TAP::Parser repeats the same group over an escaped description, so both readers stop there on such a Perl.
my $REPETITION_LIMIT = qr/\AComplex regular subexpression recursion limit [(]\d+[)] exceeded /;

sub parser_reads ($text) {
    my @warnings;
    local $SIG{__WARN__} = sub ($message) { push @warnings, $message };
    my $parser = TAP::Parser->new( { tap => $text } );
    my $bailed = 0;
    while ( my $result = $parser->next ) {
        $bailed = 1 if $result->is_bailout;
    }
    return ( !$parser->has_problems && !$bailed ? 1 : 0, ( grep { $_ =~ $REPETITION_LIMIT } @warnings ) ? 1 : 0 );
}

subtest 'a line beyond the bound leaves the verdict unknown and frees its bytes' => sub {
    my $state = fed( "1..1\n", pieces( 'x' x ( $HELD + 1 ), $PIECE ) );
    ok Test::Mutation::Tap::overlong($state), 'the stream is overlong';
    is held($state), 0, 'the reader holds none of the line';
    ok !Test::Mutation::Tap::failed_already($state), 'an overlong line is no failure';
    ok !Test::Mutation::Tap::passed( $state, 0 ),    'and no pass';
    my $later = Test::Mutation::Tap::feed( $state, "x" x $PIECE . "\nok 1\n" );
    ref_is $later, $state, 'later pieces leave the overlong state as it is';
    ok Test::Mutation::Tap::overlong( Test::Mutation::Tap::finish($state) ), 'the end keeps it overlong';
};

subtest 'the lines after an overlong line in the same piece stay unread' => sub {
    my $state = fed( "1..1\n" . 'x' x ( $HELD + 1 ) . "\nBail out!\n" );
    ok Test::Mutation::Tap::overlong($state),        'the stream is overlong';
    ok !Test::Mutation::Tap::failed_already($state), 'the bailout after the overlong line stays unread';
};

subtest 'an open YAML block beyond the bound leaves the verdict unknown' => sub {
    my $line  = '  a: ' . 'y' x 1_000 . "\n";
    my $lines = 2 + int( $HELD / ( length($line) - 1 ) );
    my $state = fed( "TAP version 13\n1..1\nok 1\n  ---\n", pieces( $line x $lines, $PIECE ) );
    ok Test::Mutation::Tap::overlong($state), 'the stream is overlong';
    is held($state), 0, 'the reader holds none of the block';
};

subtest 'a YAML block counts its opening line in bytes' => sub {
    my $opener = '  --- ' . "\xC3\xA9" x 200_000 . "\n";
    my $line   = '  a: ' . 'y' x 1_000 . "\n";
    my $room   = $HELD - length($opener) + 1;
    my $lines  = 1 + int( $room / ( length($line) - 1 ) );
    my $state  = fed( "TAP version 13\n1..1\nok 1\n" . $opener, pieces( $line x $lines, $PIECE ) );
    ok Test::Mutation::Tap::overlong($state), 'a block of more bytes than the bound is overlong';
};

subtest 'the reader never holds more than the bound and one piece' => sub {
    my $state = Test::Mutation::Tap::start();
    my $most  = 0;
    for my $piece ( pieces( 'z' x ( 4 * $HELD ), $PIECE ) ) {
        $state = Test::Mutation::Tap::feed( $state, $piece );
        $most  = held($state) if held($state) > $most;
    }
    ok $most <= $HELD, "the reader held at most $most bytes";
};

subtest 'every way to cut a stream makes it overlong at the same line' => sub {
    for my $extra ( 0, 1 ) {
        my $text = "1..2\nnot ok 1\n" . 'w' x ( $HELD + $extra ) . "\nok 2\n";
        for my $size ( 4_093, $PIECE, $HELD, $HELD + 1, length $text ) {
            my $state = Test::Mutation::Tap::finish( fed( pieces( $text, $size ) ) );
            is Test::Mutation::Tap::overlong($state) ? 1 : 0, $extra,
              "a line of the bound and $extra more bytes in pieces of $size bytes";
            ok Test::Mutation::Tap::failed_already($state), 'and the failure before it stays';
        }
    }
};

subtest 'a line and a block within the bound keep the verdict of prove' => sub {
    my @streams = (
        [ 'a long passing line', "1..1\nok 1 - " . 'a' x ( $HELD - 8 ) . "\n" ],
        [ 'a long failing line', "1..1\nnot ok 1 - " . 'b' x ( $HELD - 12 ) . "\n" ],
        [ 'a long TODO line',    "1..1\nnot ok 1 - " . 'c' x ( $HELD - 20 ) . " # TODO\n" ],
        [ 'a long escaped hash', "1..1\nnot ok 1 - " . "\\#" x ( $HELD / 2 - 12 ) . " # TODO\n" ],
        [ 'a long comment',      "1..1\n# " . 'd' x ( $HELD - 3 ) . "\nok 1\n" ],
        [
            'a long YAML block',
            "TAP version 13\n1..1\nok 1\n  ---\n" . ( '  e: ' . 'f' x 1_000 . "\n" ) x 900 . "  ...\n"
        ],
        [ 'a long unfinished line at the end', "1..1\nok 1 - " . 'g' x ( $HELD - 8 ) ],
    );
    for my $stream (@streams) {
        my ( $name,     $text )    = $stream->@*;
        my ( $expected, $limited ) = parser_reads($text);
        for my $size ( $PIECE, 4_093, length $text ) {
            my $state;
            my $warnings = warnings { $state = fed( pieces( $text, $size ) ) };
            ok !Test::Mutation::Tap::overlong($state), "$name in pieces of $size bytes stays within the bound";
            is Test::Mutation::Tap::passed( $state, 0 ), $expected,
              "$name in pieces of $size bytes gives the verdict of prove";
            is [ grep { $_ !~ $REPETITION_LIMIT } @$warnings ], [],
              "$name in pieces of $size bytes warns of nothing else";
            is @$warnings ? 1 : 0, $limited, "$name in pieces of $size bytes reaches the repetition limit with prove";
        }
    }
};

done_testing;
