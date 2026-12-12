package Test::Mutation::Tap;
use v5.36;
use Encode          ();
use Types::Standard qw(ArrayRef Bool Dict Enum HashRef Int Maybe Num Str StrMatch);
use Type::Params    qw(signature_for);
use Test::Mutation::Try;

our $VERSION = '0.001';

# The phases of a stream, after the states of TAP::Parser: what the lines so far allow the next line to be.
my @PHASES = qw(start versioned planned unplanned closed failed);

# A pipe delivers bytes, and the reader decodes them where prove does.
my $BYTES = StrMatch [qr/\A[\x00-\xFF]*\z/];

my $STATE = Dict [
    grammar     => Enum [ 12, 13 ],
    phase       => Enum [@PHASES],
    planned     => Maybe [Num],
    seen        => Int,
    todo        => HashRef [Bool],
    strict      => Bool,
    ignore_exit => Bool,
    bailed      => Bool,
    blank       => Bool,
    block       => Maybe [ Dict [ width => Int, bytes => Int, lines => ArrayRef [Str] ] ],
    rest        => $BYTES,
    overlong    => Bool,
];

# The reader holds at most this many bytes of an unfinished line and an open YAML block after each piece.
my $HELD_BYTES = 1_048_576;

# Each pattern stands as a text, and each grammar compiles it under the rules of the characters it reads.
# A directive stands behind the first hash that no backslash escapes, and TODO alone changes a verdict.
my $RESULT      = q{\A(not[ ])?ok\b\s*(\d+)?\s*};
my $DESCRIPTION = q{[^\x5C#]*(?:\x5C.[^\x5C#]*)*};
my $TODO        = $DESCRIPTION . q{[#]\s*(?i:TODO)\b};
my $TEST        = "$RESULT($TODO)?";
my $COMMENT     = q{\A[#]};
my $TEST_NOTE   = join q{}, q{\A(?:not[ ])?ok[ ](?:\d+[ ]|-[ ])}, $DESCRIPTION, q{(?:[#]\s*(?i:SKIP|TODO)\W.*)?\z};

# Version 12 takes any text after a plan of no tests, and a list of unfinished tests after another plan.
# Each of the three forms gives the count and the list, and the first form that matches is the plan.
my $NO_TESTS     = q{(0+)(?!\d)().*};
my $WITH_A_LIST  = q{(\d+)\s*todo((?:\s+\d+)+).*};
my $COUNT_ALONE  = q{(\d+)()\s*};
my $PLAN_12      = q{\A1[.][.](?|} . join( q{|}, $NO_TESTS, $WITH_A_LIST, $COUNT_ALONE ) . q{)\z};
my $PLAN_13      = q{\A1[.][.](\d+)()\s*(?:[#]\s*(?i:SKIP)\b.*)?\z};
my $VERSION_LINE = q{\A(?i:TAP\s+version)\s+(\d+)\s*\z};
my $BAIL_OUT     = q{\A\s*Bail[ ]out!};
my $BLOCK_START  = q{\A(\s+)(---.*)\z};
my $PRAGMA       = q{\Apragma\s+([-+]\w+\s*(?:,\s*[-+]\w+\s*)*)\z};
my $ANY_LINE     = q{\A};
my $STRUCTURED   = join q{|}, $COMMENT, q{\A(?:not[ ])?ok\b}, q{\A1[.][.]}, q{\A(?i:TAP\s+version)},
  q{\Apragma\s}, $BAIL_OUT, q{\A\s+---};

sub _process_line ( $bytes, $block ) {
    return Encode::decode_utf8($bytes) unless $^O eq 'MSWin32';
    my $prefix = Encode::decode_utf8( $bytes, Encode::FB_QUIET );
    return $prefix unless length $bytes;
    return if $block;

    if ( $prefix =~ /$COMMENT/u || $prefix =~ /$TEST_NOTE/u ) {
        return $prefix if $bytes =~ /\A[\xFE\xFF]/;
        return         if length($bytes) < 2 || length($bytes) > 3;
        return length Encode::decode( 'UTF-8', $bytes, Encode::STOP_AT_PARTIAL ) ? undef : $prefix;
    }
    return if $prefix =~ /$STRUCTURED/u;
    return $prefix;
}

# TAP::Parser::Grammar reads the bytes of version 12, where only ASCII is a space, a digit, or a letter.
# After a version line of 13 or 14 the iterator of a process in prove decodes each line from UTF-8, and Unicode decides.
my %READS = (
    12 => { decode => sub ( $line, @ ) { return $line }, compile => sub ($source) { return qr/$source/aa } },
    13 => { decode => \&_process_line,                   compile => sub ($source) { return qr/$source/u } },
);

# A YAML block and a pragma exist under versions 13 and 14 alone, so they read decoded text.
my $BLOCK_END = qr/\A[.]{3}\s*\z/u;

# The grammars that a version line may name, and the pragmas that change a verdict.
my %GRAMMAR = ( 13 => 13, 14 => 13 );
my %SWITCH  = map { $_ => 1 } qw(strict ignore_exit);

# The YAML reader of TAP::Parser asks for lines until its document ends.
# This value ends a document that asks for more lines than its block holds.
my $PAST_THE_BLOCK = [];

# A comment changes nothing, and its row keeps it apart from the lines of no kind.
my $NOTHING = sub (@) { return };

# TAP::Parser fails a test beyond a leading plan, a number other than the count, and a failure that nothing excuses.
# It takes the value of a number as Perl does, so a digit beyond ASCII counts as nothing.
sub _test ( $work, $not, $number, $todo ) {
    no warnings 'numeric';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    my $count  = ++$work->{seen};
    my $listed = defined $number          && delete $work->{todo}{ 0 + $number };
    my $beyond = defined $work->{planned} && $count > $work->{planned};
    my $astray = defined $number          && $number != $count;
    my $broken = $not                     && !$todo && !$listed;
    $work->{phase} = 'failed' if $beyond || $astray || $broken;
    return;
}

sub _plan ( $work, $count, $list ) {
    no warnings 'numeric';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    my %todo = map { $_ => 1 } split q{ }, $list;
    $work->{planned} = 0 + $count;
    $work->{todo}    = \%todo;
    return;
}

sub _version ( $work, $number ) {
    if ( $GRAMMAR{$number} ) {
        $work->{grammar} = $GRAMMAR{$number};
    }
    else {
        $work->{phase} = 'failed';
    }
    return;
}

sub _bail_out ( $work, @parts ) {
    $work->{bailed} = 1;
    return;
}

sub _open_block ( $work, $pad, $marker ) {
    $work->{block} = { width => length $pad, lines => [$marker] };
    return;
}

sub _pragma ( $work, $list ) {
    for my $switch ( $list =~ /([-+]\w+)/gu ) {
        my $name = substr $switch, 1;
        $work->{$name} = $switch =~ /\A[+]/ ? 1 : 0 if $SWITCH{$name};
    }
    return;
}

sub _unknown ( $work, @parts ) {
    $work->{phase} = 'failed' if $work->{strict};
    return;
}

# The grammar of the reader: one row for each kind of line, in the order of TAP::Parser::Grammar.
# A line has the kind of the first row whose pattern matches it, and the last row matches every line.
# A row holds the pattern under version 12, the pattern under versions 13 and 14, the next phases, and the action.
# The next phases stand in the order of @PHASES, and a line that TAP::Parser refuses in a phase leads to failed.
my @KINDS = (
    [ $TEST,         $TEST,         [qw(unplanned unplanned planned unplanned failed failed)], \&_test ],
    [ $COMMENT,      $COMMENT,      \@PHASES,                                                  $NOTHING ],
    [ $PLAN_12,      $PLAN_13,      [qw(planned planned failed closed failed failed)],         \&_plan ],
    [ $VERSION_LINE, $VERSION_LINE, [qw(versioned failed failed failed failed failed)],        \&_version ],
    [ $BAIL_OUT,     $BAIL_OUT,     \@PHASES,                                                  \&_bail_out ],
    [ undef,         $BLOCK_START,  \@PHASES,                                                  \&_open_block ],
    [ undef,         $PRAGMA,       \@PHASES,                                                  \&_pragma ],
    [ $ANY_LINE,     $ANY_LINE,     \@PHASES,                                                  \&_unknown ],
);

my %ROWS = ( 12 => [], 13 => [] );
for my $kind (@KINDS) {
    my ( $old, $new, $after, $act ) = $kind->@*;
    my %pattern = ( 12 => $old, 13 => $new );
    my %follows;
    @follows{@PHASES} = $after->@*;
    for my $grammar ( grep { $pattern{$_} } sort keys %pattern ) {
        my $compiled = $READS{$grammar}{compile}->( $pattern{$grammar} );
        push $ROWS{$grammar}->@*, { pattern => $compiled, follows => \%follows, act => $act };
    }
}

# The reader of TAP::Parser decides what a YAML document is, and it comes with Perl.
sub _is_document (@lines) {
    require TAP::Parser::YAMLish::Reader;
    local $@ = q{};
    local $SIG{__WARN__} = sub { };
    my $next = sub { return @lines ? shift @lines : die $PAST_THE_BLOCK };    ## no critic (ErrorHandling::RequireCarping)

    # A document may be empty, and the list of what the reader returns is a value all the same.
    my $read = Test::Mutation::Try::attempt( sub { return [ TAP::Parser::YAMLish::Reader->new->read($next) ] } );
    return exists $read->{value} ? 1 : 0;
}

# A YAML block holds every line up to three dots at its own indentation, and TAP::Parser reads none of them as TAP.
sub _continue_block ( $work, $line, $size ) {
    my $block = $work->{block};
    $work->{block} = undef;
    my ($pad) = $line =~ /\A(\s*)/u;
    if ( length $pad < $block->{width} ) {
        $work->{phase} = 'failed';
        return;
    }
    $block->{bytes} += $size;
    if ( $block->{bytes} > $HELD_BYTES ) {
        $work->{overlong} = 1;
        return;
    }
    push $block->{lines}->@*, substr $line, $block->{width};
    if ( $block->{lines}[-1] !~ $BLOCK_END ) {
        $work->{block} = $block;
    }
    elsif ( !_is_document( $block->{lines}->@* ) ) {
        $work->{phase} = 'failed';
    }
    return;
}

sub _read ( $work, $bytes ) {
    my $line = $READS{ $work->{grammar} }{decode}->( $bytes, $work->{block} );
    if ( !defined $line ) {
        $work->{phase} = 'failed';
        return;
    }
    return _continue_block( $work, $line, length $bytes ) if $work->{block};
    for my $kind ( $ROWS{ $work->{grammar} }->@* ) {
        my @parts = $line =~ $kind->{pattern} or next;
        $work->{phase} = $kind->{follows}{ $work->{phase} };
        $kind->{act}->( $work, @parts );

        # A block counts the bytes of the stream, so its opening line counts before decoding as the lines after it do.
        $work->{block}{bytes} = length $bytes if $work->{block};
        return;
    }
    return;
}

# TAP::Parser drops the empty lines at the end of a stream, so an empty line counts when a later line follows it.
sub _take ( $work, $line ) {
    if ( length $line > $HELD_BYTES ) {
        $work->{overlong} = 1;
    }
    elsif ( length $line ) {
        _read( $work, q{} ) if $work->{blank};
        $work->{blank} = 0;
        _read( $work, $line );
    }
    else {
        $work->{blank} = 1;
    }
    return;
}

# A state of its own for the lines of one call, so the state of the caller stays as it was.
sub _private ($state) {
    my $block = $state->{block};
    return {
        $state->%*,
        todo  => { $state->{todo}->%* },
        block => $block ? { $block->%{qw(width bytes)}, lines => [ $block->{lines}->@* ] } : undef,
    };
}

# A line or a block beyond the bound leaves the verdict unknown, and the reader keeps none of its bytes.
# The bound applies to whole lines and blocks, so every way to cut a stream makes it overlong at the same line.
sub _bounded ($work) {
    return $work if !$work->{overlong} && length $work->{rest} <= $HELD_BYTES;
    return { $work->%*, rest => q{}, block => undef, overlong => 1 };
}

signature_for start => ( positional => [], returns => $STATE );

sub start () {
    return {
        grammar     => 12,
        phase       => 'start',
        planned     => undef,
        seen        => 0,
        todo        => {},
        strict      => 0,
        ignore_exit => 0,
        bailed      => 0,
        blank       => 0,
        block       => undef,
        rest        => q{},
        overlong    => 0,
    };
}

signature_for feed => ( positional => [ $STATE, $BYTES ], returns => $STATE );

# Each call copies only its piece and the bounded state, so a stream costs time linear in its length.
sub feed ( $state, $piece ) {
    return $state if $state->{overlong};
    my $work = _private($state);
    my $cut  = 1 + rindex $piece, "\n";
    if ($cut) {
        for my $line ( ( $state->{rest} . substr $piece, 0, $cut ) =~ /([^\n]*)\n/g ) {
            _take( $work, $line );
            last if $work->{overlong};
        }
        $work->{rest} = substr $piece, $cut;
    }
    else {
        $work->{rest} .= $piece;
    }
    return _bounded($work);
}

signature_for finish => ( positional => [$STATE], returns => $STATE );

sub finish ($state) {
    my $work = _private($state);
    _take( $work, $work->{rest} );
    $work->{rest}  = q{};
    $work->{blank} = 0;
    $work->{phase} = 'failed' if $work->{block};
    return $work;
}

signature_for failed_already => ( positional => [$STATE], returns => Bool );

sub failed_already ($state) {
    return $state->{phase} eq 'failed' || $state->{bailed} ? 1 : 0;
}

signature_for passed => ( positional => [ $STATE, Int ], returns => Bool );

sub passed ( $state, $status ) {
    my $end = finish($state);
    return 0 if failed_already($end) || $end->{overlong};
    return 0 if $status != 0 && !$end->{ignore_exit};
    return defined $end->{planned} && $end->{seen} == $end->{planned} ? 1 : 0;
}

signature_for overlong => ( positional => [$STATE], returns => Bool );

sub overlong ($state) {
    return $state->{overlong};
}

signature_for held_bytes => ( positional => [], returns => Int );

sub held_bytes () {
    return $HELD_BYTES;
}

1;

__END__

=head1 NAME

Test::Mutation::Tap - give the verdict of prove on a TAP stream that arrives in pieces

=head1 SYNOPSIS

    my $state = Test::Mutation::Tap::start();
    $state = Test::Mutation::Tap::feed( $state, $_ ) for "1..2\nok 1\nno", "t ok 2\n";
    my $stop_now = Test::Mutation::Tap::failed_already($state);
    my $end      = Test::Mutation::Tap::finish($state);
    my $passed   = Test::Mutation::Tap::passed( $state, $? );

=head1 DESCRIPTION

The functions fold a TAP stream into a small state, and the state gives the verdict that C<TAP::Parser> gives.
A stream passes when C<TAP::Parser> reports no problem and no bail out, and every other stream fails.
The pieces of a stream may end anywhere, and every way to cut one stream gives the same verdict.

The reader holds one table of the kinds of line.
The kinds are a test, a comment, a plan, a version, a bail out, the start of a YAML block, a pragma, and a line of no kind.
Each row has the pattern of C<TAP::Parser::Grammar> under version 12 and under versions 13 and 14.
A version line, a plan, and a test move the stream from one phase to the next.
A line that C<TAP::Parser> refuses in a phase fails the stream.
A failure, a refused line, and a bail out are final, so the same state answers during the run and after it.

Indented lines belong to subtests and change nothing, apart from a bail out and the lines of a YAML block.
The reader hands a YAML block of version 13 to C<TAP::Parser::YAMLish::Reader>, which comes with Perl.
It holds the lines of such a block and the last line without a newline in memory until each one ends.
After each piece it holds at most C<held_bytes> bytes of the unfinished line and at most as many of an open block.
Each bound applies to whole lines, so the place where a pipe cuts the stream never changes a verdict.
A line or a block beyond its bound makes the stream overlong: the reader drops its bytes and reads no more of the stream.

The reader takes bytes, and it reads a stream as C<prove> reads the output of a test process.
Under version 12 a line stays bytes, and only ASCII counts as a space, a digit, or a letter.
After a version line of 13 or 14 the reader decodes each line from UTF-8, as the iterator of a process in C<prove> does.
A letter immediately after C<ok> makes a longer word, so the line contains no test.
The process iterator on POSIX replaces malformed UTF-8 with the Unicode replacement character.
The Windows process iterator uses the PerlIO C<:utf8> layer, which assumes valid input.
Its verdict can vary between runs when a test writes malformed bytes.
The reader uses only the valid prefix of a Windows line to identify test results and directives.
In a comment or a delimited test description, a C<0xFE> or C<0xFF> byte ends the readable text.
A partial final character with at least one valid continuation byte can also end a comment or description.
Malformed result fields, directive names, and YAML lines fail the stream.

C<prove> drops an empty line that ends one read of the pipe.
Its verdict on such a stream under the pragma C<strict> depends on where the system cuts the output, so no reader of the stream alone can match it.
The reader keeps the empty line, as C<TAP::Parser> does for a text.
C<TAP::Parser> joins a line that holds C<not> alone to the next line on VMS, and the reader joins no lines.

=head1 FUNCTIONS

=head2 start

Returns the state before any piece.

A state has the keys C<grammar>, C<phase>, C<planned>, C<seen>, C<todo>, C<strict>, C<ignore_exit>, C<bailed>, C<blank>, C<block>, C<rest>, and C<overlong>.
C<phase> is C<failed> once a test failed or C<TAP::Parser> would report an error.
C<bailed> is true after a bail out.

=head2 feed

Returns the state after one more piece of the stream.
The piece holds bytes, as a pipe delivers them.
A line counts when its newline arrives.

=head2 finish

Returns the state of a stream that ends here.
The last line counts without a newline, and a YAML block that no line ended fails the stream.

=head2 failed_already

True when a failure or a bail out makes the final verdict a failure whatever follows.

=head2 passed

True when the stream that ends here passes and the process ended well.
The second argument is the wait status of the process.
A stream with a plan passes when no line failed it and the number of tests equals the plan.
A process ended well with a wait status of zero, and with every status after the pragma C<ignore_exit>.
An overlong stream never passes.

=head2 overlong

True when a line or a YAML block grew beyond C<held_bytes>, so the reader can't give the verdict of C<prove>.
An overlong stream hasn't failed, and the caller treats it as output beyond a limit.

=head2 held_bytes

The most bytes of an unfinished line that the reader holds after a piece, and the most bytes of an open YAML block.

=cut
