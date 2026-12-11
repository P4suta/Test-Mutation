package Test::Mutation::Diff;
use v5.36;
use Types::Standard qw(ArrayRef Bool HashRef Int Str Tuple);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;

our $VERSION = '0.001';

my $RANGES   = ArrayRef [ Tuple [ Int, Int ] ];
my $COUNT    = qr/(?:,([0-9]+))?/;
my $HUNK     = qr/\A@@ -[0-9]+$COUNT [+]([0-9]+)$COUNT @@/;
my $EXTENDED = do {
    my $headers = join q{|}, map { quotemeta } '--- ', 'index ', 'old mode ', 'new mode ', 'deleted file mode ',
      'new file mode ', 'similarity index ', 'dissimilarity index ', 'rename from ', 'rename to ', 'copy from ',
      'copy to ';
    qr/\A(?:$headers)/;
};
my %ESCAPE =
  ( a => "\a", b => "\b", t => "\t", n => "\n", v => "\x0b", f => "\f", r => "\r", q{"} => q{"}, q{\\} => q{\\} );

signature_for changed_lines => ( positional => [Str], returns => HashRef [$RANGES] );

# Hunk headers count their lines, so a content line that looks like a header can't end a hunk.
sub changed_lines ($diff) {
    my %changed;
    my $reader = { section => 'start', path => undef, old => 0, new => 0, number => 0 };
    for my $line ( split /\n/, $diff ) {
        $reader->{number}++;
        if ( $reader->{old} > 0 || $reader->{new} > 0 ) { _count( $reader, $line ) }
        else                                            { _section( $reader, $line, \%changed ) }
    }
    _unreadable( $reader->{number}, 'the last hunk has fewer lines than its header counts' )
      if $reader->{old} > 0 || $reader->{new} > 0;
    return \%changed;
}

# Each mark consumes old and new lines; a settings-trimmed blank context line has no mark, and a no-newline note none.
my %CONSUMES = ( q{-} => [ 1, 0 ], q{+} => [ 0, 1 ], q{ } => [ 1, 1 ], q{} => [ 1, 1 ], q{\\} => [ 0, 0 ] );

sub _count ( $reader, $line ) {
    my $consumes = $CONSUMES{ substr $line, 0, 1 }
      or _unreadable( $reader->{number}, 'a hunk has fewer lines than its header counts' );
    $reader->{old} -= $consumes->[0];
    $reader->{new} -= $consumes->[1];
    _unreadable( $reader->{number}, 'a hunk has more lines than its header counts' )
      if $reader->{old} < 0 || $reader->{new} < 0;
    return;
}

sub _section ( $reader, $line, $changed ) {
    my $section = $reader->{section};
    if ( $line =~ /\Adiff --git / ) {
        @$reader{qw(section path)} = ( 'header', undef );
        return;
    }
    if ( $section eq 'header' && $line =~ /\A[+]{3} (.+)\z/ ) {
        @$reader{qw(section path)} = ( 'hunks', _new_path( $1, $reader->{number} ) );
        return;
    }
    if ( $section eq 'hunks' && $line =~ $HUNK ) {
        my ( $start, $new ) = ( $2, $3 // 1 );
        @$reader{qw(old new)} = ( $1 // 1, $new );
        push $changed->{ $reader->{path} }->@*, [ 0 + $start, $start + $new - 1 ]
          if defined $reader->{path} && $new > 0;
        return;
    }
    return if $section eq 'header' && $line =~ $EXTENDED || $section ne 'start' && $line =~ /\A\\ /;
    return _unreadable( $reader->{number}, "the line doesn't belong to a file section" );
}

# Git ends a name that contains a space with a tab, and quotes a name with special bytes in C style.
sub _new_path ( $name, $number ) {
    $name =~ s/\t\z//;
    return if $name eq '/dev/null';
    if ( $name =~ /\A"(.*)"\z/ ) {
        $name = _unquote( $1, $number );
    }
    $name =~ s{\Ab/}{} or _unreadable( $number, 'the new file name lacks its b/ prefix' );
    return $name;
}

sub _unquote ( $quoted, $number ) {
    my $name = q{};
    while ( length $quoted ) {
        if    ( $quoted =~ s/\A([^"\\]+)// )         { $name .= $1 }
        elsif ( $quoted =~ s/\A\\([0-3][0-7]{2})// ) { $name .= pack 'C', oct $1 }
        elsif ( $quoted =~ s/\A\\([abtnvfr"\\])// )  { $name .= $ESCAPE{$1} }
        else { _unreadable( $number, 'a quoted file name has an unknown escape' ) }
    }
    return $name;
}

sub _unreadable ( $number, $reason ) {
    return Test::Mutation::Error::raise( 'git-diff-unreadable', reason => "line $number: $reason" );
}

signature_for touches => ( positional => [ $RANGES, Int, Int ], returns => Bool );

sub touches ( $ranges, $first, $last ) {
    for my $range ( $ranges->@* ) {
        return 1 if $range->[0] <= $last && $range->[1] >= $first;
    }
    return 0;
}

1;

__END__

=head1 NAME

Test::Mutation::Diff - find the lines a unified diff changed

=head1 SYNOPSIS

    my $changed = Test::Mutation::Diff::changed_lines($diff_text);
    my $touched = Test::Mutation::Diff::touches( $changed->{'lib/A.pm'}, 10, 12 );

=head1 FUNCTIONS

=head2 changed_lines

Reads a unified diff from C<git diff> with the C<a/> and C<b/> prefixes and returns, for each file, the line ranges that the new side added or modified.
Deleted lines and deleted files yield no range.
A quoted file name is unquoted to its bytes, and the counts of each hunk header bound its lines.
A line outside a file section, a hunk with other than its counted lines, or a malformed file name raises C<git-diff-unreadable>.

=head2 touches

True when the lines from C<$first> to C<$last> overlap one of the ranges.

=cut
