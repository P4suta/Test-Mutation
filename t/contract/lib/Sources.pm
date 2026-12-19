package Sources;
use v5.36;
use List::Util ();
use PPI;

# What the source text of the library says: its messages, its lists of statuses, its variables of the environment,
# and its documentation.
# Each reader takes the text of one file, so a test feeds it a broken text and sees what it finds.

sub slurp ($path) {
    open my $handle, '<:encoding(UTF-8)', $path or die "read $path: $!";
    my $text = do { local $/ = undef; readline $handle };
    close $handle or die "close $path: $!";
    return $text;
}

sub _document ($code) {
    return PPI::Document->new( \$code, feature_mods => { signatures => 1 } ) || die "the code does not parse\n";
}

# A message as its fixed words, with a mark where the code puts a value.
my $VALUE    = "\x{2026}";
my $VARIABLE = qr/[\$\@](?:\{[^}]*\}|[[:alpha:]_]\w*(?:::\w+)*(?:(?:->)?(?:\[[^\]]*\]|\{[^}]*\}))*|[!\@&0-9])/;

sub _fixed ($token) {
    return $token->string if $token->isa('PPI::Token::Quote::Single') || $token->isa('PPI::Token::Quote::Literal');
    return $token->string =~ s/$VARIABLE/$VALUE/gr =~ s/\\n/\n/gr;
}

# The tokens of the message that follows a reporter: the last argument of a call, or the words up to the end of the statement.
sub _message_tokens ($word) {
    my $next = $word->snext_sibling or return;
    if ( $next->isa('PPI::Structure::List') ) {
        my @groups = ( [] );
        for my $token ( map { $_->schildren } $next->schildren ) {
            my $comma = $token->isa('PPI::Token::Operator') && $token->content eq q{,};
            $comma ? push @groups, [] : push $groups[-1]->@*, $token;
        }
        return $groups[-1]->@*;
    }
    my @tokens;
    for ( my $token = $next ; $token ; $token = $token->snext_sibling ) {
        last if $token->isa('PPI::Token::Structure') && $token->content eq q{;};
        last if $token->isa('PPI::Token::Word')      && $token->content =~ /\A(?:if|unless|for|foreach)\z/;
        push @tokens, $token;
    }
    return @tokens;
}

# A message with words of its own, and nothing for an error that the code only passes on.
sub _template ($word) {
    my @parts = map { $_->isa('PPI::Token::Quote') ? _fixed($_) : $VALUE }
      grep { !$_->isa('PPI::Token::Operator') } _message_tokens($word);
    my $text = join( q{}, @parts ) =~ s/\n+\z//r =~ s/(?:\Q$VALUE\E)+/$VALUE/gr;
    return $text =~ /[[:alpha:]]{2}/ ? $text : ();
}

# The subroutines that take the identifier of a message of the catalog as their first argument.
my %NAMES_A_MESSAGE = map { $_ => 1 }
  qw(Test::Mutation::Error::raise Test::Mutation::Message::text_of Test::Mutation::Message::row Test::Mutation::Message::warning);

# The first argument of every call that names a message: the identifier, or a mark for a value that the code computes.
sub identifiers ($code) {
    my $document = _document($code);
    my @named;
    for my $word ( grep { $NAMES_A_MESSAGE{ $_->content } } @{ $document->find('PPI::Token::Word') || [] } ) {
        my $list = $word->snext_sibling;
        next if !$list || !$list->isa('PPI::Structure::List');
        my ($first) = map { $_->schildren } $list->schildren;
        my $literal =
          $first && ( $first->isa('PPI::Token::Quote::Single') || $first->isa('PPI::Token::Quote::Literal') );
        push @named, $literal ? $first->string : 'a-computed-identifier';
    }
    return \@named;
}

# The number of places where the code catches an exception itself.
sub evals ($code) {
    my $document = _document($code);
    return scalar grep {
        my ( $before, $after ) = ( $_->sprevious_sibling, $_->snext_sibling );
        $_->content eq 'eval' && !( $after && $after->content eq '=>' ) && !( $before && $before->content eq '->' )
    } @{ $document->find('PPI::Token::Word') || [] };
}

# The messages that the code raises with `die` and its kin, and the ones that it hands to the named subroutines.
sub messages ( $code, @reporters ) {
    my %reporter = map { $_ => 1 } qw(die croak confess), @reporters;

    # The document owns its elements, so it stays in scope while the scan reads them.
    my $document = _document($code);
    my @words    = grep { $reporter{ $_->content } } @{ $document->find('PPI::Token::Word') || [] };

    # A name before a fat comma or behind an arrow is a key or a method, and `sub` before it defines the reporter.
    my @calls = grep {
        my ( $before, $after ) = ( $_->sprevious_sibling, $_->snext_sibling );
        !( $after && $after->content eq '=>' ) && !( $before && $before->content =~ /\A(?:->|sub)\z/ )
    } @words;
    return [ grep { defined } map { _template($_) } @calls ];
}

# A regular expression for the text of a message, from its fixed words.
sub pattern ($message) {
    my $pattern = join '.*', map { quotemeta } split /\Q$VALUE\E/, $message, -1;
    return qr/\A$pattern\z/s;
}

# What a statement holds itself: its elements of one class, without the ones inside a block of its own.
# The statements of a subroutine or of a branch stand in a block, and each of them answers for itself.
sub _own ( $statement, $wanted ) {
    return @{
        $statement->find(
            sub ( $top, $element ) {
                return undef if $element->isa('PPI::Structure::Block');    ## no critic (Subroutines::ProhibitExplicitReturnUndef)
                return $wanted->($element) ? 1 : 0;
            }
          )
          || []
    };
}

# A name stands in a list where it is a word of a word list, a key before a fat comma, or a key of a subscript.
# A name that the code returns, compares, or stores is a use of one status, and a decision between two of them is no list.
sub _listed ($token) {
    return 1 if $token->isa('PPI::Token::QuoteLike::Words');
    return 0 if !$token->isa('PPI::Token::Word') && !$token->isa('PPI::Token::Quote');
    my $next = $token->snext_sibling;
    return 1 if $next && $next->isa('PPI::Token::Operator') && $next->content eq '=>';
    my $holder = $token->parent;
    $holder = $holder->parent if $holder && $holder->isa('PPI::Statement::Expression');
    return $holder && $holder->isa('PPI::Structure::Subscript') ? 1 : 0;
}

sub _names_in ( $statement, $known ) {
    my @tokens = _own( $statement, \&_listed );
    my %found;
    for my $token (@tokens) {
        my @texts =
            $token->isa('PPI::Token::QuoteLike::Words') ? $token->literal
          : $token->isa('PPI::Token::Quote')            ? $token->string
          :                                               $token->content;
        $found{$_} = 1 for grep { $known->{$_} } @texts;
    }
    return keys %found;
}

# The number of statements that hold two or more names of a list, such as the statuses, each counted at its innermost.
sub lists_of ( $code, $names ) {
    my %known      = map { $_ => 1 } $names->@*;
    my $document   = _document($code);
    my @statements = @{ $document->find('PPI::Statement') || [] };
    my @holding    = grep { _names_in( $_, \%known ) > 1 } @statements;
    my %holding    = map  { $_->refaddr => 1 } @holding;
    return scalar grep {
        !_own( $_, sub ($element) { return $element->isa('PPI::Statement') && $holding{ $element->refaddr } } )
    } @holding;
}

my $ENVIRONMENT_NAME = qr/[[:upper:]][[:upper:][:digit:]_]*/;

sub _environment_names ( $key, $text ) {
    my ($literal) = $key =~ /\A['"]?($ENVIRONMENT_NAME)['"]?\z/;
    return $literal if defined $literal;
    my ($prefix) = $key =~ /\A"(TEST_MUTATION_(?:SPEC|RECORD)_G)\$\w+"\z/;
    return $prefix . 'n' if defined $prefix;
    if ( $key =~ /\A(\w+)\(\)\z/ ) {
        my $function = $1;
        my ( $family, $base ) = $text =~
          /sub\s+\Q$function\E\s*\{\s*return\s+\$GENERATION\s*\?\s*"(TEST_MUTATION_(?:SPEC|RECORD)_G)\$GENERATION"\s*:\s*'(TEST_MUTATION_(?:SPEC|RECORD))'\s*;\s*\}/s;
        return ( $base, $family . 'n' ) if defined $family;
    }
    if ( $key =~ /\A'\s*[.]\s*(\$\w+)\s*[.]\s*'\z/ ) {
        my $variable = $1;
        my ($family) = $text =~ /my\s+\Q$variable\E\s*=\s*"(TEST_MUTATION_(?:SPEC|RECORD)_G)\$\w+"\s*;/;
        return $family . 'n' if defined $family;
    }
    return "unresolved environment key: $key";
}

sub environment ($code) {
    my $document = _document($code);
    $document->prune('PPI::Token::Comment');
    $document->prune('PPI::Token::Pod');
    my $text       = $document->serialize =~ s/^__END__\n.*//msr;
    my @subscripts = $text                =~ /\$(?:ENV|env)\{\s*([^}]*?)\s*\}/g;
    my @names      = $text                =~ /(?:\$env|\$inherited|\{env\})(?:->)?\{($ENVIRONMENT_NAME)\}/g;
    push @names, _environment_names( $_, $text ) for @subscripts;
    for my $slice ( $text =~ /\@ENV\{qw\(([^)]*)\)\}/g ) {
        push @names, split q{ }, $slice;
    }
    for my $initial ( $text =~ /my\s+%env\s*=\s*[(]([^;]+)[)];/g ) {
        push @names, $initial =~ /\b($ENVIRONMENT_NAME)\s*=>/g;
    }

    # The hash of changes may hold a value with braces, such as q{C}, so the scan takes the whole balanced hash.
    while ( $text =~ /Environment::scoped\(\s*(\{(?:[^{}]++|(?1))*\})/g ) {
        push @names, $1 =~ /\b($ENVIRONMENT_NAME)\s*=>/g;
    }
    for my $removed ( $text =~ /Environment::scoped\(\s*\{\s*map\s*\{\s*\$_\s*=>\s*undef\s*\}\s*qw\(([^)]*)\)/g ) {
        push @names, split q{ }, $removed;
    }
    my %names = map { $_ => 1 } @names;
    return [ sort keys %names ];
}

# The documentation of a file: its text, its verbatim paragraphs without their indent, and the texts of its code references.
sub documentation ($text) {
    my $document = PPI::Document->new( \$text ) || die "the text does not parse\n";
    my @pod      = map { $_->content } @{ $document->find('PPI::Token::Pod') || [] };
    my ( @blocks, @references );
    for my $paragraph ( map { split /\n{2,}/ } @pod ) {
        if ( $paragraph =~ /\A[ \t]/ ) {
            push @blocks, $paragraph =~ s/^[ ]{4}//mgr;
            next;
        }
        push @references, map { s/\A\s+|\s+\z//gr } grep { defined } $paragraph =~ /C<<\s+(.+?)\s+>>|C<([^<>]+)>/g;
    }
    return { text => join( q{}, @pod ), blocks => \@blocks, references => \@references };
}

# Perl runs the handler of a signal at its next safe point, so a signal that lands just before a wait starts waits for the whole wait.
# A wait in the block of a handler, after the handler, keeps the handler of a signal short only with a literal timeout below a second.
# A watchdog of the process itself and the hooks of warnings and deaths are no signals from another process.
my %OWN_SIGNAL = map { $_ => 1 } qw(__WARN__ __DIE__ ALRM);

# The units of the timeout of each wait in a second.
my %UNITS = ( sleep => 1, select => 1, usleep => 1e6, nanosleep => 1e9 );

sub late_handlers ($code) {
    return _late_handlers( _document($code), 0 );
}

sub _late_handlers ( $document, $offset ) {
    $document->index_locations;
    my @found;
    my @waits = _long_waits($document);
    for my $handler ( _handlers($document) ) {
        my ( $name, $statement ) = @$handler;
        my $block = _block_of($statement);
        for my $wait ( grep { _within( $_->[1], $block ) && _follows( $_->[1], $statement ) } @waits ) {
            push @found, sprintf '%s handler before a wait %s at line %d', $name, $wait->[0],
              $offset + $wait->[1]->line_number;
        }
    }
    for my $literal ( _all( $document, 'PPI::Token::HereDoc', 'PPI::Token::Quote' ) ) {
        my $script = _script($literal);
        next if $script !~ /\$SIG\{/;
        my $inner = PPI::Document->new( \$script ) or next;
        push @found, _late_handlers( $inner, $offset + $literal->line_number );
    }
    return @found;
}

sub _all ( $document, @classes ) {
    return @{
        $document->find(
            sub ( $top, $node ) {
                List::Util::any { $node->isa($_) } @classes;
            }
          )
          || []
    };
}

sub _handlers ($document) {
    my @handlers;
    for my $statement ( _all( $document, 'PPI::Statement' ) ) {
        my ($name) = $statement->content =~ /\A\s*(?:local\s+)?\$SIG\{\s*['"]?(\w+)['"]?\s*\}\s*=\s*sub\b/;
        push @handlers, [ $name, $statement ] if defined $name && !$OWN_SIGNAL{$name};
    }
    return @handlers;
}

# Every wait but one with a single literal timeout below a second, described for a report.
sub _long_waits ($document) {
    my @waits;
    for my $word ( _all( $document, 'PPI::Token::Word' ) ) {
        my ($call) = $word->content =~ /\A(?:CORE::|Time::HiRes::|POSIX::)?(sleep|usleep|nanosleep|select|pause)\z/
          or next;
        next if !_calls($word);
        my @arguments = _arguments($word);
        @arguments = _flattened(@arguments) if $call eq 'select';
        next if $call eq 'select' && @arguments != 4;
        my $length =
          $call eq 'pause'
          ? 'with no bound'
          : _length( $call eq 'select' ? $arguments[3] : $arguments[0], $UNITS{$call} );
        push @waits, [ $length, $word ] if defined $length;
    }
    return @waits;
}

# The length of a wait with a timeout, or nothing for a single literal below a second.
sub _length ( $timeout, $units ) {
    return 'with no bound'             if !$timeout      || @$timeout == 1 && $timeout->[0]->content eq 'undef';
    return 'without a literal timeout' if @$timeout != 1 || !$timeout->[0]->isa('PPI::Token::Number');
    my $seconds = $timeout->[0]->literal / $units;
    return $seconds >= 1 ? "of $seconds seconds" : undef;
}

# A word that calls a function, rather than a method, the name of a sub, or a quoted hash key.
sub _calls ($word) {
    my ( $before, $after, $parent ) = ( $word->sprevious_sibling, $word->snext_sibling, $word->parent );
    return 0 if $before && ( $before->content eq '->' || $before->content eq 'sub' );
    return 0 if $after  && $after->content eq '=>';
    return !( $parent->parent && $parent->parent->isa('PPI::Structure::Subscript') && $parent->schildren == 1 );
}

# The arguments of a call as lists of elements, read from its parentheses or as Perl reads the arguments of a list operator.
# A named unary operator reads a prefix of the first argument, so one literal there is the timeout under either reading.
sub _arguments ($word) {
    my $next = $word->snext_sibling;
    return _split( map { $_->schildren } $next->schildren ) if $next && $next->isa('PPI::Structure::List');
    my @elements;
    for ( my $element = $next ; $element ; $element = $element->snext_sibling ) {
        last
          if $element->isa('PPI::Token::Structure')
          || $element->content =~ /\A(?:for|foreach|while|until|if|unless|and|or|xor)\z/;
        push @elements, $element;
    }
    return _split(@elements);
}

# Elements split at each comma or fat comma into the arguments of a list.
sub _split (@elements) {
    my @arguments = ( [] );
    for my $element (@elements) {
        if ( $element->isa('PPI::Token::Operator') && $element->content =~ /\A(?:,|=>)\z/ ) {
            push @arguments, [];
            next;
        }
        push @{ $arguments[-1] }, $element;
    }
    return grep { @$_ } @arguments;
}

# The arguments of a list operator, whose one parenthesized argument, also behind a unary plus, Perl flattens into the list.
# A wait with a scalar prototype takes the last value of such a list instead, so its timeout stays one nested list.
sub _flattened (@arguments) {
    return @arguments if @arguments != 1;
    my @elements = @{ $arguments[0] };
    shift @elements   if @elements == 2 && $elements[0]->isa('PPI::Token::Operator') && $elements[0]->content eq '+';
    return @arguments if @elements != 1 || !$elements[0]->isa('PPI::Structure::List');
    return _flattened( _split( map { $_->schildren } $elements[0]->schildren ) );
}

sub _follows ( $later, $earlier ) {
    my ( $at, $from ) = map { $_->location } $later, $earlier;
    return ( $at->[0] <=> $from->[0] || $at->[1] <=> $from->[1] ) >= 0;
}

sub _block_of ($node) {
    my $parent = $node->parent;
    $parent = $parent->parent while !$parent->isa('PPI::Structure::Block') && !$parent->isa('PPI::Document');
    return $parent;
}

# A loop or a condition runs in the scope of its block, and the body of a sub or of a phase block such as BEGIN runs in its own.
sub _within ( $node, $block ) {
    my $inner = _block_of($node);
    until ( $inner == $block ) {
        return 0 if $inner->isa('PPI::Document') || _own_scope($inner);
        $inner = _block_of($inner);
    }
    return 1;
}

sub _own_scope ($block) {
    my $before = $block->sprevious_sibling;
    return
         $block->parent->isa('PPI::Statement::Sub')
      || $block->parent->isa('PPI::Statement::Scheduled')
      || ( $before && $before->content eq 'sub' );
}

# The text of a script that a test writes or runs: an interpolating literal reads as its unescaped text.
sub _script ($literal) {
    if ( $literal->isa('PPI::Token::HereDoc') ) {
        my $text = join q{}, $literal->heredoc;
        return $literal->content =~ /<<~?\s*'/ ? $text : _unescaped($text);
    }
    my $text = $literal->string;
    return $literal->isa('PPI::Token::Quote::Single') || $literal->isa('PPI::Token::Quote::Literal')
      ? $text
      : _unescaped($text);
}

my %ESCAPE = ( n => "\n", t => "\t", r => "\r" );

sub _unescaped ($text) {
    return $text =~ s{\\(.)}{exists $ESCAPE{$1} ? $ESCAPE{$1} : $1}gesr;
}

1;
