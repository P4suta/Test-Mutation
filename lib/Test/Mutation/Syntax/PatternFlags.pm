package Test::Mutation::Syntax::PatternFlags;
use v5.36;
use Types::Standard qw(Bool Enum InstanceOf Map);
use Type::Params    qw(signature_for);

our $VERSION = '0.001';

# Of the elements of a pattern, ^ and $ alone read the flag m, and . alone reads the flag s.
my %LINE_READER = map { $_ => 1 } qw(^ $);
my %ANY_READER  = map { $_ => 1 } qw(.);
my %READER      = ( m => \%LINE_READER, s => \%ANY_READER );

# The classes and the assertions that the rule knows, by their spelling.
my %CLASS     = map { $_ => 1 } qw(. \N \d \D \s \S \w \W \h \H \v \V \R \X);
my %ASSERTION = map { $_ => 1 } qw(^ $ \A \z \Z \b \B);

# The tokens that arrange the elements of a pattern without matching a character.
my %ARRANGING_TOKEN    = map { $_ => 1 } qw(Structure Delimiter Quantifier Greediness Whitespace Comment);
my %ARRANGING_GROUP    = map { $_ => 1 } qw(Assertion NamedCapture Subexpression BranchReset);
my %ARRANGING_OPERATOR = map { $_ => 1 } qw(| ^ -);
my %ARRANGING_CONTROL  = map { $_ => 1 } qw(\Q \E);

signature_for unread => ( positional => [ InstanceOf ['PPIx::Regexp'] ], returns => Map [ Enum [qw(m s)], Bool ] );

# The flags among m and s that no element of the pattern of a match or a substitution reads.
# A pattern with a token that the rule doesn't know reads both.
sub unread ($regex) {
    my $pattern = $regex->regular_expression or return {};
    return {} if _escapes_a_delimiter($pattern);
    my %unread = ( m => 1, s => 1 );
    for my $token ( $pattern->tokens ) {
        my $spelling = _spelling($token);
        return {} if !defined $spelling;
        for my $flag ( keys %unread ) {
            $unread{$flag} = 0 if $READER{$flag}{$spelling};
        }
    }
    return { map { $_ => 1 } grep { $unread{$_} } keys %unread };
}

# Perl removes the backslash before a delimiter before it compiles the pattern, so an escaped dot can match any character.
# The parser keeps the backslash, so a pattern that escapes a delimiter other than a slash is outside the rule.
sub _escapes_a_delimiter ($pattern) {
    my $text      = $pattern->content;
    my %delimiter = map { $_ => 1 } grep { $_ ne '/' } substr( $text, 0, 1 ), substr( $text, -1 );
    my @escaped   = substr( $text, 1, -1 ) =~ /\\(.)/gs;
    return scalar grep { $delimiter{$_} } @escaped;
}

# The spelling of a class or an assertion, the empty string for a token that reads no flag, or nothing for a token that the rule doesn't know.
sub _spelling ($token) {
    my $content = $token->content;
    return $content if $token->isa('PPIx::Regexp::Token::CharClass::Simple') && $CLASS{$content};
    return $content if $token->isa('PPIx::Regexp::Token::Assertion')         && $ASSERTION{$content};
    return q{}      if $token->isa('PPIx::Regexp::Token::Literal');
    return q{}      if $token->isa('PPIx::Regexp::Token::CharClass::POSIX');
    return q{}      if grep { $token->isa("PPIx::Regexp::Token::$_") } keys %ARRANGING_TOKEN;
    return q{}      if grep { $token->isa("PPIx::Regexp::Token::GroupType::$_") } keys %ARRANGING_GROUP;
    return q{}      if $token->isa('PPIx::Regexp::Token::Operator') && $ARRANGING_OPERATOR{$content};
    return q{}      if $token->isa('PPIx::Regexp::Token::Control')  && $ARRANGING_CONTROL{$content};
    return q{}      if _keeps_line_flags($token);
    return;
}

# A group or an inline modifier that neither sets m or s nor resets them with a caret leaves the flags of the match in force.
sub _keeps_line_flags ($token) {
    return 0
      if !$token->isa('PPIx::Regexp::Token::GroupType::Modifier') && !$token->isa('PPIx::Regexp::Token::Modifier');
    return $token->content =~ /[ms^]/ ? 0 : 1;
}

1;

__END__

=head1 NAME

Test::Mutation::Syntax::PatternFlags - The flags of a pattern that no element of it reads

=head1 DESCRIPTION

The flag C<m> changes what C<^> and C<$> match, and the flag C<s> changes what C<.> matches.
No other element of a pattern reads them, so the mutant that removes a flag that the pattern never reads is equivalent to the original.

=head2 unread

Takes a L<PPIx::Regexp> and returns the flags among C<m> and C<s> that no element of its pattern reads, as the keys of a hash.
The rule reads the pattern of a match or a substitution and never the replacement.
A token that the rule doesn't know, a group or an inline modifier that sets or resets C<m> or C<s>, or an escaped delimiter other than a slash makes the pattern read both flags.

=cut
