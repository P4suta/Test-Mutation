use v5.36;
use Test2::V0;
use PPI;
use lib 't/lib';
use Gate;
use Library;

# A test that skips itself goes missing without notice.
# Every skip therefore goes through Capability, which fails where a job requires the capability.

my %SKIPS = map { $_ => 1 } qw(skip skip_all todo_skip);

sub direct_skips ($code) {
    my $document = PPI::Document->new( \$code ) or die "the test file does not parse\n";
    my @words    = grep { $SKIPS{ $_->content } } @{ $document->find('PPI::Token::Word') || [] };

    # A method named skip belongs to its object, and a key named skip belongs to its list.
    # `plan skip_all => $reason` is a skip all the same.
    my @calls = grep {
        my ( $before, $after ) = ( $_->sprevious_sibling, $_->snext_sibling );
        my $method = $before && $before->content eq '->';
        my $key    = $after  && $after->content eq '=>' && $_->content ne 'skip_all';
        !$method && !$key
    } @words;
    return [ map { sprintf 'line %d calls %s', $_->line_number, $_->content } @calls ];
}

# cmd.exe fails a redirect to /dev/null and runs nothing, so a probe of a capability reads nothing on Windows.
sub null_redirects ($code) {
    my $document = PPI::Document->new( \$code ) or die "the test file does not parse\n";
    my @commands = grep { $_->content =~ m{>\s*/dev/null} }
      map { @{ $document->find($_) || [] } } 'PPI::Token::QuoteLike::Command', 'PPI::Token::QuoteLike::Backtick';
    return [ map { sprintf 'line %d redirects a shell command to /dev/null', $_->line_number } @commands ];
}

# On Windows, Cwd::abs_path keeps a short name such as RUNNER~1 in a temporary directory, where the driver reports the long name.
my %TEMPORARY_DIRECTORIES = map { $_ => 1 } qw(tempdir File::Temp::tempdir);

sub short_temporaries ($code) {
    my $document = PPI::Document->new( \$code ) or die "the test file does not parse\n";
    my @calls    = grep {
        my $list  = $_->snext_sibling;
        my $first = $list && $list->isa('PPI::Structure::List') && $list->find_first('PPI::Token::Word');
        $first && $TEMPORARY_DIRECTORIES{ $first->content }
    } grep { $_->content =~ /\A(?:Cwd::)?abs_path\z/ } @{ $document->find('PPI::Token::Word') || [] };
    return [ map { sprintf 'line %d resolves a temporary directory with Cwd::abs_path', $_->line_number } @calls ];
}

# The glob of Perl splits its pattern at each space and reads the quotes in it, so a spaced temporary directory matches nothing.
# File::Glob::bsd_glob reads its pattern whole.
sub split_globs ($code) {
    my $document = PPI::Document->new( \$code ) or die "the test file does not parse\n";
    my @calls    = grep {
        my ( $before, $after ) = ( $_->sprevious_sibling, $_->snext_sibling );
        !( $before && $before->content eq '->' ) && !( $after && $after->content eq '=>' )
    } grep { $_->content =~ /\A(?:CORE::(?:GLOBAL::)?)?glob\z/ } @{ $document->find('PPI::Token::Word') || [] };
    my @operators =
      grep { $_->content !~ /\A<\$?\w*>\z/ } @{ $document->find('PPI::Token::QuoteLike::Readline') || [] };
    return [
        map { sprintf 'line %d globs with the glob of Perl', $_->line_number }
          sort { $a->line_number <=> $b->line_number } @calls,
        @operators
    ];
}

# A symbolic name reads an apostrophe or a double colon of a path as a package separator.
# The stash of main reads the name of the glob of a source file whole.
sub symbolic_source_globs ($code) {
    my @lines = split /\n/, $code;
    return [
        map  { sprintf 'line %d names the glob of a source file symbolically', $_ + 1 }
        grep { $lines[$_] =~ /[\@%\$*]\{\s*"(?:(?:main)?::)?_<\$/ } keys @lines
    ];
}

sub lexical_scope ($element) {
    my $scope = $element->parent;
    $scope = $scope->parent
      while $scope && !$scope->isa('PPI::Structure::Block') && !$scope->isa('PPI::Document');
    return $scope;
}

sub visible_from ( $outer, $inner ) {
    my $scope = $inner;
    while ($scope) {
        return 1 if $scope == $outer;
        $scope = $scope->parent;
    }
    return 0;
}

sub before ( $one, $other ) {
    my ( $one_line,   $one_column )   = $one->location->@[ 0, 1 ];
    my ( $other_line, $other_column ) = $other->location->@[ 0, 1 ];
    return $one_line < $other_line || $one_line == $other_line && $one_column < $other_column;
}

sub statement_tokens ($statement) {
    return grep { !$_->isa('PPI::Token::Whitespace') && !$_->isa('PPI::Token::Comment') } $statement->tokens;
}

sub capability_call ( $statement, $operation ) {
    my @tokens = statement_tokens($statement);
    for my $index ( 0 .. $#tokens ) {
        next if !$tokens[$index]->isa('PPI::Token::Word');
        next if $tokens[$index]->content ne "Capability::$operation";
        return 1
          if grep { $_->isa('PPI::Token::Quote') && $_->string eq 'posix-processes' } @tokens[ $index + 1 .. $#tokens ];
    }
    return 0;
}

sub signal_callback_tokens ($document) {
    my @callbacks;
    for my $word ( @{ $document->find('PPI::Token::Word') || [] } ) {
        if ( $word->content =~ /\ADiscovery::Faults::signalled(?:_twice)?\z/ ) {
            push @callbacks, $word;
            next;
        }
        next if $word->content ne 'signal_when' && $word->content ne 'during';
        my $arrow = $word->snext_sibling;
        my $sub   = $arrow && $arrow->snext_sibling;
        push @callbacks, $word
          if $arrow && $arrow->content eq '=>' && $sub && $sub->isa('PPI::Token::Word') && $sub->content eq 'sub';
    }
    return @callbacks;
}

sub guarded_by_condition ( $callback, $statements ) {
    my $ancestor = $callback->parent;
    while ($ancestor) {
        if ( $ancestor->isa('PPI::Statement::Compound') ) {
            my ($condition) = grep { $_->isa('PPI::Structure::Condition') } $ancestor->children;
            if ($condition) {
                return 1 if capability_call( $condition, 'has' );
                my %condition_symbol = map { $_->content => 1 }
                  grep { $_->isa('PPI::Token::Symbol') } $condition->tokens;
                for my $statement (@$statements) {
                    next if !capability_call( $statement, 'has' );
                    my @tokens = statement_tokens($statement);
                    next     if !grep { $_->isa('PPI::Token::Symbol') && $condition_symbol{ $_->content } } @tokens;
                    next     if !before( $tokens[0], $callback );
                    return 1 if visible_from( lexical_scope($statement), lexical_scope($callback) );
                }
            }
        }
        $ancestor = $ancestor->parent;
    }
    return 0;
}

sub preceding_tokens_in_scope ( $statement, $callback ) {
    my @tokens = statement_tokens($statement);
    return if !@tokens || !before( $tokens[0], $callback );
    return if !visible_from( lexical_scope($statement), lexical_scope($callback) );
    return \@tokens;
}

sub guarded_by_prior_capability ( $callback, $statements ) {
    for my $statement (@$statements) {
        my $tokens = preceding_tokens_in_scope( $statement, $callback ) or next;
        return 1 if capability_call( $statement,  'need' );
        next     if !capability_call( $statement, 'has' );
        my %content = map { $_->content => 1 } @$tokens;
        return 1 if $content{or} && $content{return};
    }
    return 0;
}

sub forced_windows_adapter ( $callback, $statements ) {
    for my $statement (@$statements) {
        my $tokens  = preceding_tokens_in_scope( $statement, $callback ) or next;
        my %content = map { $_->content => 1 } @$tokens;
        return 1
          if $content{local} && $content{'$BoundedCommandCapture::WINDOWS'} && $content{'='} && $content{1};
    }
    return 0;
}

sub ungated_signal_callbacks ($code) {
    my $document   = PPI::Document->new( \$code ) or die "the test file does not parse\n";
    my @statements = @{ $document->find('PPI::Statement') || [] };
    my @ungated;
    for my $callback ( signal_callback_tokens($document) ) {
        my $gated =
             guarded_by_condition( $callback, \@statements )
          || guarded_by_prior_capability( $callback, \@statements )
          || forced_windows_adapter( $callback, \@statements );
        push @ungated, 'ungated signal callback' if !$gated;
    }
    return \@ungated;
}

subtest 'the gate rejects a test that skips on its own' => sub {
    is direct_skips("use Test2::V0;\nskip_all 'no git' if !\$git;\nok 1;\n"), ['line 2 calls skip_all'],
      'a file that skips itself';
    is direct_skips("SKIP: {\n    skip 'no git', 1 if !\$git;\n    ok 1;\n}\n"), ['line 2 calls skip'],
      'a skipped block';
    is direct_skips("use Test::More;\nplan skip_all => 'no git';\n"), ['line 2 calls skip_all'], 'a skipping plan';
    is direct_skips("Capability::need( 'git', \$git, 'no git' );\n# skip_all 'x'\nmy \$t = q{skip 'x'};\nok 1;\n"), [],
      'a capability, a comment, and a string';
    is direct_skips("\$context->skip( 'a case', 'no git' );\n"),        [], 'a method of another object';
    is direct_skips("snapshot( root => \$root, skip => ['.git'] );\n"), [], 'a key of a list';
};

subtest 'the gate rejects a shell command that redirects to /dev/null' => sub {
    is null_redirects("my \$git = length qx{git --version 2>/dev/null};\n"),
      ['line 1 redirects a shell command to /dev/null'], 'a probe in qx';
    is null_redirects("ok 1;\nmy \$online = `getconf _NPROCESSORS_ONLN 2> /dev/null`;\n"),
      ['line 2 redirects a shell command to /dev/null'], 'a probe in backticks';
    is null_redirects("my \$null = File::Spec->devnull;\nmy \$git = length qx{git --version 2>\"\$null\"};\n"), [],
      'the null device of File::Spec';
    is null_redirects("system 'git', '-c', 'core.hooksPath=/dev/null', 'init';\nmy \$t = q{2>/dev/null};\n"), [],
      'a path argument of git and a string';
};

subtest 'the gate rejects a temporary directory that Cwd::abs_path resolves' => sub {
    is short_temporaries("my \$root = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );\n"),
      ['line 1 resolves a temporary directory with Cwd::abs_path'], 'a qualified call';
    is short_temporaries("ok 1;\nmy \$root = abs_path( tempdir( CLEANUP => 1 ) );\n"),
      ['line 2 resolves a temporary directory with Cwd::abs_path'], 'an imported call';
    is short_temporaries("my \$root = PhysicalPath::temporary();\nmy \$lib = Cwd::abs_path('lib');\n"), [],
      'the physical path of a temporary directory and another directory';
    is short_temporaries("my \$t = q{Cwd::abs_path( File::Temp::tempdir() )};\n"), [], 'a string';
};

subtest 'the gate rejects the glob of Perl, which splits a temporary directory at its spaces' => sub {
    is split_globs("my \@files = glob \"\$root/*\";\n"), ['line 1 globs with the glob of Perl'], 'a call of glob';
    is split_globs("ok 1;\nmy \@files = CORE::glob(\"\$root/*\");\n"), ['line 2 globs with the glob of Perl'],
      'a qualified call';
    is split_globs("my \@files = <\$root/*>;\n"), ['line 1 globs with the glob of Perl'], 'a glob in angle brackets';
    is split_globs("my \@files = File::Glob::bsd_glob(\"\$root/*\");\n"),             [], 'the glob of File::Glob';
    is split_globs("my \$line = <\$handle>;\nmy \$in = <STDIN>;\nmy \$next = <>;\n"), [], 'a read of a handle';
    is split_globs("my \$t = q{glob '*'};\nmy \%h = ( glob => 1 );\n\$set->glob;\n"), [],
      'a string, a key, and a method';
};

subtest 'the gate rejects a symbolic name of the glob of a source file' => sub {
    my $rejected = ['line 1 names the glob of a source file symbolically'];
    is symbolic_source_globs("my \$lines = \\\@{\"main::_<\$path\"};\n"), $rejected, 'an array of a qualified name';
    is symbolic_source_globs("my \$table = *{\"_<\$main\"}{ARRAY};\n"),   $rejected, 'a glob of an unqualified name';
    is symbolic_source_globs("my \$lines = \\\@{ \$main::{\"_<\$path\"} };\n"), [],  'the stash of main';
    is symbolic_source_globs("my \$glob = \\*{'main::_<bin/fake-main'};\n"),    [],  'a literal name';
};

subtest 'signal callbacks require a capability gate on their execution path' => sub {
    my $callback = "capture( signal_when => sub { return 'TERM' } );\n";
    is ungated_signal_callbacks($callback), ['ungated signal callback'], 'an unconditional callback is rejected';
    is ungated_signal_callbacks("# Capability::need( 'posix-processes', 1, 'x' );\n$callback"),
      ['ungated signal callback'], 'a comment cannot gate a callback';
    is ungated_signal_callbacks("my \$text = q{signal_when => sub};\n"), [], 'a string cannot introduce a callback';
    is ungated_signal_callbacks("Capability::has( 'posix-processes', 1, 'x' );\n$callback"),
      ['ungated signal callback'], 'an unused capability observation cannot gate a callback';
    is ungated_signal_callbacks("Capability::need( 'posix-processes', 1, 'x' );\n$callback"), [],
      'a required file capability gates the later callback';
    is ungated_signal_callbacks(
        "subtest 'signals' => sub { Capability::has( 'posix-processes', 1, 'x' ) or return; $callback};\n"),
      [], 'a guarded return gates the rest of its lexical callback path';
    is ungated_signal_callbacks(
        "my \$posix = Capability::has( 'posix-processes', 1, 'x' );\nif (\$posix) { Discovery::Faults::signalled(); }\n"
      ),
      [], 'a capability result gates the conditional callback path';
    is ungated_signal_callbacks(
        "local \$BoundedCommandCapture::WINDOWS = 1;\ncapture( signal_when => sub { return 'TERM' } );\n"),
      [], 'a forced Windows adapter path cannot deliver a POSIX signal';
};

sub source ($file) {
    open my $handle, '<:encoding(UTF-8)', $file or die "read $file: $!";
    my $code = do { local $/ = undef; readline $handle };
    close $handle or die "close $file: $!";
    return $code;
}

my @files   = map  { Library::tests($_)->@* } 't', 'xt';
my @helpers = grep { !m{\A(?:t/fixtures|t/corpus|xt/controls)/} } map { Library::modules($_)->@* } 't', 'xt';
my @found;
my @ungated_signal_callbacks;
my @null_redirects;
my @short_temporaries;
my @split_globs;
my @symbolic_source_globs;

for my $file ( grep { !m{\At/(?:fixtures|corpus)/} } @files ) {
    my $code = source($file);
    push @found,                    map { "$file: $_" } direct_skips($code)->@*;
    push @ungated_signal_callbacks, map { "$file: $_" } ungated_signal_callbacks($code)->@* if $file ne __FILE__;
    push @null_redirects,           map { "$file: $_" } null_redirects($code)->@*;
    push @short_temporaries,        map { "$file: $_" } short_temporaries($code)->@*;
    push @split_globs,              map { "$file: $_" } split_globs($code)->@*;
    push @symbolic_source_globs,    map { "$file: $_" } symbolic_source_globs($code)->@*;
}
my @modules = Library::modules('lib')->@*;
for my $file ( @helpers, @modules ) {
    my $code = source($file);
    push @symbolic_source_globs, map { "$file: $_" } symbolic_source_globs($code)->@*;
    next if $file =~ m{\Alib/};
    push @null_redirects,    map { "$file: $_" } null_redirects($code)->@*;
    push @short_temporaries, map { "$file: $_" } short_temporaries($code)->@*;
    push @split_globs,       map { "$file: $_" } split_globs($code)->@*;
}
is \@found,          [], 'no test skips without naming a capability';
is \@null_redirects, [], 'every shell command in a test or its helpers redirects to the null device of File::Spec';
is \@short_temporaries, [],
  'every temporary directory of a test or its helpers takes its physical path from PhysicalPath';
is \@split_globs,              [], 'every test and helper globs with File::Glob::bsd_glob';
is \@ungated_signal_callbacks, [], 'every test with a signal callback names its POSIX capability';
is \@symbolic_source_globs,    [], 'every module and test reads the glob of a source file from the stash of main';
Gate::checked( 'test files',   scalar @files,   at_least => 80 );
Gate::checked( 'test helpers', scalar @helpers, at_least => 70 );
Gate::checked( 'modules',      scalar @modules, at_least => 60 );

done_testing;
