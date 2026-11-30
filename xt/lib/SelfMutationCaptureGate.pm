package SelfMutationCaptureGate;
use v5.36;
use File::Find ();
use File::Spec ();
use PPI;
use Test::Mutation::Project;

sub _document ($code) {
    return PPI::Document->new( \$code, feature_mods => { signatures => 1 } ) || die "the code does not parse\n";
}

sub _line ($token) {
    return $token->location->[0];
}

sub _value ($token) {
    return $token->string if $token->can('string');
    return $token->content;
}

sub _significant_tokens ($statement) {
    return grep { !$_->isa('PPI::Token::Whitespace') && !$_->isa('PPI::Token::Comment') } $statement->tokens;
}

sub _fixed_output_probe ($command) {
    return 1 if $command =~ /\A(?:qx\{git --version(?: 2>(?:\/dev\/null|"\$null"))?\}|`git --version`)\z/;
    return 1 if $command eq 'qx{getconf _NPROCESSORS_ONLN 2>/dev/null}';
    return 1 if $command eq 'qx{ps -o stat= -p $pid 2>/dev/null}';
    return 0;
}

my %FIXED_PIPE_PROBE = map { join( "\0", $_->[1]->@* ) => $_->[0] } (
    [ process_snapshot => [ 'ps',  '-axo',     'pid=,command=' ] ],
    [ repository_files => [ 'git', 'ls-files', '--cached', '--others', '--exclude-standard', '-z' ] ],
    [
        windows_times => [
            'powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', '$script',
            '$mode',          '$path',      '$epoch',           '@times'
        ]
    ],
);

sub _fixed_pipe_probe (@tokens) {
    my @arguments;
    for my $token (@tokens) {
        my $value = _value($token);
        last if $value eq 'or' || $value eq q{;};
        push @arguments, $value if $value ne q{,};
    }
    return exists $FIXED_PIPE_PROBE{ join "\0", @arguments };
}

sub _nearest_statement ($element) {
    my $parent = $element->parent;
    $parent = $parent->parent while $parent && !$parent->isa('PPI::Statement');
    return $parent;
}

sub _lexical_scope ($statement) {
    my $scope = $statement->parent;
    $scope = $scope->parent
      while $scope && !$scope->isa('PPI::Structure::Block') && !$scope->isa('PPI::Document');
    return $scope;
}

sub _visible_from ( $outer, $inner ) {
    my $scope = $inner;
    while ($scope) {
        return 1 if $scope == $outer;
        $scope = $scope->parent;
    }
    return 0;
}

sub _bounded_handle_violations ( $path, $document ) {
    my ( @captures, @handles, @bindings );
    my $positive_limit = qr{[1-9][0-9_]*(?:\s*[*]\s*[1-9][0-9_]*)*};
    for my $statement ( @{ $document->find('PPI::Statement') || [] } ) {
        my $content = $statement->content;
        my $scope   = _lexical_scope($statement);
        if ( $content =~ /\Amy\s+(\$\w+)\s*=\s*BoundedOutput->new\s*[(]\s*limit\s*=>\s*($positive_limit)\s*[)]\s*;\z/s )
        {
            push @captures, { variable => $1, scope => $scope };
            next;
        }
        if ( $content =~ /\Amy\s*[(]\s*(\$\w+)(?:\s*,\s*(\$\w+))?\s*[)]\s*=\s*(\$\w+)->handles\s*;\z/s ) {
            push @handles, { stdout => $1, stderr => $2 // q{}, capture => $3, scope => $scope };
            next;
        }
        my ( $stream, $handle ) = $content =~ /\Alocal\s+[*](STDOUT|STDERR)\s*=\s*(\$\w+)\s*;\z/s;
        next if !defined $stream;
        my ($first) = $statement->tokens;
        push @bindings, { stream => $stream, handle => $handle, scope => $scope, line => _line($first) };
    }

    my @violations;
    for my $binding (@bindings) {
        my ($peer) = grep { $_->{scope} == $binding->{scope} && $_->{stream} ne $binding->{stream} } @bindings;
        my $stream = lc $binding->{stream};
        my $other  = $stream eq 'stdout' ? 'stderr' : 'stdout';
        my ($pair) = grep {
                 _visible_from( $_->{scope}, $binding->{scope} )
              && $_->{$stream} eq $binding->{handle}
              && ( !$peer || $_->{$other} eq $peer->{handle} )
        } @handles;
        my ($capture) =
          $pair
          ? grep { $_->{variable} eq $pair->{capture} && _visible_from( $_->{scope}, $pair->{scope} ) } @captures
          : ();
        push @violations, "$path:$binding->{line} binds $binding->{stream} to an unbounded handle" if !$capture;
    }
    return @violations;
}

sub _read_token ( $statement, $handle ) {
    my @tokens = _significant_tokens($statement);
    for my $index ( 0 .. $#tokens ) {
        my $token = $tokens[$index];
        return $token
          if $token->isa('PPI::Token::QuoteLike::Readline')
          && $token->content eq "<$handle>"
          && _nearest_statement($token) == $statement;
        next if !$token->isa('PPI::Token::Word') || $token->content ne 'readline';
        next if _nearest_statement($token) != $statement;
        return $token
          if grep { $_->isa('PPI::Token::Symbol') && $_->content eq $handle } @tokens[ $index + 1 .. $#tokens ];
    }
    return;
}

sub _list_context ( $statement, $read ) {
    my @tokens = _significant_tokens($statement);
    my ($read_index) = grep { $tokens[$_] == $read } 0 .. $#tokens;
    return 0 if !defined $read_index;
    my ($array_index) =
      grep { $tokens[$_]->isa('PPI::Token::Symbol') && $tokens[$_]->content =~ /\A@/ } 0 .. $read_index - 1;
    return 0 if !defined $array_index;
    return
      scalar grep { $tokens[$_]->isa('PPI::Token::Operator') && $tokens[$_]->content eq q{=} }
      $array_index + 1 .. $read_index - 1;
}

sub _record_separator_local ($statement) {
    my @tokens = _significant_tokens($statement);
    return
      if !grep { $_->isa('PPI::Token::Word') && $_->content eq 'local' && _nearest_statement($_) == $statement }
      @tokens;
    my ($separator) =
      grep { $_->isa('PPI::Token::Magic') && $_->content eq '$/' && _nearest_statement($_) == $statement } @tokens;
    return $separator;
}

sub _before ( $one, $other ) {
    my ( $one_line,   $one_column )   = $one->location->@[ 0, 1 ];
    my ( $other_line, $other_column ) = $other->location->@[ 0, 1 ];
    return $one_line < $other_line || $one_line == $other_line && $one_column < $other_column;
}

sub _slurps ( $document, $handle ) {
    my @statements = @{ $document->find('PPI::Statement') || [] };
    my @locals     = map { [ $_, _record_separator_local($_) ] } @statements;
    @locals = grep { defined $_->[1] } @locals;
    for my $statement (@statements) {
        my $read = _read_token( $statement, $handle ) or next;
        return 1 if _list_context( $statement, $read );
        my $scope = _lexical_scope($statement);
        return 1
          if grep { _visible_from( _lexical_scope( $_->[0] ), $scope ) && _before( $_->[1], $read ) } @locals;
    }
    return 0;
}

sub _source ( $root, $path ) {
    my $name = File::Spec->catfile( $root, split m{/}, $path );
    open my $handle, '<:encoding(UTF-8)', $name or die "read $path: $!";
    my $source = do { local $/ = undef; readline $handle };
    close $handle or die "close $path: $!";
    return $source;
}

sub _support_modules ($root) {
    my %module;
    my @trees = grep { -d } map { File::Spec->catdir( $root, $_ ) } qw(t xt);
    for my $tree (@trees) {
        File::Find::find(
            {
                no_chdir => 1,
                wanted   => sub {
                    return if !-f || $File::Find::name !~ /[.]pm\z/;
                    my $path = File::Spec->abs2rel( $File::Find::name, $root );
                    $path =~ tr{\\}{/};
                    return if $path =~ m{\At/(?:fixtures|corpus)/};
                    my ($name) = $path =~ m{\A(?:t|xt)/(?:.*/)?lib/(.+)[.]pm\z};
                    return if !defined $name;
                    $name =~ s{/}{::}g;
                    push $module{$name}->@*, $path;
                },
            },
            $tree,
        );
    }
    return \%module;
}

sub _included_modules ($code) {
    return map { $_->module }
      grep { defined $_->module } @{ _document($code)->find('PPI::Statement::Include') || [] };
}

sub reachable_files ( $root, $include, $exclude ) {
    $root = File::Spec->rel2abs($root);
    my $modules = _support_modules($root);
    my @pending = Test::Mutation::Project::files( $root, $include, $exclude )->@*;
    my %seen;
    while ( defined( my $file = shift @pending ) ) {
        next if $seen{$file}++;
        my $source = _source( $root, $file );
        for my $module ( _included_modules($source) ) {
            push @pending, grep { !$seen{$_} } @{ $modules->{$module} || [] };
        }
    }
    return [ sort keys %seen ];
}

sub apply_exceptions ( $findings, $exceptions ) {
    my %unused = %$exceptions;
    my @blocking;
    for my $finding (@$findings) {
        if ( exists $unused{$finding} ) {
            delete $unused{$finding};
            next;
        }
        push @blocking, $finding;
    }
    push @blocking, map { "stale capture exception: $_ ($unused{$_})" } sort keys %unused;
    return \@blocking;
}

sub _opened_unbounded_handle ( $document, $current, $handle ) {
    my ($current_token) = _significant_tokens($current);
    my $current_scope = _lexical_scope($current);
    for my $statement ( @{ $document->find('PPI::Statement') || [] } ) {
        next if $statement == $current;
        my @tokens = _significant_tokens($statement);
        next if !@tokens || !_before( $tokens[0], $current_token );
        next if !_visible_from( _lexical_scope($statement), $current_scope );
        my ($open_index) = grep {
                 $tokens[$_]->isa('PPI::Token::Word')
              && $tokens[$_]->content eq 'open'
              && _nearest_statement( $tokens[$_] ) == $statement
        } 0 .. $#tokens;
        next if !defined $open_index;
        my ($mode_index) = grep { _value( $tokens[$_] ) =~ /\A>>?\z/ } $open_index + 1 .. $#tokens;
        next if !defined $mode_index;
        my ($opened) = reverse map { $_->content }
          grep { $_->isa('PPI::Token::Symbol') } @tokens[ $open_index + 1 .. $mode_index - 1 ];
        next if !defined $opened || $opened ne $handle;
        next
          if $statement->content =~ /(?:\bFile::Spec->devnull(?:[(][)])?|['"]\/dev\/null['"])\s*[)]?\s*(?:or\b|;|\z)/;
        return 1;
    }
    return 0;
}

sub _open_violation ( $path, $document, $statement ) {
    my @tokens = _significant_tokens($statement);
    my ($open_index) = grep {
             $tokens[$_]->isa('PPI::Token::Word')
          && $tokens[$_]->content eq 'open'
          && _nearest_statement( $tokens[$_] ) == $statement
    } 0 .. $#tokens;
    return if !defined $open_index;

    my ($mode_index) = grep { _value( $tokens[$_] ) =~ /\A(?:-|>)\|?[^>]*\z/ } $open_index + 1 .. $#tokens;
    return if !defined $mode_index;
    my $mode = _value( $tokens[$mode_index] );

    if ( $mode eq '-|' ) {
        return if _fixed_pipe_probe( @tokens[ $mode_index + 1 .. $#tokens ] );
        my ($handle) = reverse map { $_->content }
          grep { $_->isa('PPI::Token::Symbol') } @tokens[ $open_index + 1 .. $mode_index - 1 ];
        return if !defined $handle || !_slurps( $document, $handle );
        return "$path:" . _line( $tokens[$open_index] ) . ' captures a child through an unbounded single pipe';
    }
    my ($stream) = map { $tokens[$_]->content }
      grep { $tokens[$_]->isa('PPI::Token::Word') && $tokens[$_]->content =~ /\A(?:STDOUT|STDERR)\z/ }
      $open_index + 1 .. $mode_index - 1;
    return if !defined $stream;
    if ( $mode =~ /\A>&/ ) {
        my ($handle) = map { $_->content }
          grep { $_->isa('PPI::Token::Symbol') } @tokens[ $mode_index + 1 .. $#tokens ];
        return if !defined $handle || !_opened_unbounded_handle( $document, $statement, $handle );
        return "$path:" . _line( $tokens[$open_index] ) . " binds $stream to an unbounded handle";
    }
    return if $mode !~ /\A>/;

    return
      if $statement->content =~ /(?:\bFile::Spec->devnull(?:[(][)])?|['"]\/dev\/null['"])\s*[)]?\s*(?:or\b|;|\z)/;

    my $target = join q{}, map { $_->content } @tokens[ $mode_index + 1 .. $#tokens ];
    my $kind   = $target =~ /\\(?:my)?\$/ ? 'scalar' : 'regular file';
    return "$path:" . _line( $tokens[$open_index] ) . " redirects $stream to an unbounded $kind";
}

sub violations ( $path, $code ) {
    my $document = _document($code);
    my @violations;
    for my $statement ( @{ $document->find('PPI::Statement') || [] } ) {
        my $open = _open_violation( $path, $document, $statement );
        push @violations, $open if defined $open;
    }
    for my $command ( @{ $document->find('PPI::Token::QuoteLike::Command') || [] } ) {
        next if _fixed_output_probe( $command->content );
        push @violations, "$path:" . _line($command) . ' captures a command through an unbounded command substitution';
    }
    for my $word ( @{ $document->find('PPI::Token::Word') || [] } ) {
        if ( $word->content =~ /(?:\A|::)readpipe\z/ ) {
            push @violations, "$path:" . _line($word) . ' captures a command through unbounded readpipe';
            next;
        }
        next if $word->content !~ /(?:\A|::)open3\z/;
        push @violations, "$path:" . _line($word) . ' captures a child through unbounded open3 pipes';
    }
    push @violations, _bounded_handle_violations( $path, $document );
    my %seen;
    return [ grep { !$seen{$_}++ } @violations ];
}

1;
