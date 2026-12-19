package ProofRules;
use v5.36;
use utf8;
use Digest::SHA           ();
use Hash::Util::FieldHash ();
use List::Util            ();
use PPI;
use Scalar::Util ();
use Library;
use Test::Mutation::Source ();

# Each counterexample changes one source, so the others keep their parsed form across rule builds.
# The bound counts source characters because parsed forms grow with their source.
my $CACHED_CHARACTERS = 1_000_000;
my %parsed_document   = ( entries => {}, characters => 0, tick => 0 );
my %lexed_native      = ( entries => {}, characters => 0, tick => 0 );
Hash::Util::FieldHash::fieldhash my %subroutines_in;

sub _cached ( $cache, $source, $build ) {
    my $entry = $cache->{entries}{$source};
    if ( !$entry ) {
        $entry = $cache->{entries}{$source} = [ $build->() ];
        $cache->{characters} += length $source;
        while ( $cache->{characters} > $CACHED_CHARACTERS && keys $cache->{entries}->%* > 1 ) {
            my ($oldest) =
              sort { $cache->{entries}{$a}[1] <=> $cache->{entries}{$b}[1] }
              grep { $_ ne $source } keys $cache->{entries}->%*;
            delete $cache->{entries}{$oldest};
            $cache->{characters} -= length $oldest;
        }
    }
    $entry->[1] = ++$cache->{tick};
    return $entry->[0];
}

# Rule builders only read documents, so equal sources share one parse.
sub _document ($source) {
    return _cached( \%parsed_document, $source, sub { PPI::Document->new( \$source ) } );
}

sub sources () {
    my %required = map { $_ => 1 }
      qw(Select Merge Runner Store Pool Pool/Posix Pool/Linux Pool/Windows Types Workspace/Processes Signals Shim Try Witness Witness/MarkerLease);
    my %source;
    for my $path ( Library::modules()->@* ) {
        my $name = $path =~ s{\Alib/(?:Test/Mutation/)?}{}r =~ s{[.]pm\z}{}r;
        my $text = Test::Mutation::Source::read_bytes($path);
        $source{$name} = $text if $required{$name} || $text =~ /\b(?:kill|waitpid|syscall)\b|Pool::(?:Posix|Linux)::/;
    }
    return \%source;
}

sub process_calls ($document) {
    return grep {
        ( $_->isa('PPI::Token::Word') || $_->isa('PPI::Token::Symbol') )
          && $_->content =~ /\A&?(?:(?:CORE(?:::GLOBAL)?|POSIX)::)?(?:kill|waitpid|syscall)\z/
    } $document->tokens;
}

sub terminal_exit_calls ($subroutine) {
    return
      grep { $_->isa('PPI::Token::Word') && $_->content =~ /\A(?:(?:CORE(?:::GLOBAL)?|POSIX)::)?_?exit\z/ }
      $subroutine->tokens;
}

sub compact ($node) {
    return join q{}, map { $_->content } grep { $_->significant } $node->tokens;
}

sub _replace_once_in_range ( $source, $start, $end, $scope, $before, $after ) {
    my $body  = substr $source, $start, $end - $start;
    my $count = count_fragment( $body, $before );
    die "expected exactly one source change in $scope" unless $count == 1;
    my $at = index $body, $before;
    substr $source, $start + $at, length($before), $after;
    return $source;
}

sub replace_in_perl_subroutine ( $source, $name, $before, $after ) {
    my $document = _document($source) || die 'cannot parse scoped Perl source';
    my @matches  = grep { ( $_->name || q{} ) eq $name } @{ $document->find('PPI::Statement::Sub') || [] };
    die "expected exactly one Perl subroutine named $name" unless @matches == 1;
    my $content = $matches[0]->content;
    my $start   = index $source, $content;
    die "cannot locate Perl subroutine $name in its source"
      if $start < 0 || index( $source, $content, $start + 1 ) >= 0;
    return _replace_once_in_range( $source, $start, $start + length($content), $name, $before, $after );
}

# The lexer passes its source by reference, so each token costs its own length instead of the remaining source.
sub _native_literal_at ( $source, $at ) {
    my $length = length $$source;
    my ( $literal_prefix, $quote );
    for my $prefix ( qw(u8 u U L), q{} ) {
        next if $at + length($prefix) >= $length;
        my $candidate = substr $$source, $at, length($prefix);
        my $suffix    = substr $$source, $at + length($prefix), 1;
        if ( $candidate eq $prefix && ( $suffix eq q{"} || $suffix eq q{'} ) ) {
            ( $literal_prefix, $quote ) = ( $prefix, $suffix );
            last;
        }
    }
    return unless defined $quote;

    my $end = $at + length($literal_prefix) + 1;
    while ( $end < $length ) {
        my $current = substr $$source, $end, 1;
        die 'unterminated native literal' if $current eq "\n" || $current eq "\r";
        if ( $current eq '\\' ) {
            $end += 2;
            next;
        }
        ++$end;
        last if $current eq $quote;
    }
    die 'unterminated native literal' if $end > $length || substr( $$source, $end - 1, 1 ) ne $quote;
    return ( substr( $$source, $at, $end - $at ), $end );
}

my %NATIVE_DIGRAPH     = ( '%:%:' => '##', '<:' => '[', ':>' => ']', '<%' => '{', '%>' => '}', '%:' => '#' );
my @NATIVE_PUNCTUATORS = (
    '%:%:', '>>=', '<<=', '...', '->', '++', '--', '<<', '>>', '<=', '>=', '==', '!=', '&&',
    '||',   '*=',  '/=',  '%=',  '+=', '-=', '&=', '^=', '|=', '##', '<:', ':>', '<%', '%>',
    '%:',   '[',   ']',   '(',   ')',  '{',  '}',  '.',  '&',  '*',  '+',  '-',  '~',  '!',
    '/',    '%',   '<',   '>',   '^',  '|',  '?',  ':',  ';',  '=',  ',',  '#'
);

sub _native_token_at ( $source, $at ) {
    pos($$source) = $at;
    if ( $$source =~ /\G([A-Za-z_][A-Za-z_0-9]*)/gc ) {
        return ( $1, 'identifier', length($1) );
    }
    if ( $$source =~ /\G((?:\.\d|\d)(?:(?:[eEpP][+-])|[A-Za-z_0-9.])*)/gc ) {
        return ( $1, 'number', length($1) );
    }
    for my $punctuator (@NATIVE_PUNCTUATORS) {
        my $token = defined $NATIVE_DIGRAPH{$punctuator} ? $NATIVE_DIGRAPH{$punctuator} : $punctuator;
        return ( $token, 'punctuator', length($punctuator) )
          if substr( $$source, $at, length($punctuator) ) eq $punctuator;
    }
    return;
}

# Callers only read the lexed form, so equal sources share one lexing.
sub _native_lex ($source) {
    return _cached( \%lexed_native, $source, sub { _lex_native($source) } );
}

sub _lex_native ($source) {
    die 'unsupported native line splicing' if $source =~ /\\(?:\r\n|\n|\r)/;
    die 'unsupported native trigraph'      if $source =~ /\?\?[=\/'()!<>-]/;

    my $mask = q{};
    my @tokens;
    my $length = length $source;
    for ( my $at = 0 ; $at < $length ; ) {
        my $character = substr $source, $at, 1;
        my $pair      = substr $source, $at, 2;
        if ( $pair eq '/*' ) {
            my $end = index $source, '*/', $at + 2;
            die 'unterminated native block comment' if $end < 0;
            my $comment = substr $source, $at, $end + 2 - $at;
            $mask .= $comment =~ s/[^\r\n]/ /gr;
            $at = $end + 2;
            next;
        }
        if ( $pair eq '//' ) {
            my $end = index $source, "\n", $at + 2;
            $end = $length if $end < 0;
            my $comment = substr $source, $at, $end - $at;
            $mask .= q{ } x length($comment);
            $at = $end;
            next;
        }
        if ( $character =~ /\s/ ) {
            $mask .= $character;
            ++$at;
            next;
        }

        my ( $literal, $literal_end ) = _native_literal_at( \$source, $at );
        if ( defined $literal ) {
            $mask .= $literal =~ s/[^\r\n]/ /gr;
            push @tokens, { text => $literal, start => $at, end => $literal_end, kind => 'literal' };
            $at = $literal_end;
            next;
        }

        my ( $token, $kind, $consumed ) = _native_token_at( \$source, $at );
        die "unsupported native token at offset $at" unless defined $token;
        my $start = $at;
        $at += $consumed;
        $mask .= substr $source, $start, $consumed;
        push @tokens, { text => $token, start => $start, end => $at, kind => $kind };
    }
    return { mask => $mask, tokens => \@tokens };
}

sub native_token_sequence ($source) {
    return join q{ }, map { $_->{text} } @{ _native_lex($source)->{tokens} };
}

sub _native_token_match_starts ( $source_tokens, $needle_tokens ) {
    return if !@$needle_tokens || @$needle_tokens > @$source_tokens;
    my @start;
  START:
    for my $at ( 0 .. @$source_tokens - @$needle_tokens ) {
        for my $offset ( 0 .. $#$needle_tokens ) {
            next START if $source_tokens->[ $at + $offset ]{text} ne $needle_tokens->[$offset]{text};
        }
        push @start, $at;
    }
    return @start;
}

sub _native_token_ranges ( $source, $fragment ) {
    my $source_tokens = _native_lex($source)->{tokens};
    my $needle_tokens = _native_lex($fragment)->{tokens};
    my @start         = _native_token_match_starts( $source_tokens, $needle_tokens );
    my @range;
    for my $start (@start) {
        my $last = $start + $#$needle_tokens;
        push @range, [ $source_tokens->[$start]{start}, $source_tokens->[$last]{end}, $start, $last ];
    }
    return @range;
}

sub _native_token_count ( $source, $fragment ) {
    return scalar _native_token_ranges( $source, $fragment );
}

sub _native_token_contains ( $source, $fragment ) {
    return _native_token_count( $source, $fragment ) > 0;
}

sub _native_token_in_order ( $source, @fragments ) {
    my $source_tokens = _native_lex($source)->{tokens};
    my $after         = 0;
    for my $fragment (@fragments) {
        my $needle = _native_lex($fragment)->{tokens};
        my ($at) = grep { $_ >= $after } _native_token_match_starts( $source_tokens, $needle );
        return 0 unless defined $at;
        $after = $at + @$needle;
    }
    return 1;
}

sub _native_tokens_equal ( $left, $right ) {
    return native_token_sequence($left) eq native_token_sequence($right);
}

sub _native_fragment_has_direct_path ( $source, $fragment, $expected_depth, $from = 0 ) {
    my $lex = _native_lex($source);
    my ($range) = grep { $_->[0] >= $from } _native_token_ranges( $source, $fragment );
    return 0 unless defined $range;
    my $depth = 0;
    if ( $range->[2] ) {
        for my $index ( 0 .. $range->[2] - 1 ) {
            my $token = $lex->{tokens}[$index]{text};
            ++$depth if $token eq '{';
            --$depth if $token eq '}';
            return 0 if $depth < 0;
        }
    }
    return 0 unless $depth == $expected_depth;
    return 1 if $range->[2] == 0;
    return $lex->{tokens}[ $range->[2] - 1 ]{text} =~ /\A[;{}]\z/ ? 1 : 0;
}

sub _native_direct_control_range ( $source, $header, $expected_depth ) {
    my $lex   = _native_lex($source);
    my @range = _native_token_ranges( $source, $header );
    return unless @range == 1;
    return unless _native_fragment_has_direct_path( $source, $header, $expected_depth );
    my $at         = $range[0][0];
    my $open_index = $range[0][3];
    return unless $lex->{tokens}[$open_index]{text} eq '{';
    my $depth       = 1;
    my $close_index = $open_index + 1;

    for ( ; $close_index < @{ $lex->{tokens} } && $depth ; ++$close_index ) {
        my $token = $lex->{tokens}[$close_index]{text};
        ++$depth if $token eq '{';
        --$depth if $token eq '}';
    }
    return if $depth;
    --$close_index;
    my $open  = $lex->{tokens}[$open_index];
    my $close = $lex->{tokens}[$close_index];
    return ( $at, $close->{end}, substr $source, $open->{end}, $close->{start} - $open->{end} );
}

sub _native_direct_control_body ( $source, $header, $expected_depth ) {
    my @range = _native_direct_control_range( $source, $header, $expected_depth );
    return $range[2];
}

sub _native_top_level_skeleton ( $source, @controls ) {
    my %marker;
    for my $control (@controls) {
        return unless ref $control eq 'ARRAY' && @$control == 2;
        my $value = $control->[1];
        return unless defined $value && length $value;
        return if $marker{$value}++ || index( $source, $value ) >= 0;
    }

    my @ranges;
    for my $control (@controls) {
        my ( $start, $end ) = _native_direct_control_range( $source, $control->[0], 0 );
        return unless defined $start;
        push @ranges, [ $start, $end, $control->[1] ];
    }
    @ranges = sort { $a->[0] <=> $b->[0] } @ranges;
    for my $index ( 1 .. $#ranges ) {
        return if $ranges[$index][0] < $ranges[ $index - 1 ][1];
    }
    my $tokens = _native_lex($source)->{tokens};
    my @skeleton;
    my $range_index = 0;
    for ( my $token_index = 0 ; $token_index < @$tokens ; ) {
        my $range = $ranges[$range_index];
        if ( defined $range && $tokens->[$token_index]{start} == $range->[0] ) {
            push @skeleton, $range->[2];
            ++$token_index while $token_index < @$tokens && $tokens->[$token_index]{start} < $range->[1];
            ++$range_index;
            next;
        }
        push @skeleton, $tokens->[$token_index]{text};
        ++$token_index;
    }
    return join q{ }, @skeleton;
}

sub _native_preprocessor_path_is_resolved ($source) {
    return scalar _native_preprocessor_directives($source) == 0;
}

sub _native_preprocessor_directives ($source) {
    my $lex    = _native_lex($source);
    my $mask   = $lex->{mask};
    my $tokens = $lex->{tokens};
    my @directive;
    for my $index ( 0 .. $#$tokens ) {
        next unless $tokens->[$index]{text} eq '#';
        my $hash     = $tokens->[$index]{start};
        my $line     = rindex $mask, "\n", $hash - 1;
        my $carriage = rindex $mask, "\r", $hash - 1;
        $line = $carriage if $carriage > $line;
        ++$line;
        next unless substr( $mask, $line, $hash - $line ) =~ /\A[ \t\v\f]*\z/;
        next if $index && $tokens->[ $index - 1 ]{end} > $line;
        my $end = index $mask, "\n", $hash;
        my $cr  = index $mask, "\r", $hash;
        $end = $cr           if $cr >= 0 && ( $end < 0 || $cr < $end );
        $end = length($mask) if $end < 0;
        my @token =
          map { $_->{text} }
          grep { $_->{start} >= $hash && $_->{start} < $end } @$tokens;
        push @directive, \@token;
    }
    return @directive;
}

sub _native_preprocessor_sequence ($source) {
    return join "\n", map { join q{ }, @$_ } _native_preprocessor_directives($source);
}

sub windows_source_owned_translation_unit_is_bound ( $job, $xs ) {
    my $expected_job = <<'NATIVE';
#ifndef TM_STOP_TIMEOUT_MILLISECONDS
#define TM_STOP_TIMEOUT_MILLISECONDS 5000
#endif
#ifndef TM_DEFERRED_RETRY_LIMIT
#define TM_DEFERRED_RETRY_LIMIT 32
#endif
NATIVE
    my $expected_xs = <<'NATIVE';
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <limits.h>
#include <wchar.h>
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"
#ifndef PROC_THREAD_ATTRIBUTE_JOB_LIST
#define PROC_THREAD_ATTRIBUTE_JOB_LIST ProcThreadAttributeValue(13, FALSE, TRUE, FALSE)
#endif
#ifndef FILE_RENAME_FLAG_IGNORE_READONLY_ATTRIBUTE
#define FILE_RENAME_FLAG_IGNORE_READONLY_ATTRIBUTE 0x00000040
#define FileRenameInfoEx ((FILE_INFO_BY_HANDLE_CLASS)22)
#endif
#include "native/job.h"
#define TM_FILE_SNAPSHOT_SIZE 60
#define TM_PORT "Test::Mutation::Pool::Windows::Port"
#define TM_PROCESS "Test::Mutation::Pool::Windows::Process"
NATIVE
    my $job_sequence = eval { _native_preprocessor_sequence($job) };
    return 0 unless defined $job_sequence;
    my $xs_sequence = eval { _native_preprocessor_sequence($xs) };
    return 0 unless defined $xs_sequence;
    return $job_sequence eq _native_preprocessor_sequence($expected_job)
      && $xs_sequence eq _native_preprocessor_sequence($expected_xs);
}

sub _native_macro_declarations_match ( $source, @expected ) {
    my %expected = map { $_ => 1 } @expected;
    my %seen;
    for my $token ( _native_preprocessor_directives($source) ) {
        next if @$token < 3;
        next if $token->[0] ne '#';
        next if $token->[1] ne 'define' && $token->[1] ne 'undef';
        my ( $directive, $name ) = @$token[ 1, 2 ];
        return 0 if $directive ne 'define' || !$expected{$name} || ++$seen{$name} > 1;
    }
    return @expected == keys %seen && !grep { !$seen{$_} } @expected;
}

sub _native_integer_has_outer_parentheses ($constant) {
    return 0 if @$constant < 3 || $constant->[0] ne '(' || $constant->[-1] ne ')';
    my $depth = 0;
    for my $index ( 0 .. $#$constant ) {
        ++$depth if $constant->[$index] eq '(';
        --$depth if $constant->[$index] eq ')';
        return 0 if $depth < 0 || ( $depth == 0 && $index < $#$constant );
    }
    return $depth == 0;
}

sub _native_integer_constant_value (@constant) {
    while ( _native_integer_has_outer_parentheses( \@constant ) ) {
        @constant = @constant[ 1 .. $#constant - 1 ];
    }
    return if @constant != 1;
    my $literal = $constant[0];
    $literal =~ s/(?:[uU](?:ll|LL|l|L)?|(?:ll|LL|l|L)[uU]?)\z//;
    return hex($literal) if $literal =~ /\A0[xX][0-9A-Fa-f]+\z/;
    return oct($literal) if $literal =~ /\A0[0-7]*\z/;
    return 0 + $literal  if $literal =~ /\A[1-9][0-9]*\z/;
    return;
}

sub _native_macro_integer_value ( $source, $expected ) {
    my @value;
    for my $token ( _native_preprocessor_directives($source) ) {
        next if @$token < 4;
        next if $token->[0] ne '#';
        next if $token->[1] ne 'define';
        next if $token->[2] ne $expected;
        my $value = _native_integer_constant_value( @$token[ 3 .. $#$token ] );
        push @value, $value if defined $value;
    }
    return if @value != 1;
    return $value[0];
}

sub _native_function_range_if_unique ( $source, $signature ) {
    my $lex    = _native_lex($source);
    my $needle = _native_lex($signature)->{tokens};
    my @match  = _native_token_match_starts( $lex->{tokens}, $needle );
    return unless @match == 1;
    my $last       = $match[0] + $#$needle;
    my $open_index = $last + 1;
    return if $open_index >= @{ $lex->{tokens} } || $lex->{tokens}[$open_index]{text} ne '{';
    my $depth       = 1;
    my $close_index = $open_index + 1;

    for ( ; $close_index < @{ $lex->{tokens} } && $depth ; ++$close_index ) {
        my $token = $lex->{tokens}[$close_index]{text};
        ++$depth if $token eq '{';
        --$depth if $token eq '}';
    }
    return if $depth;
    --$close_index;
    return ( $lex->{tokens}[$open_index]{end}, $lex->{tokens}[$close_index]{start} );
}

sub _native_function_range ( $source, $signature ) {
    my @range = _native_function_range_if_unique( $source, $signature );
    die "expected exactly one complete native function named $signature" unless @range == 2;
    return @range;
}

sub _native_function_body ( $source, $signature ) {
    my ( $start, $end ) = _native_function_range( $source, $signature );
    return substr $source, $start, $end - $start;
}

sub _native_function_matches ( $source, $signature, $expected ) {
    my $source_tokens    = _native_lex($source)->{tokens};
    my $signature_tokens = _native_lex($signature)->{tokens};
    my $expected_tokens  = _native_lex($expected)->{tokens};
    my @source_match     = _native_token_match_starts( $source_tokens,   $signature_tokens );
    my @expected_match   = _native_token_match_starts( $expected_tokens, $signature_tokens );
    my @range            = _native_function_range_if_unique( $source, $signature );
    return 0 unless @source_match == 1 && @expected_match == 1 && @range == 2;

    my $start = $source_match[0] - $expected_match[0];
    return 0 if $start < 0 || $start + @$expected_tokens > @$source_tokens;
    my $depth = 0;
    if ($start) {
        for my $index ( 0 .. $start - 1 ) {
            my $token = $source_tokens->[$index]{text};
            ++$depth if $token eq '{';
            --$depth if $token eq '}';
            return 0 if $depth < 0;
        }
    }
    return 0 if $depth || ( $start && $source_tokens->[ $start - 1 ]{text} !~ /\A[;}]\z/ );
    for my $offset ( 0 .. $#$expected_tokens ) {
        return 0 if $source_tokens->[ $start + $offset ]{text} ne $expected_tokens->[$offset]{text};
    }
    my $last = $source_tokens->[ $start + $#$expected_tokens ];
    return $last->{text} eq '}' && $last->{start} == $range[1];
}

sub replace_in_native_function ( $source, $signature, $before, $after ) {
    my ( $start, $end ) = _native_function_range( $source, $signature );
    return _replace_once_in_range( $source, $start, $end, $signature, $before, $after );
}

sub build_forged_windows_owner_skeleton ($source) {
    my $signature = "static DWORD\ntm_retry_releases(void)";
    my $support   = <<'NATIVE';
static VOID
__TM_OWNER_DETACH__ReleaseSRWLockExclusive(PSRWLOCK lock)
{
    ReleaseSRWLockExclusive(lock);
}

static DWORD __TM_PROCESS_RETRY____TM_RETRY_SPLICE__returnerror;

NATIVE
    my $with_support =
      _replace_once_in_range( $source, 0, length($source), 'tm_retry_releases(void)', $signature,
        $support . $signature );
    return replace_in_native_function( $with_support, 'tm_retry_releases(void)', '    return error;',
            "    return error;\n"
          . "    __TM_OWNER_DETACH__ReleaseSRWLockExclusive(&tm_cleanup_lock);\n"
          . "    process = batch;\n"
          . "    __TM_PROCESS_RETRY____TM_RETRY_SPLICE__returnerror;" );
}

sub build_merged_windows_retry_else ($source) {
    my $with_global = _replace_once_in_range(
        $source, 0, length($source), 'tm_retry_releases(void)',
        'static tm_process *tm_cleanup_pending_tail;',
        "static tm_process *tm_cleanup_pending_tail;\nstatic tm_process *elseretry;"
    );
    return replace_in_native_function(
        $with_global, 'tm_retry_releases(void)',
        "            else\n                retry = process;",
        '            elseretry = process;'
    );
}

sub _line_match_offsets ( $source, $line ) {
    my @offset;
    while ( $source =~ /^\Q$line\E[\t ]*$/gm ) {
        push @offset, $-[0];
    }
    return @offset;
}

sub _windows_xs_translation_source ( $xs, $report ) {
    my $include = 'INCLUDE: report.xsi';
    my @start   = _line_match_offsets( $xs, $include );
    return unless @start == 1;

    my $end = $start[0] + length $include;
    ++$end while $end < length($xs) && substr( $xs, $end, 1 ) =~ /[\t ]/;
    if ( substr( $xs, $end, 2 ) eq "\r\n" ) {
        $end += 2;
    }
    elsif ( substr( $xs, $end, 1 ) eq "\n" ) {
        ++$end;
    }
    elsif ( $end != length $xs ) {
        return;
    }
    return substr( $xs, 0, $start[0] ) . $report . substr( $xs, $end );
}

sub _xs_scope_range_if_unique ( $source, $scope ) {
    my $mask = eval { _native_lex($source)->{mask} };
    return unless defined $mask;
    my @start = _line_match_offsets( $mask, $scope );
    return unless @start == 1;
    my $end = length $source;
    pos $mask = $start[0] + length($scope);
    if ( $scope =~ /\AMODULE\s*=/ ) {
        $end = $-[0] if $mask =~ /^MODULE\s*=/gm;
    }
    elsif ( $mask =~ /^([A-Za-z_]\w*\([^\r\n]*\)|MODULE\s*=|INCLUDE:)/gm ) {
        $end = $-[0];
        if ( $1 !~ /\A(?:MODULE\s*=|INCLUDE:)/ ) {
            my $declaration_start = rindex $mask, "\n", $end - 2;
            return if $declaration_start < 0;
            $end = $declaration_start + 1;
        }
    }
    return ( $start[0], $end );
}

sub _xs_scope_range ( $source, $scope ) {
    my @range = _xs_scope_range_if_unique( $source, $scope );
    die "expected exactly one XS scope named $scope" unless @range == 2;
    return @range;
}

sub _xs_scope_matches ( $source, $scope, $expected ) {
    my @range = _xs_scope_range_if_unique( $source, $scope );
    return 0 unless @range == 2;
    if ( $scope !~ /\AMODULE\s*=/ ) {
        my $declaration_start = rindex $source, "\n", $range[0] - 2;
        return 0 if $declaration_start < 0;
        $range[0] = $declaration_start + 1;
    }
    return _native_tokens_equal( substr( $source, $range[0], $range[1] - $range[0] ), $expected );
}

sub replace_in_xs_scope ( $source, $scope, $before, $after ) {
    my ( $start, $end ) = _xs_scope_range( $source, $scope );
    return _replace_once_in_range( $source, $start, $end, $scope, $before, $after );
}

sub _xs_scope_source_if_unique ( $source, $scope ) {
    my @range = _xs_scope_range_if_unique( $source, $scope );
    return unless @range == 2;
    return substr $source, $range[0], $range[1] - $range[0];
}

sub _has_package_block ($package) {
    my $last = $package->schild(-1);
    return $last && $last->isa('PPI::Structure::Block') ? 1 : 0;
}

# The package that Perl compiles an element in.
# A `package` statement holds to the end of its block, and a `package` block holds for its own statements.
sub _package_of ($element) {
    while ($element) {
        return $element->namespace if $element->isa('PPI::Statement::Package');
        my $before = $element;
        while ( $before = $before->sprevious_sibling ) {
            return $before->namespace if $before->isa('PPI::Statement::Package') && !_has_package_block($before);
        }
        $element = $element->parent;
    }
    return 'main';
}

# Perl gives a bare name the package around it and reads both separators of a package in a written name.
sub _qualified ( $element, $written ) {
    my $name = $written =~ s/'/::/gr;
    return $name =~ /::/ ? $name : _package_of($element) . "::$name";
}

# A lexical subroutine hides the subroutine of its package from the calls after it, so it counts under the same name.
sub _declared_in ($document) {
    my ( %declared, %globbed );
    for my $declaration ( grep { $_->block } @{ $document->find('PPI::Statement::Sub') || [] } ) {
        push $declared{ _qualified( $declaration, $declaration->name || q{} ) }->@*, $declaration;
    }
    for my $symbol ( grep { $_->raw_type eq q{*} } @{ $document->find('PPI::Token::Symbol') || [] } ) {
        $globbed{ _qualified( $symbol, substr $symbol->content, 1 ) } = 1;
    }
    my $first = $document->find_first('PPI::Statement::Package');
    return { package => $first ? $first->namespace : 'main', declared => \%declared, globbed => \%globbed };
}

# Perl runs the last declaration of a name, however each one spells it, and a glob can give the name another subroutine.
# A rule reads a subroutine that the package of its module declares once and names in no glob.
# A declaration without a block declares no body, so it stays outside the count.
sub subroutine ( $document, $name ) {
    my $known = $subroutines_in{$document} ||= _declared_in($document);
    my $full  = $name =~ /::/ ? $name : "$known->{package}::$name";
    my @found = @{ $known->{declared}{$full} || [] };
    die "missing implementation of $name" unless @found;
    die "more than one implementation of $name" if @found > 1;
    die "a glob names $name"                    if $known->{globbed}{$full};
    return $found[0];
}

sub statements ( $document, $name, $first ) {
    my $sub = subroutine( $document, $name );
    return @{ $sub->find( sub { $_[1]->isa('PPI::Statement') && $_[1]->schild(0)->content eq $first } ) || [] };
}

sub body ( $document, $name ) {
    return compact( subroutine( $document, $name )->block );
}

sub _direct_compound ( $block, $header ) {
    my @matches =
      grep { $_->isa('PPI::Statement::Compound') && index( compact($_), $header . '{' ) == 0 } $block->schildren;
    return @matches == 1 ? $matches[0] : undef;
}

sub _compound_block ($compound) {
    return unless $compound;
    my @blocks = grep { $_->isa('PPI::Structure::Block') } $compound->schildren;
    return @blocks == 1 ? $blocks[0] : undef;
}

sub _retry_loop_has_must_backedge ( $loop, $expected, $allowed_transfers ) {
    my $block = _compound_block($loop);
    return 0 unless $block;
    my @statements = map { compact($_) } $block->schildren;
    return 0 unless join( "\n", @statements ) eq join( "\n", @$expected );
    my @transfers = map { compact( $_->statement ) }
      grep {
             $_->isa('PPI::Token::Word')
          && $_->content =~ /\A(?:last|next|redo|return|goto|die|Carp::croak|POSIX::_?exit|CORE::_?exit)\z/
      } $loop->tokens;
    return join( "\n", @transfers ) eq join( "\n", @$allowed_transfers );
}

sub in_order ( $body, @fragments ) {
    my $at = 0;
    for my $fragment (@fragments) {
        my $found = index $body, $fragment, $at;
        return 0 if $found < 0;
        $at = $found + length $fragment;
    }
    return 1;
}

sub uses_match ( $sub, $symbol, $through, @expected ) {
    my @uses;
    for my $statement ( $sub->block->schildren ) {
        for my $token ( $statement->tokens ) {
            next
              unless ( $token->isa('PPI::Token::Symbol') && $token->symbol eq $symbol )
              || ( $token->isa('PPI::Token::ArrayIndex') && $token->content =~ s/\A\$\#/@/r eq $symbol );
            push @uses, compact( $token->statement );
        }
        last if defined $through && compact($statement) eq $through;
    }
    return join( "\n", @uses ) eq join( "\n", @expected );
}

sub check_shard_order ($document) {
    my $merge   = subroutine( $document, 'merge' );
    my $parts   = 'my@parts=_parts($reports);';
    my $results = 'my@results=map{$_->{result}}@parts;';
    my $entries = 'my@entries=grep{defined}mesh_longestmap{$_->entries}@results;';
    die 'unknown shard interleave' unless grep { compact($_) eq $entries } $merge->block->schildren;

    my $repeated = q!'merge-repeated-part',first=>$parts[$part-1]{name},name=>$name,part=>$part,parts=>$of!;
    die 'unknown shard order'
      unless uses_match(
        subroutine( $document, '_parts' ),
        '@parts', undef, '@parts,$whole', $repeated, "Test::Mutation::Error::raise($repeated)" . 'if$parts[$part-1];',
        '$parts[$part-1]=$report;', '!$parts[$_-1]', 'return@partsif!@missing;'
      )
      && uses_match( $merge, '@parts', $results, $parts, $results )
      && uses_match(
        $merge, '@results', $entries, $results,
        'my$count=$results[0]->inventory->{mutants};',
        'map{$_->entries->@*}@results',
        'my$held=scalar$results[$index]->entries->@*;', $entries
      )
      && uses_match( $merge, '@entries', undef, $entries, 'join"\n",map{$_->{mutant}->id}@entries', '\@entries' );
    return;
}

sub check_job_slots ( $document, $guard ) {
    my $execute   = subroutine( $document, '_execute_jobs' );
    my $publish   = subroutine( $document, '_publish_finished' );
    my $arguments = '$run,$cache,_finish($run,$job),$entries,\%unfinished';
    my $finish =
        'my$finish=sub($job){_release($run,$job);my$publish=_publish_finished('
      . $arguments
      . ');if($cache){push@checkpoints,$publish}else{$publish->(1)}return;};';
    my $follow = 'my$follow=_scheduled_result($run,$baseline,$schedule,$task,$result);'
      . 'if($follow){push$schedule->{ready}->@*,$follow}else{$finish->($task->{payload}{job})}return;';
    my $stored =
        '{my$id=$entry->{mutant}->id;returnsub($may_wait){return1ifdefined$entries->{$id};'
      . 'my$durable=!$cache||_save_observation($run,$cache,$entry,$may_wait);return0if!$durable;'
      . '$entries->{$id}=$entry;delete$unfinished->{$id};';
    die 'unknown unfinished job lifetime'
      unless uses_match(
        $execute, '%unfinished', undef, '%unfinished,@checkpoints', $arguments, $guard,
        '$unfinished{$job->{mutant}->id}=$job;',
        '$next_job,$entries,values%unfinished'
      )
      && uses_match( $execute, '$finish', undef, $finish, '$finish->($job)', '$finish->($task->{payload}{job})' )
      && in_order( compact( $execute->block ),
        'if($task){push$schedule->{ready}->@*,$task}else{$finish->($job)}', $follow )
      && uses_match( $publish, '$unfinished', undef, 'delete$unfinished->{$id};' )
      && index( compact( $publish->block ), $stored ) == 0;
    return;
}

sub check_supervisor_callers ($document) {
    my %callers = (
        _custodian                        => { start            => 1 },
        _abort_startup                    => { start            => 1 },
        _reap_supervisor                  => { _abort_startup   => 1, finish => 1 },
        _reap_supervisor_after_read_error => { finish           => 1 },
        _blocking_reap_supervisor         => { _reap_supervisor => 1 },
        _expire_supervisor                => { _reap_supervisor => 1, _reap_supervisor_after_read_error => 1 },
        _completed_supervisor_reap        => {
            _blocking_reap_supervisor         => 1,
            _expire_supervisor                => 1,
            _reap_supervisor                  => 1,
            _reap_supervisor_after_read_error => 1,
        },
        _guard_session                 => { _custodian              => 1 },
        _guard_session_protocol        => { _guard_session          => 1 },
        _guard_startup_frame           => { _guard_session_protocol => 1 },
        _guard_start_request           => { _guard_session_protocol => 1 },
        _guard_running                 => { _guard_session_protocol => 1 },
        _guard_driver_request          => { _guard_running          => 1 },
        _guard_unreported_session_exit => { _guard_running          => 1 },
        _guard_report_session_failure  => {
            _guard_start_request           => 1,
            _guard_unreported_session_exit => 1,
        },
        _guard_terminal_release      => { _guard_session_protocol => 1, _guard_running => 1 },
        _stop_after_session_io_error => { _guard_startup_frame => 1, _guard_running => 1, _guard_driver_request => 1 },
        _abandon_session             => { _guard_session_protocol => 1, _guard_running => 1 },
        _stop_session_supervisor     => {
            _abandon_session             => 1,
            _custodian_stop_after_error  => 1,
            _guard_session               => 1,
            _guard_start_request         => 1,
            _guard_startup_frame         => 1,
            _guard_driver_request        => 1,
            _guard_terminal_release      => 1,
            _stop_after_session_io_error => 1,
        },
        _reap_session_supervisor => {
            _guard_startup_frame           => 1,
            _guard_unreported_session_exit => 1,
            _stop_session_supervisor       => 1,
        },
        _serve                    => { _custodian          => 1 },
        _serve_with_custody       => { _serve              => 1 },
        _serve_without_custody    => { _serve              => 1 },
        _supervise                => { _serve_with_custody => 1, _serve_without_custody => 1 },
        _supervise_command        => { _supervise          => 1 },
        _start_command            => { _supervise_command  => 1 },
        _drive                    => { _supervise_command  => 1 },
        _drive_ready              => { _drive              => 1 },
        _wake_observation         => { _drive_ready        => 1 },
        _termination_request      => { _drive_ready        => 1 },
        _force                    => { _drive_ready        => 1, _supervise_command   => 1 },
        _observed                 => { _drive              => 1, _termination_request => 1 },
        _signal_portable          => { _force              => 1, _termination_request => 1, _wake_observation    => 1 },
        _signal_command           => { _force              => 1, _observed            => 1, _termination_request => 1 },
        _cleanup_adopted          => { _serve_with_custody       => 1 },
        _reap_adopted             => { _cleanup_adopted          => 1 },
        _descendant_presence      => { _reap_adopted             => 1 },
        _descendant_snapshot      => { _reap_adopted             => 1 },
        _reap_descendant_snapshot => { _reap_adopted             => 1 },
        _reap_descendant          => { _reap_descendant_snapshot => 1 },
        _signal_descendant        => { _reap_descendant          => 1 },
        _fcntl                    => { _nonblocking              => 1 },
        _nonblocking              => { _drive                    => 1, _supervise => 1 },
        _wait                     => {
            _blocking_reap_supervisor         => 1,
            _expire_supervisor                => 1,
            _force                            => 1,
            _guard_terminal_release           => 1,
            _observed                         => 1,
            _reap_descendant                  => 1,
            _reap_session_supervisor          => 1,
            _reap_supervisor                  => 1,
            _reap_supervisor_after_read_error => 1,
            _start_command                    => 1,
            _stop_session_supervisor          => 1,
            _wake_observation                 => 1,
        },
        'Test::Mutation::Pool::Linux::adopt'          => { _serve               => 1 },
        'Test::Mutation::Pool::Linux::exited'         => { _observed            => 1, _signal_command => 1 },
        'Test::Mutation::Pool::Linux::child_presence' => { _descendant_presence => 1 },
        'Test::Mutation::Pool::Linux::child_snapshot' => { _descendant_snapshot => 1 },
    );
    for my $word ( grep { $_->isa('PPI::Token::Word') } $document->tokens ) {
        my $name = $word->content =~ s/\ATest::Mutation::Pool::Posix:://r;
        next unless exists $callers{$name};
        my $previous = $word->sprevious_sibling;
        next if $previous && $previous->content eq 'sub';
        my $scope = $word->parent;
        $scope = $scope->parent while $scope && !( $scope->isa('PPI::Statement::Sub') && $scope->name );
        my $from = $scope ? $scope->name : 'module load';
        die "unknown supervisor call path from $from to $name" unless $callers{$name}{$from};
    }
    return;
}

sub supervisor_guards ($posix) {
    my $start     = body( $posix, 'start' );
    my $custodian = body( $posix, '_custodian' );
    my $serve     = body( $posix, '_serve' );
    my $portable  = body( $posix, '_signal_portable' );
    my $guard     = body( $posix, '_guard_session' );
    my $release   = body( $posix, '_guard_terminal_release' );
    my $stop      = body( $posix, '_stop_session_supervisor' );
    my $advance   = body( $posix, '_advance_lifecycle' );
    my $publish   = body( $posix, '_publish_terminal' );
    my @entry =
      grep { $_->isa('PPI::Token::Word') && $_->content eq '_custodian' } subroutine( $posix, 'start' )->block->tokens;
    die 'unknown supervisor channel'
      unless @entry == 1 && in_order(
        $start,
        'socketpairmy$host,my$worker,Socket::AF_UNIX(),Socket::SOCK_STREAM(),0',
        'my$pid=fork;',
        'if($pid){',
        '$pid=PosixChildPid->assert_return($pid);',
        'return{pid=>$pid,channel=>$host,guarded=>1};',
        'close$hostorPOSIX::_exit(127);',
        'formy$controller(@$controllers){',
        'close$controllerorPOSIX::_exit(127);',
        'return_custodian($worker,$command,$streams);'
      );
    my ($session_check) =
      $serve =~ /\A\{my\$session=POSIX::setsid\(\);return_reply\([^;]*\)unlessdefined\$session&&\$session(==|!=)\$\$;/;
    die 'unknown dedicated session' unless defined $session_check;
    my ( $group_check, $cleanup_check ) =
      $portable =~
      /\A\{my\$pid=PosixChildPid->assert_return\(\$child\);my\$member=getpgrp\(\$pid\)(==|!=)\$pid;return0unless\$member\|\|(\$signaleq'KILL'|0);my\$sent=kill\$signal,-\$pid;return\$member\?\$sent:0;\}\z/;
    die 'unknown supervisor group target' unless defined $group_check;

    die 'unknown custodian partition'
      unless in_order(
        $custodian,
        q!local$SIG{CHLD}='DEFAULT';!,
        'POSIX::sigprocmask(POSIX::SIG_BLOCK(),$child_signals,$previous)',
        'socketpairmy$guard,my$session,Socket::AF_UNIX(),Socket::SOCK_STREAM(),0',
        'my$child=fork;',
        'if(!$child){',
        'close$guardorPOSIX::_exit(127);',
        'close$driverorPOSIX::_exit(127);',
        'POSIX::sigprocmask(POSIX::SIG_UNBLOCK(),$child_signals)',
        '_serve($session,$command,$streams,undef,$lifecycle)',
        'my$pid=PosixChildPid->assert_return($child);',
        'close$session',
        '_partition_supervisor($streams)',
        'return_guard_session($driver,$guard,$pid,Test::Mutation::Clock->new);'
      );
    die 'unknown custodian cleanup'
      unless in_order(
        $guard,
        '_guard_session_protocol($driver,$session,$pid,$clock)',
        'return$attempt->{value}unlessexists$attempt->{error};',
        '_stop_session_supervisor($pid)',
        'return_raise_guard_session_error($attempt->{error},$cleanup);'
      )
      && in_order(
        $release,                             'my$events=IO::Select->new($driver);',
        '_wait($pid,POSIX::WNOHANG())',       'return$status==0?0:127if$released&&defined$status;',
        'nextunless$events->can_read(0.01);', 'my$request=_custodian_receive($driver,1);',
        q!if($requesteq'R'){!,                q@if(!length($request)||$requesteq'A'){@,
        '_stop_session_supervisor($pid)'
      )
      && in_order(
        $stop,
        'my$pid=PosixChildPid->assert_return($child);',
        '_wait($pid,POSIX::WNOHANG())',
        q@return{kind=>'reaped',status=>$status}if$waited==$pid;@,
        q@return{kind=>'failed',error=>$status}if$waited<0;@,
        q@return{kind=>'failed',error=>Errno::ECHILD()}if$waited;@,
        q!kill'KILL',$pid;!,
        'return_reap_session_supervisor($pid);'
      )
      && count_fragment( $guard, '_stop_session_supervisor($pid)' ) == 1;
    my $with_custody    = body( $posix, '_serve_with_custody' );
    my $without_custody = body( $posix, '_serve_without_custody' );
    die 'unknown terminal lifecycle'
      unless in_order(
        $advance,
        'Test::Mutation::Pool::Posix::Lifecycle::transition($state,{type=>$event,%fact})',
        'returnunless$transition->{kind}eq',
        '$transition->{action}eq$action;',
        '$lifecycle->{state}=$transition->{state};',
        'return1;'
      )
      && in_order(
        $publish,                   q@_advance_lifecycle($lifecycle,$event,'send-terminal')@,
        '_reply($channel,@$reply)', q@_advance_lifecycle($lifecycle,'reply-sent','exit')@
      )
      && in_order(
        $with_custody,
        '_supervise($channel,$command,$streams,1)',
        '_command_finished($lifecycle,$outcome)',
        '_cleanup_adopted(',
        q@$cleanup->{kind}eq'drained'@,
        '_publish_terminal($channel,$lifecycle,$event,$reply)'
      )
      && index( $with_custody, '{my$outcome;my$cleanup;my$completed=Test::Mutation::Try::with_cleanup(' ) == 0
      && in_order(
        $without_custody,
        '_supervise($channel,$command,$streams,0)',
        '_command_finished($lifecycle,$outcome)',
        q@_publish_terminal($channel,$lifecycle,'cleanup-unavailable',$outcome)@
      );
    return ( $session_check, $group_check, $cleanup_check );
}

sub session_protocol_rules ($posix) {
    my $serve      = body( $posix, '_serve' );
    my $before     = body( $posix, '_message_before' );
    my $start      = body( $posix, '_guard_start_request' );
    my $running    = body( $posix, '_guard_running' );
    my $request    = body( $posix, '_guard_driver_request' );
    my $unreported = body( $posix, '_guard_unreported_session_exit' );
    my $report     = body( $posix, '_guard_report_session_failure' );
    return (
        custodianOwnsStartDeadline => index( $serve, 'my$start=_receive($channel,1);' ) >= 0
          && index( $serve, '_message_before' ) < 0
          && in_order(
            $start,
            '_message_before($driver,$clock,$STARTUP_SECONDS,1,\&_custodian_receive)',
            q@if(defined$request&&$requesteq'S'){@,
            q@return{kind=>'started'}if_send($session,'S');@
          ),
        expiredStartChecksQueue => in_order(
            $before,                'my$remaining=$until-$clock->now;',
            'if($remaining<=0){',   '$ready=[$select->can_read(0)];',
            'returnunless@$ready;', 'my$part=$receive->($channel,$size-length$message);'
          )
          && count_fragment( $before, '$select->can_read(0)' ) == 1,
        sessionEofHasTypedFailure => in_order(
            $running,
            '_stop_after_session_io_error($driver,$pid,2,$read->{error})',
            '_guard_unreported_session_exit($driver,$pid)'
          )
          && $unreported eq
          '{my$reaped=_reap_session_supervisor($pid);return_guard_report_session_failure($driver,$reaped);}',
        closedStopDrainsReply => in_order(
            $request,
            q@if($requesteq'T'||$requesteq'K'){@,
            'returnif_send($session,$request);my$error=0+$!;',
            'returnif$error==Errno::EPIPE()||$error==Errno::ECONNRESET();'
          )
          && in_order(
            $running,
            'my$status=_guard_driver_request($driver,$session,$pid);',
            'return$statusifdefined$status;',
            'my$read=_read($session,$REPLY_SIZE-length$frame);',
            '$frame.=$read->{message};',
            'if(length($frame)>=$REPLY_SIZE){return_abandon_session($pid)unless_send($driver,$frame);',
            'return_guard_terminal_release($driver,$pid);'
          ),
        sessionFailurePublishPrecedesExit =>
          in_order( $report, '_reply($driver,2,0,Errno::EIO())', 'return_guard_release($driver,0);' ),
        sessionFailureRejectsLostReap => count_fragment( $report, q@return127unless$reaped->{kind}eq'reaped';@ ) == 1,
        sessionFailureRejectsFailedReply =>
          count_fragment( $report, 'return127unless_reply($driver,2,0,Errno::EIO());' ) == 1,
        failedStartHasTypedFailure => in_order(
            $start,
            q@return{kind=>'started'}if_send($session,'S');@,
            'my$stopped=_stop_session_supervisor($pid);',
            q@return{kind=>'done',status=>_guard_report_session_failure($driver,$stopped)};@
        ),
    );
}

sub check_command_signal_setup ( $posix, $supervise, $command_child ) {
    my @masks = grep { $_->isa('PPI::Token::Word') && $_->content eq 'POSIX::sigprocmask' } $posix->tokens;
    die 'unknown command signal mask'
      unless @masks == 4
      && in_order(
        $supervise,
        'pipemy$wake,my$woken',
        'pipemy$start,my$release',
        '_nonblocking($woken)',
        'POSIX::sigprocmask(POSIX::SIG_BLOCK(),POSIX::SigSet->new(POSIX::SIGTERM()),$previous)',
        'POSIX::sigaction(POSIX::SIGCHLD(),_child_action($woken),$previous_child)',
        'my$child=fork;',
        '_run_command_child($channel,$wake,$woken,$start,$release,$previous,$command)',
        '_supervise_command($child,$channel,$wake,$start,$release,$streams,$linux)',
        'delete$SIG{CHLD};',
        'POSIX::sigaction(POSIX::SIGCHLD(),$previous_child)'
      )
      && in_order(
        $command_child,                '_receive($start,1)', 'defined$permission&&$permissioneq',
        q@local$SIG{TERM}='DEFAULT';@, 'POSIX::sigprocmask(POSIX::SIG_SETMASK(),$previous)',
        '$command->();',               'POSIX::_exit(127);'
      )
      && body( $posix, '_child_action' ) eq
      '{my$action=POSIX::SigAction->new(_child_notifier($woken),POSIX::SigSet->new,POSIX::SA_NOCLDSTOP());'
      . '$action->safe(1);return$action;}';
    return;
}

sub check_command_startup ( $supervise_command, $start_command, $establish_group ) {
    die 'unknown direct command custody'
      unless in_order(
        $supervise_command,
        'my$pid=PosixChildPid->assert_return($child);',
        '_start_command($pid,$start,$release,$streams)',
        '_drive($channel,$wake,$pid,$linux)',
        'if(exists$attempt->{error}){',
        '_force($pid,$linux)'
      )
      && in_order(
        $start_command,                    '_establish_command_group($pid)',
        '_partition_supervisor($streams)', '_send($release',
        'close$release',                   q@kill'KILL',-$pidif$grouped;@,
        q@kill'KILL',$pid;@,               '_wait($pid,0)',
        '$waited!=$pid'
      )
      && $establish_group eq
      '{my$changed=setpgrp($pid,$pid);my$error=0+$!;my$group=getpgrp($pid);return1if$group==$pid;'
      . '$!=$changed?Errno::EPERM():$error||Errno::EPERM();return0;}';
    return;
}

sub check_command_runtime ( $posix, $drive, $drive_ready, $terminate, $force, $wait ) {
    die 'unknown direct command runtime custody'
      unless in_order(
        $drive,
        'formy$handle($channel,$wake){',
        'my$events=IO::Select->new($wake,$channel);',
        'my($waited,$status)=$linux?_observed($pid):(0,0);',
        '$events->can_read', '_drive_ready($ready,$channel,$wake,$pid,$linux)'
      )
      && in_order(
        $drive_ready,           '_wake_observation($wake,$pid,$linux)',
        '_receive($channel,1)', '_termination_request($pid,$linux)',
        '_force($pid,$linux)'
      )
      && in_order(
        $terminate, 'if($linux){', '_observed($pid)',
        q@_signal_command($pid,'TERM')@,
        q@_signal_portable($pid,'TERM')@
      )
      && in_order(
        $force,
        'my$pid=PosixChildPid->assert_return($child);',
        q@_signal_command($pid,'KILL')@,
        '_wait($pid,0)',
        q@_signal_portable($pid,'KILL')@,
        q@kill'KILL',$pidunless$requested;@,
        '_wait($pid,0)'
      )
      && body( $posix, '_wake_observation' ) eq
      q@{my$noticed=_receive($wake,64);return{terminal=>0,requested=>0}if$linux||!defined$noticed||!length$noticed;_signal_portable($pid,'KILL');my($waited,$status)=_wait($pid,POSIX::WNOHANG());return{terminal=>$waited?1:0,waited=>$waited,status=>$status,requested=>0};}@
      && body( $posix, '_observed' ) eq
      q@{returnunlessTest::Mutation::Pool::Linux::exited($pid);_signal_command($pid,'KILL');return_wait($pid,0);}@
      && $wait eq
      '{my$waited;do{$waited=waitpid($pid,$flags)}while$waited<0&&$!==Errno::EINTR();return($waited,$waited<0?0+$!:$?);}';
    return;
}

sub command_retry_safe ( $posix, $fcntl, $nonblock, $read, $receive, $drive, $drive_ready ) {
    return
         compact($posix) =~ /useFcntlqw\(F_GETFL F_SETFL O_NONBLOCK\);/
      && count_fragment( compact($posix), q@my%WOULD_BLOCK=map{$_=>1}(Errno::EAGAIN(),Errno::EWOULDBLOCK());@ ) == 1
      && $fcntl eq
      '{my$result;do{$result=fcntl$handle,$operation,$argument}while!defined$result&&$!==Errno::EINTR();return$result;}'
      && $nonblock eq
      '{my$flags=_fcntl($handle,F_GETFL,0);return0unlessdefined$flags;returndefined_fcntl($handle,F_SETFL,$flags|O_NONBLOCK);}'
      && $read eq
      q@{my($count,$message);do{$count=sysread$channel,$message,$size}while!defined$count&&$!==Errno::EINTR();if(!defined$count){my$error=int$!;return{kind=>'retry'}ifexists$WOULD_BLOCK{$error};return{kind=>'error',error=>$error};}return{kind=>'eof'}unless$count;return{kind=>'data',message=>$message};}@
      && in_order(
        $receive,
        q@returnif$read->{kind}eq'retry';@,
        q@returnq{}if$read->{kind}eq'eof';@,
        q@if($read->{kind}eq'error'){@,
        q@return$read->{message};@
      )
      && in_order( $drive, 'formy$handle($channel,$wake){', '_nonblocking($handle)', 'my$events=IO::Select->new' )
      && in_order(
        $drive_ready,
        'my$request=_receive($channel,1);',
        'return{terminal=>0,requested=>0}unlessdefined$request;'
      );
}

sub command_observation_bounded ( $posix, $drive ) {
    my @observation_intervals = compact($posix) =~ /my\$CHILD_OBSERVATION_INTERVAL=([0-9]+);/g;
    return
         @observation_intervals == 1
      && $observation_intervals[0] > 0
      && count_fragment( $drive, '$events->can_read' ) == 1
      && count_fragment( $drive, '$events->can_read($CHILD_OBSERVATION_INTERVAL)' ) == 1
      && in_order(
        $drive,
        'my($waited,$status)=$linux?_observed($pid):(0,0);',
        'return($waited,$status,$requested)if$waited;',
        '$events->can_read($CHILD_OBSERVATION_INTERVAL)'
      );
}

sub check_command_custody ($posix) {
    my $supervise         = body( $posix, '_supervise' );
    my $command_child     = body( $posix, '_run_command_child' );
    my $supervise_command = body( $posix, '_supervise_command' );
    my $start_command     = body( $posix, '_start_command' );
    my $establish_group   = body( $posix, '_establish_command_group' );
    my $drive             = body( $posix, '_drive' );
    my $drive_ready       = body( $posix, '_drive_ready' );
    my $terminate         = body( $posix, '_termination_request' );
    my $force             = body( $posix, '_force' );
    my $fcntl             = body( $posix, '_fcntl' );
    my $read              = body( $posix, '_read' );
    my $receive           = body( $posix, '_receive_outcome' );
    my $nonblock          = body( $posix, '_nonblocking' );
    my $wait              = body( $posix, '_wait' );
    check_command_signal_setup( $posix, $supervise, $command_child );
    check_command_startup( $supervise_command, $start_command, $establish_group );
    check_command_runtime( $posix, $drive, $drive_ready, $terminate, $force, $wait );
    return ( command_retry_safe( $posix, $fcntl, $nonblock, $read, $receive, $drive, $drive_ready ),
        command_observation_bounded( $posix, $drive ) );
}

sub controller_targets ($posix) {
    my $request = body( $posix, 'request' );
    my $finish  = body( $posix, 'finish' );
    die 'unknown controller signal target'
      unless $request eq '{_send($supervisor->{channel},$request);return;}'
      && in_order(
        $finish,
        'my$pid=PosixChildPid->assert_return($supervisor->{pid});',
        '_terminal_frame($supervisor->{channel},$clock,$until)',
        q@_send($supervisor->{channel},exists$received->{error}?'A':'R')@,
        '$reap=exists$received->{error}?\&_reap_supervisor_after_read_error:\&_reap_supervisor;',
        '$reap->($pid,$supervisor->{channel},$clock,$until)',
        'die$reaped->{error}ifexists$reaped->{error};',
        'die$received->{error}ifexists$received->{error};'
      );
    my $read_error_reap = body( $posix, '_reap_supervisor_after_read_error' );
    die 'unknown failed-read supervisor reap'
      unless in_order(
        $read_error_reap,                                    'my$wait=IO::Select->new;',
        '_wait($pid,POSIX::WNOHANG())',                      'my$remaining=$until-$clock->now;',
        '_expire_supervisor({pid=>$pid,channel=>$channel})', 'my$pause=$remaining<$SUPERVISOR_REAP_RETRY_SECONDS',
        '$clock->wait_for($wait,$pause)'
      );
    my %expected = (
        _force                   => 'kill',
        _signal_command          => 'kill kill',
        _signal_descendant       => 'kill',
        _signal_portable         => 'kill',
        _start_command           => 'kill kill',
        _stop_session_supervisor => 'kill',
        _wait                    => 'waitpid',
    );
    my %actual;
    for my $call ( process_calls($posix) ) {
        my $scope = $call->parent;
        $scope = $scope->parent while $scope && !( $scope->isa('PPI::Statement::Sub') && $scope->name );
        die 'unverified supervisor process call at module load' unless $scope;
        my $operation = $call->content =~ s/\A&?(?:(?:CORE(?:::GLOBAL)?|POSIX)::)?//r;
        push $actual{ $scope->name }->@*, $operation;
    }
    die 'unverified supervisor process call'
      if join( "\n", sort keys %actual ) ne join( "\n", sort keys %expected )
      || grep { join( q{ }, $actual{$_}->@* ) ne $expected{$_} } keys %expected;
    my %forks;
    for my $fork ( grep { $_->isa('PPI::Token::Word') && $_->content eq 'fork' } $posix->tokens ) {
        my $scope = $fork->parent;
        $scope = $scope->parent while $scope && !( $scope->isa('PPI::Statement::Sub') && $scope->name );
        die 'unverified supervisor fork at module load' unless $scope;
        ++$forks{ $scope->name };
    }
    die 'unverified supervisor fork'
      if join( "\n", sort keys %forks ) ne join( "\n", qw(_custodian _supervise start) )
      || grep { $forks{$_} != 1 } keys %forks;

    return ( 'none', 'none' );
}

sub check_signal_recipient ($signals) {
    my $recipient = subroutine( $signals, '_recipient' )->block->schild(0);
    my $relay     = q!{my$watch=$HELD{watch};if(decide($watch,$$)eq'default'){!
      . q!my$pid=_recipient();$SIG{$signal}='DEFAULT';kill$signal,$pid;return;}!;
    die 'unknown inherited signal target'
      unless $recipient
      && compact($recipient) eq q{returnPosixChildPid->assert_return($$)unless$^Oeq'MSWin32';}
      && index( body( $signals, '_arrived' ), $relay ) == 0
      && join( q{ }, map { $_->content } process_calls($signals) ) eq 'kill';
    return;
}

sub check_cleanup_owner ($try) {
    my $capture = q!my$owner=$$;my$attempt=_outcome($code,'interruption');!;
    my $cleanup = q!Test::Mutation::Signals::deferred(sub{return[$cleanup->()]})if$$==$owner;!;
    my $result  = q!die$attempt->{error}ifexists$attempt->{error};returnDefined->assert_return($attempt->{value});!;
    die 'unknown supervisor cleanup owner'
      unless body( $try, 'with_cleanup' ) eq '{' . $capture . $cleanup . $result . '}';
    return;
}

sub linux_wait_rules ($linux) {
    my $adapter = compact($linux);
    my $calls   = body( $linux, '_calls' );
    die 'unknown Linux syscall ABI'
      unless in_order( $adapter, 'my%CALLS=(x86_64=>[157,247],aarch64=>[167,95]);',
        'my$SET_CHILD_SUBREAPER=36;', 'my$GET_CHILD_SUBREAPER=37;', 'my$POLL_EXIT=0x01000000|4|1;' )
      && $calls eq
      q!{returnunless$^Oeq'linux'&&$Config{ptrsize}==8&&$Config{longsize}==8&&$Config{intsize}==4;my($cpu)=split/-/,$Config{archname};return$CALLS{$cpu};}!;
    my @operations = map { $_->content } process_calls($linux);
    die 'unknown Linux syscall' unless join( ' ', @operations ) eq 'syscall syscall syscall syscall';
    my $wait = body( $linux, '_waitid' );
    die 'unknown non-consuming Linux wait'
      unless $wait eq join( q{},
        '{return(0,Errno::ENOSYS())unless$calls;',
        'while(1){my$info="\0"x128;',
        q!return(unpack('x16l',$info),0)ifsyscall($calls->[1],$kind,0+$pid,$info,$POLL_EXIT,0)==0;!,
        'my$error=0+$!;return(0,$error)unless$error==Errno::EINTR();}return;}' );
    my $adopt = body( $linux, 'adopt' );
    die 'unknown Linux subreaper registration'
      unless $adopt eq join( q{},
        '{my$calls=_calls();return0unless$calls&&defined_children();my$prctl=$calls->[0];',
        'my(undef,$error)=_waitid(0,0,$calls);return0if$error&&$error!=Errno::ECHILD();',
        q~return0ifsyscall($prctl,$SET_CHILD_SUBREAPER,1,0,0,0)!=0;my$active=pack'i',0;~,
        q!return1ifsyscall($prctl,$GET_CHILD_SUBREAPER,$active,0,0,0)==0&&unpack('i',$active)==1;!,
        q~syscall($prctl,$SET_CHILD_SUBREAPER,0,0,0,0)==0orTest::Mutation::Error::raise('process-unstartable',reason=>"$!");return0;}~
      );
    my $candidates = body( $linux, '_children' );
    die 'unknown child enumeration namespace'
      unless in_order(
        $candidates,
        q!my$status=_read_proc('/proc/self/status');!,
        'returnunlessdefined$status;',
        'if($status!~/^NStgid:[ \t]+\Q$$\E[ \t]*$/m){$!=Errno::EIO();return;}',
        'my$raw=_read_proc("/proc/self/task/$$/children");',
        'returnunlessdefined$raw;',
        'my@pids=split',
        'formy$pid(@pids){',
        '!PosixChildPid->check($pid)',
        '$pid==$$){$!=Errno::EIO();return;}',
        'return\@pids;'
      );
    die 'unknown child snapshot outcome'
      unless in_order(
        body( $linux, 'child_snapshot' ),
        '_calls()',            q@local$!=0;@, '_children()', q@return{kind=>'snapshot',children=>$local}@,
        q@ref$localeq'ARRAY'@, q@return{kind=>'failed',error=>0+$!||Errno::EIO()}@
      );
    die 'unknown Linux wait error'
      unless body( $linux, '_wait_error' ) eq
      q~{local$!=$error;returnTest::Mutation::Error::raise('process-wait-failed',reason=>"$!");}~;
    my $exited = body( $linux, 'exited' );
    my ($identity) = $exited =~
      /\A\{my\(\$reported,\$error\)=_waitid\(1,\$pid\);return_wait_error\(\$error\)if\$error;return0unless\$reported;return1if\$reported(==|!=)\$pid;returnTest::Mutation::Error::raise\(/;
    my $presence = body( $linux, 'child_presence' );
    my ($empty) = $presence =~
      /\A\{my\(undef,\$error\)=_waitid\(0,0\);return\{kind=>'present'\}unless\$error;return\{kind=>'empty'\}if\$error(==|!=)Errno::ECHILD\(\);return\{kind=>'failed',error=>\$error\};\}\z/;
    die 'unknown Linux wait identity or child state' unless defined $identity && defined $empty;
    return ( $identity, $empty );
}

sub linux_target_rules ( $linux, $posix ) {
    my ( $identity, $empty ) = linux_wait_rules($linux);
    my $command = body( $posix, '_signal_command' );
    my $target =
      q!{my$pid=PosixChildPid->assert_return($child);my$ended=Test::Mutation::Pool::Linux::exited($pid);return0if$ended&&$signaleq'TERM';!
      . 'kill$signal,-$pid;kill$signal,$pidif!$ended&&getpgrp($pid)!=$pid;return$ended?0:1;}';
    die 'unknown Linux command group signal target' unless $command eq $target;
    my $drain            = body( $posix, '_reap_adopted' );
    my $presence         = body( $posix, '_descendant_presence' );
    my $snapshot         = body( $posix, '_descendant_snapshot' );
    my $reap             = body( $posix, '_reap_descendant' );
    my $signal           = body( $posix, '_signal_descendant' );
    my $completion       = body( $posix, '_cleanup_adopted' );
    my ($wait_condition) = $reap =~ /return_signal_descendant\(\$pid,\$clock,\$until\)(unless\$waited|if\$waited);/;
    die 'unknown adopted child signal target'
      unless defined $wait_condition
      && in_order(
        $drain,
        q!{local$SIG{CHLD}='DEFAULT';!,
        'my$until=$clock->now+$DESCENDANT_CLEANUP_SECONDS;',
        '_descendant_presence($clock,$until)',
        '_descendant_snapshot($clock,$until)',
        '_reap_descendant_snapshot($snapshot->{children},$clock,$until)',
        '_descendant_presence($clock,$until)',
        '_descendant_deadline_reached($clock,$until)',
        '$pause->($DESCENDANT_RETRY_SECONDS)',
        '_descendant_deadline_reached($clock,$until)'
      )
      && in_order(
        $presence,
        '_descendant_deadline_reached($clock,$until)',
        'Test::Mutation::Pool::Linux::child_presence()',
        '_descendant_deadline_reached($clock,$until)',
        q@$presence->{kind}eq'failed'@,
        q@$presence->{kind}eq'empty'@
      )
      && in_order(
        $snapshot,
        '_descendant_deadline_reached($clock,$until)',
        'Test::Mutation::Pool::Linux::child_snapshot()',
        '_descendant_deadline_reached($clock,$until)'
      )
      && in_order(
        $reap,                                          '_descendant_deadline_reached($clock,$until)',
        'my$pid=PosixChildPid->assert_return($child);', '_wait($pid,POSIX::WNOHANG())',
        '_descendant_deadline_reached($clock,$until)',  '$waited==$pid',
        '_signal_descendant($pid,$clock,$until)',       '$waited<0',
        'Errno::ECHILD()'
      )
      && $signal eq
      q@{my$signaled=kill'KILL',$pid;my$signal_error=0+$!;return_descendant_deadline_error()if_descendant_deadline_reached($clock,$until);@
      . q@return{kind=>'failed',error=>$signal_error}if!$signaled&&$signal_error!=Errno::ESRCH();return{kind=>'continued'};}@;
    die 'unknown Linux cleanup completion'
      unless in_order(
        $completion,
        '_reap_adopted(Test::Mutation::Clock->new',
        q@ref$cleanupeq'HASH'&&$cleanup->{kind}eq'drained'@,
        q@ref$cleanupeq'HASH'&&$cleanup->{kind}eq'failed'&&$cleanup->{error}@,
        q@return{kind=>'failed',error=>Errno::EIO()}@
      );
    my %comparison = ( '==' => '=', '!=' => '≠', 'unless$waited' => '=', 'if$waited' => '≠' );
    return (
        "def linuxGroup (pid limit reported : Int) (ok term : Bool) : Option Int := if child pid limit ∧ ok = true ∧ (reported = 0 ∨ reported $comparison{$identity} pid ∧ term = false) then some (groupTarget pid) else none",
        'def linuxDirect (pid limit reported group : Int) (ok : Bool) : Option Int := if child pid limit ∧ ok = true ∧ reported = 0 ∧ group ≠ pid then some pid else none',
        "def adoptedTarget (pid limit waited : Int) : Option Int := if child pid limit ∧ waited $comparison{$wait_condition} 0 then some pid else none",
        "def linuxDrained (error noChild : Int) (_listing : List Int) : Prop := error ≠ 0 ∧ error $comparison{$empty} noChild",
    );
}

sub process_rules ( $types, $posix, $signals, $linux ) {
    check_supervisor_callers($posix);
    my ($minimum) = compact($types) =~ /declarePosixChildPid,asIntRange\[([0-9]+),POSIX::INT_MAX\(\)\];/;
    die 'unknown child identifier range' unless defined $minimum;
    for my $source ( $posix, $signals ) {
        die 'missing shared child identifier type'
          unless compact($source) =~ /useTest::Mutation::Typesqw\(PosixChildPid\);/;
    }

    my ( $session_check, $group_check, $cleanup_check ) = supervisor_guards($posix);
    my ( $force, $cleanup ) = $cleanup_check eq '0' ? ( '_', 'False' ) : ( 'force', 'force = true' );
    my %session_protocol = session_protocol_rules($posix);
    my ( $readiness_retry, $bounded_observation ) = check_command_custody($posix);
    controller_targets($posix);
    check_signal_recipient($signals);
    my %equality = ( '==' => '=', '!=' => '≠' );
    return (
        "def child (pid limit : Int) : Prop := $minimum ≤ pid ∧ pid ≤ limit",
        "instance (pid limit : Int) : Decidable (child pid limit) := inferInstanceAs (Decidable ($minimum ≤ pid ∧ pid ≤ limit))",
        'def waitTarget (pid : Int) : Int := pid',
        'def groupTarget (pid : Int) : Int := -pid',
        'def driverTarget (_pid : Int) : Option Int := none',
        'def collectedTarget (_pid : Int) : Option Int := none',
        'def leaseTarget (_pid : Int) : Option Int := none',
        "def custodianTarget (forked pid waited limit : Int) : Option Int := if $minimum ≤ pid ∧ pid ≤ limit ∧ forked = pid ∧ waited = 0 then some pid else none",
        "def dedicatedSession (pid session limit : Int) : Prop := $minimum ≤ pid ∧ pid ≤ limit ∧ session $equality{$session_check} pid",
        "instance (pid session limit : Int) : Decidable (dedicatedSession pid session limit) := "
          . "inferInstanceAs (Decidable ($minimum ≤ pid ∧ pid ≤ limit ∧ session $equality{$session_check} pid))",
        "def portableGroup (pid group limit : Int) ($force : Bool) : Option Int := if $minimum ≤ pid ∧ pid ≤ limit ∧ (group $equality{$group_check} pid ∨ $cleanup) then some (groupTarget pid) else none",
        "def directCommand (pending : Option Int) (limit : Int) : Option Int := pending.bind fun pid => if $minimum ≤ pid ∧ pid ≤ limit then some pid else none",
        'def readinessRetrySafe : Bool := ' .         ( $readiness_retry     ? 'true' : 'false' ),
        'def lostWakeObservationBounded : Bool := ' . ( $bounded_observation ? 'true' : 'false' ),
        ( map { _boolean_rule( $_, $session_protocol{$_} ) } sort keys %session_protocol ),
        linux_target_rules( $linux, $posix ),
    );
}

sub count_fragment ( $text, $fragment ) {
    my $count = 0;
    my $at    = 0;
    while ( ( $at = index $text, $fragment, $at ) >= 0 ) {
        ++$count;
        $at += length $fragment;
    }
    return $count;
}

sub capture_budget_rules ($capture) {
    my $read = body( $capture, '_capture_read' );
    my ($keep) =
      $read =~
      /my\$kept=length\(\$chunk\)(<=|>=|==|!=|<|>)\$state->\{remaining\}\?length\(\$chunk\):\$state->\{remaining\};/;
    my ($spend)    = $read =~ /\$state->\{remaining\}(-=|\+=)\$kept;/;
    my ($overflow) = $read =~ /returnlength\(\$chunk\)(<=|>=|==|!=|<|>)\$kept\?1:0;/;
    die 'unknown bounded capture accounting'
      unless defined $keep
      && defined $spend
      && defined $overflow
      && in_order( $read, 'my$kept=length($chunk)',
        '$state->{bytes}{$state->{stream}{fileno($handle)}}.=substr$chunk,0,$keptif$kept;',
        '$state->{remaining}', 'returnlength($chunk)' );

    my $drain        = body( $capture, '_drain' );
    my $drain_handle = body( $capture, '_drain_handle' );
    die 'unknown shared capture budget'
      unless in_order(
        $drain, 'remaining=>$control->{limit},',
        'overflowed=>0,',
        '_drain_handle($ready,$_,$state,$control)for@readable;',
        '$state->{bytes}{overflowed}=$state->{overflowed};',
        'return$state->{bytes};'
      )
      && in_order( $drain_handle, 'returnif!_capture_read($ready,$handle,$state)||$state->{overflowed};',
        '$state->{overflowed}=1;', '_begin_cleanup($state,$control);' );

    my $clock = body( $capture, '_now' );
    die 'unknown capture deadline clock'
      unless $clock eq '{returnTime::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC());}'
      || $clock eq '{returnTime::HiRes::time();}';
    my $monotonic = $clock =~ /CLOCK_MONOTONIC/ ? 1 : 0;

    my $begin  = body( $capture, '_begin_cleanup' );
    my $expire = body( $capture, '_expire_cleanup' );
    my $wait   = body( $capture, '_next_wait' );
    die 'unknown capture cleanup deadline'
      unless in_order(
        $begin, '$control->{stop}->();',
        '$control->{cleanup_deadline}=',
        '$state->{cleanup_deadline}=$control->{cleanup_deadline};', 'return;}'
      )
      && in_order(
        $expire,
        'return0if!defined$state->{cleanup_deadline}||$state->{cleanup_deadline}>_now();',
        'formy$handle($ready->handles){',
        '$ready->remove($handle);', '$state->{cleanup_expired}=1;', 'return1;}'
      )
      && in_order(
        $wait,
        'my$next=defined$state->{cleanup_deadline}?$state->{cleanup_deadline}:$state->{deadline};',
        'my$wait=defined$next?$next-_now():undef;',
        'return$wait;}'
      )
      && in_order(
        $drain,
        'lastif_expire_cleanup($ready,$state,$control);',
        '$state->{bytes}{cleanup_expired}=$state->{cleanup_expired}?1:0;'
      );
    my $bounded_cleanup =
      count_fragment( $begin,
        '$control->{cleanup_deadline}=_now()+$CLEANUP_TIMEOUTif!defined$control->{cleanup_deadline};' ) == 1
      && count_fragment( $begin, '$state->{cleanup_deadline}=$control->{cleanup_deadline};' ) == 1;

    my %operator = ( '<'  => '<', '>'  => '>', '<=' => '≤', '>=' => '≥', '==' => '=', '!=' => '≠' );
    my %update   = ( '-=' => '-', '+=' => '+' );
    return (
        "def keepBytes (count remaining : Nat) : Nat := if count $operator{$keep} remaining then count else remaining",
        "def remainingBytes (remaining kept : Nat) : Nat := remaining $update{$spend} kept",
        "def readOverflow (count kept : Nat) : Bool := count $operator{$overflow} kept",
        'def monotonicDeadline : Bool := ' .   ( $monotonic       ? 'true' : 'false' ),
        'def boundedCleanupDrain : Bool := ' . ( $bounded_cleanup ? 'true' : 'false' ),
    );
}

sub capture_signal_request_rules ($capture) {
    my $request = body( $capture, '_signal_requested' );
    die 'unknown capture signal request state'
      unless in_order(
        $request,                              '{my($observe,$bytes,$deliver,$state)=@_;',
        'my$signal=$observe->(',               'if(!defined$signal){',
        'return0;}',                           'die"invalid capture signal $signal\n"if!$SIGNAL{$signal};',
        '$state->{requested_signal}=$signal;', '$deliver->($signal);',
        'return1;}'
      ) && count_fragment( $request, '$deliver->($signal);' ) == 1;
    my $suppressed =
      count_fragment( $request, 'return0ifdefined$state->{requested_signal}&&$state->{requested_signal}eq$signal;' ) ==
      1;
    my $rearmed = count_fragment( $request, 'delete$state->{requested_signal};' ) == 1
      && in_order( $request, 'if(!defined$signal){', 'delete$state->{requested_signal};', 'return0;}' );
    my $snapshot_detached = in_order(
        $request,
        'my($stdout,$stderr)=@{$bytes}{qw(stdout stderr)};',
        'my$signal=$observe->($stdout,$stderr);'
    ) && count_fragment( $request, '$observe->(@{$bytes}{qw(stdout stderr)})' ) == 0;
    my $drain = body( $capture, '_drain' );
    die 'unknown capture signal request owner'
      unless count_fragment( $drain, '_signal_requested($signal_when,$state->{bytes},$control->{signal_root},$state)' )
      == 1;
    return (
        'def repeatedSignalSuppressed : Bool := ' .   ( $suppressed             ? 'true' : 'false' ),
        'def clearedSignalRearms : Bool := ' .        ( $rearmed                ? 'true' : 'false' ),
        'def signalRequestEdgeTriggered : Bool := ' . ( $suppressed && $rearmed ? 'true' : 'false' ),
        'def observerSnapshotDetached : Bool := ' .   ( $snapshot_detached      ? 'true' : 'false' ),
    );
}

sub capture_group_decision ($capture) {
    my $group = body( $capture, '_owned_group_target' );
    my ( $ready_guard, $reaped_guard, $negative ) = $group =~
      /\A\{my\(\$pid,\$ready,\$reaped\)=\@_;returnif!defined\$pid\|\|(!?\$ready)\|\|(!?\$reaped)\|\|\$pid<2\|\|\$pid>POSIX::INT_MAX\(\);return(-?)\$pid;\}\z/;
    die 'unknown owned capture group target' unless defined $negative;

    my $child_target = body( $capture, '_owned_child_target' );
    die 'unknown owned capture child target'
      unless $child_target eq
      '{my($pid,$ready,$reaped)=@_;returnif!defined$pid||!$ready||$reaped||$pid<2||$pid>POSIX::INT_MAX();return$pid;}';

    my $ready  = $ready_guard eq '!$ready'  ? 'true'   : 'false';
    my $reaped = $reaped_guard eq '$reaped' ? 'false'  : 'true';
    my $target = $negative eq q{-}          ? '(-pid)' : 'pid';
    return ( $ready, $reaped, $target );
}

sub capture_observation_rule ($capture) {
    my $observe = body( $capture, '_observe_child' );
    my ($live) = $observe =~
      /my\$waited=waitpid\$capture->\{pid\},POSIX::WNOHANG\(\);return1if(!\$waited|\$waited==\$capture->\{pid\});/;
    die 'unknown nonblocking capture observation' unless defined $live;
    die 'unknown observed capture exit'
      unless index( $observe, '{my($capture,$deadline)=@_;' ) == 0
      && in_order(
        $observe,
        'return0if$capture->{reaped};while(1){',
        'my$waited=waitpid$capture->{pid},POSIX::WNOHANG();',
        "return1if$live;",
        'if($waited==$capture->{pid}){$capture->{supervisor_status}=$?;$capture->{reaped}=1;return0;}',
        'if($waited<0&&$!==Errno::EINTR()){',
        'push@{$capture->{cleanup_errors}},"observe capture child: $!";',
        'return0;}return;}'
      );
    my $deadline_checked = in_order(
        $observe,                   'if($waited<0&&$!==Errno::EINTR()){',
        'if($deadline-_now()<=0){', 'push@{$capture->{cleanup_errors}},\'capture cleanup deadline expired\';',
        'return1;}',                'next;}'
    );
    my $condition = $live eq '!$waited' ? 'observed = 0' : 'observed = pid';
    return (
        'def activeCleanupGroup (pid limit observed : Int) (ready reaped : Bool) : Option Int := '
          . "if $condition then ownedGroup pid limit ready reaped else none",
        $deadline_checked ? 1 : 0
    );
}

sub capture_startup_target_rule ($capture) {
    my $startup = body( $capture, '_startup_target' );
    my ( $confirmed, $fallback ) = $startup =~
      /return\$owned\?(_owned_(?:group|child)_target)\(\$capture->\{pid\},\$owned,\$capture->\{reaped\}\):(_owned_(?:group|child)_target)\(\$capture->\{pid\},1,\$capture->\{reaped\}\);/;
    die 'unknown startup capture target'
      unless defined $confirmed
      && defined $fallback
      && ( count_fragment( $startup, '_observe_child($capture,$deadline)' ) == 1
        || count_fragment( $startup, '_observe_child($capture)' ) == 1 )
      && in_order(
        $startup, '{my($capture,$deadline)=@_;', 'returnif!_observe_child(', 'my$owned=$capture->{owned};',
        'my$group=eval{getpgrp$capture->{pid}};',
        '$owned=1ifdefined$group&&$group==$capture->{pid};',
        'return$owned?'
      );
    my %target = ( _owned_group_target => 'ownedGroup', _owned_child_target => 'ownedRoot' );
    return (
        'def startupTarget (pid limit : Int) (live confirmed reaped : Bool) : Option Int := '
          . "if live = true then if confirmed = true then $target{$confirmed} pid limit true reaped else $target{$fallback} pid limit true reaped else none",
        count_fragment( $startup, '_observe_child($capture,$deadline)' ) == 1 ? 1 : 0
    );
}

sub capture_startup_lifecycle_rules ($capture) {
    my $confirm        = body( $capture, '_confirm_owned' );
    my $bounded_read   = count_fragment( $confirm, 'my@readable=$select->can_read($remaining);' ) == 1;
    my $unbounded_read = count_fragment( $confirm, 'my@readable=$select->can_read;' ) == 1;
    die 'unknown worker ownership handshake'
      unless in_order(
        $confirm,                                                            '{my($ready,$capture,$deadline)=@_;',
        'my$select=IO::Select->new($ready);',                                'my$remaining=$deadline-_now();',
        'die"capture ownership deadline expired\n"if$remaining<=0;',         'my($worker,$tree_owned)=$record=~',
        'if!defined$worker||$worker>POSIX::INT_MAX()||!defined$tree_owned;', '$capture->{owned}=1;',
        '$capture->{root_pid}=0+$worker;',                                   '$capture->{tree_owned}=0+$tree_owned;',
        'return$capture->{owned};}'
      ) && ( $bounded_read || $unbounded_read );
    my $finite_handshake = $bounded_read
      && in_order(
        $confirm,
        'my@readable=$select->can_read($remaining);',
        'nextif!@readable&&_now()<$deadline;',
        'die"capture ownership deadline expired\n"if!@readable;'
      );

    my $start    = body( $capture, '_start' );
    my @boundary = map { index( $start, $_ ) } (
        'my$previous=_block_signals();',                'my$pid=fork;',
        '$ACTIVE{$pid}={owner=>$$,capture=>$capture};', '_restore_start_signals($capture);',
        '_confirm_owned($ready,$capture,'
    );
    die 'unknown startup capture registration' if grep { $_ < 0 } @boundary;
    my $registered = 1;

    for my $index ( 1 .. $#boundary ) {
        $registered = 0 if $boundary[ $index - 1 ] >= $boundary[$index];
    }
    die 'unknown startup capture state'
      unless in_order(
        $start,                    'pid=>$pid,',
        'owned=>0,',               'status_pipe=>$status,',
        'reaped=>0,',              'starting=>1,',
        'signal_mask=>$previous,', 'startup_handles=>[',
        '$capture->{starting}=0;', 'delete$capture->{startup_handles};',
        '_abort_start($capture,$@,'
      );

    my $worker = body( $capture, '_become_worker' );
    my $ownership_barrier =
      in_order( $start, '_confirm_owned($ready,$capture,', q!_write_record($start_writer,'G')!, 'close$start_writer' )
      && in_order( $worker, 'sysread$child->{start},$record,1', q!$recordne'G'!, '$child->{arg}{code}->()' );

    my $abort = body( $capture, '_abort_start' );
    die 'unknown startup capture cleanup'
      unless in_order(
        $abort,                                                          'my$deadline=_now()+$CLEANUP_TIMEOUT;',
        'eval{_restore_start_signals($capture);1}',                      'eval{_stop_starting(',
        '_close_capture($capture->{cleanup_errors},@handles);',          'if(!$capture->{reaped}){',
        'delete$ACTIVE{$capture->{pid}}if_active_releasable($capture);', 'die$primary;}'
      );
    my $reaps           = in_order( $abort, 'if(!$capture->{reaped}){', 'my$waited=eval{', 'delete$ACTIVE{' );
    my $shares_deadline = in_order(
        $abort,
        'my$deadline=_now()+$CLEANUP_TIMEOUT;',
        'my$waited=eval{_reap_until($capture,$deadline);1};',
        'delete$ACTIVE{$capture->{pid}}if_active_releasable($capture);'
    );

    return (
        'def startupRegisteredBeforeSignals : Bool := ' .         ( $registered        ? 'true' : 'false' ),
        'def startupFailureReaps : Bool := ' .                    ( $reaps             ? 'true' : 'false' ),
        'def startupHandshakeFinite : Bool := ' .                 ( $finite_handshake  ? 'true' : 'false' ),
        'def workerStartsAfterOwnershipConfirmation : Bool := ' . ( $ownership_barrier ? 'true' : 'false' ),
        'def startupFailureSharesDeadline : Bool := ' .           ( $shares_deadline   ? 'true' : 'false' ),
        'def startupStopSharesDeadline : Bool := '
          . ( count_fragment( $abort, '_stop_starting($capture,$deadline)' ) == 1 ? 'true' : 'false' ),
    );
}

sub capture_operations_known (@operations) {
    my %count;
    ++$count{$_} for @operations;
    return 0 if grep { $_ ne 'CORE::kill' && $_ ne 'waitpid' } keys %count;
    return
         ( $count{'CORE::kill'} || 0 ) == 7
      && ( $count{waitpid} || 0 ) >= 2
      && ( $count{waitpid} || 0 ) <= 3;
}

sub check_capture_identity_operations ($capture) {
    my $child     = body( $capture, '_become_supervisor' );
    my $supervise = body( $capture, '_supervise_worker' );
    die 'unknown dedicated capture session'
      unless in_order(
        $child,
        '{my($child)=@_;',
        'my$session=POSIX::setsid();',
        'POSIX::_exit(125)if!defined$session||$session!=$$||getpgrp(0)!=$$;',
        'my$worker=fork;',
        '_become_worker($child)if!$worker;',
        '_write_record($child->{ready_writer},"$worker\t$tree_owned\n")',
        'eval{_restore_signals($child->{signal_mask});1}',
        '_supervise_worker($worker,$child->{stop})',
        '_write_record($child->{status_writer},"$status\t$cleanup_record\t$cleanup_retry\n")'
      ) && count_fragment( $child, "CORE::kill'KILL',-\$\$" ) == 5;
    die 'unknown exact capture worker wait'
      unless in_order( $supervise, '{my($pid,$stop)=@_;', 'if($waited==$pid){', 'return($?,$stopping);',
        'my$sent=CORE::kill$signal,$pid;' );

    my $bounded_wait = body( $capture, '_wait_child_until' );
    my ($wait_mode) = $bounded_wait =~ /my\$waited=waitpid\$pid,(POSIX::WNOHANG\(\)|0);/;
    die 'unknown bounded capture child wait'
      unless defined $wait_mode
      && in_order( $bounded_wait, '{my($pid,$deadline)=@_;', 'return$?if$waited==$pid;',
        'Time::HiRes::sleep($remaining<0.01?$remaining:0.01);' )
      && count_fragment( $bounded_wait, 'my$interrupted=$waited<0&&$!==Errno::EINTR();' ) == 1
      && count_fragment( $bounded_wait, 'die"wait for capture child: $!\n"if$waited<0&&!$interrupted;' ) == 1
      && count_fragment( $bounded_wait, 'my$remaining=$deadline-_now();' ) == 1
      && count_fragment( $bounded_wait, 'die"capture cleanup deadline expired\n"if$remaining<=0;' ) == 1
      && count_fragment( $bounded_wait, 'nextif$interrupted;' ) == 1;
    my $interrupt_bounded = in_order(
        $bounded_wait,
        'my$interrupted=$waited<0&&$!==Errno::EINTR();',
        'die"wait for capture child: $!\n"if$waited<0&&!$interrupted;',
        'my$remaining=$deadline-_now();',
        'die"capture cleanup deadline expired\n"if$remaining<=0;',
        'nextif$interrupted;'
    );
    my $reap = body( $capture, '_reap_until' );
    die 'unknown bounded capture reap'
      unless in_order(
        $reap,
        '{my($capture,$deadline)=@_;',
        'return$capture->{supervisor_status}if$capture->{reaped};',
        'my$status=_wait_child_until($capture->{pid},$deadline);',
        '$capture->{supervisor_status}=$status;',
        '$capture->{reaped}=1;',
        'return$status;}'
      );

    my @operations = sort map { $_->content } process_calls($capture);
    die 'unverified capture process call: ' . join( q{ }, @operations ) if !capture_operations_known(@operations);
    die 'unknown capture signal adapter'
      if index( compact($capture), 'our$DELIVER=sub{returnCORE::kill$_[0],$_[1]};' ) < 0;
    my $clock = body( $capture, '_now' );
    return ( $wait_mode eq 'POSIX::WNOHANG()' ? 1 : 0, $clock =~ /CLOCK_MONOTONIC/ ? 1 : 0,
        $interrupt_bounded ? 1 : 0 );
}

sub check_capture_signal_paths ($capture) {
    my $stop = body( $capture, '_stop' );
    die 'unknown capture group stop'
      unless in_order(
        $stop,                                           '{my($capture)=@_;returnif$capture->{stopped};',
        'if(',                                           'if(!$capture->{stop_requested}){',
        q!_write_record($capture->{stop_writer},"K\n")!, '$capture->{stop_requested}=1;',
        '"request capture tree stop: $!";',              'return;}',
        'my$target=_owned_group_target(',                'returnif!defined$target;',
        q{my$sent=$DELIVER->('KILL',$target);},          'return;}'
      )
      && $stop =~ /_owned_group_target\(\@\{\$capture\}\{qw\(pid\s+owned\s+reaped\)\}\)/
      && count_fragment( $stop, '$DELIVER->' ) == 1;
    my $keeps_token = count_fragment( $stop, '_observe_child($capture)' ) == 0
      && index( $stop, '$capture->{reaped}=1;' ) < 0;

    my $starting = body( $capture, '_stop_starting' );
    die 'unknown startup capture stop'
      unless in_order(
        $starting,
        '{my($capture,$deadline)=@_;returnif$capture->{stopped};',
        'my$target=_startup_target(',
        'returnif!defined$target;',
        'local$!=0;',
        q{my$sent=$DELIVER->('KILL',$target);},
        '$capture->{stopped}=1',
        'push@{$capture->{cleanup_errors}},"stop starting capture $target: $!"if!$sent&&$!!=Errno::ESRCH();',
        'return;}'
      );
    my $startup_retry    = count_fragment( $starting, '$capture->{stopped}=1if$sent||$!==Errno::ESRCH();' ) == 1;
    my $startup_deadline = count_fragment( $starting, 'my$target=_startup_target($capture,$deadline);' ) == 1;

    my $signal_root = body( $capture, '_signal_root' );
    die 'unknown explicit capture root signal'
      unless in_order(
        $signal_root,                                              '{my($capture,$signal)=@_;',
        'returnif!$capture->{owned}||$capture->{worker_done};',    'my$record=$SIGNAL_RECORD{$signal};',
        'die"invalid capture signal $signal\n"if!defined$record;', 'local$SIG{PIPE}=\'IGNORE\';',
        'return1;}'
      );
    my $root_signal_channel = count_fragment( $signal_root, '_write_record($capture->{stop_writer},$record)' ) == 1
      && count_fragment( $signal_root, '$DELIVER->' ) == 0;
    my $supervise           = body( $capture, '_supervise_worker' );
    my $supervisor_delivers = in_order( $supervise, 'my$signal=', 'my$sent=CORE::kill$signal,$pid;' )
      && count_fragment( $supervise, 'CORE::kill$signal,$pid' ) == 1;
    my $tree_channel = in_order(
        $stop, 'if(',
        q!_write_record($capture->{stop_writer},"K\n")!,
        '$capture->{stop_requested}=1;',
        'return;', 'my$target=_owned_group_target('
    );
    my $forced_stop_release =
      count_fragment( $stop, 'if($capture->{tree_owned}&&!$capture->{descendants_drained}){' ) == 1
      && in_order( $stop, 'if($capture->{tree_owned}&&!$capture->{descendants_drained}){',
        'return;}', 'my$target=_owned_group_target(' )
      && index( $stop, '$capture->{worker_done}' ) < 0;
    return (
        $keeps_token, $startup_retry, $startup_deadline,
        $tree_channel                                ? 1 : 0,
        $root_signal_channel && $supervisor_delivers ? 1 : 0,
        $forced_stop_release                         ? 1 : 0
    );
}

sub check_active_capture_cleanup ($capture) {
    my $entry = body( $capture, 'capture_owned_process' );
    die 'unknown active capture lifetime release'
      unless in_order(
        $entry,
        'my$capture=_start(\%arg,$deadline);',
        '$result=_finish($capture,\%arg,$deadline);',
        'delete$ACTIVE{$capture->{pid}}if_active_releasable($capture);',
        'die$errorif!$finished;', 'return$result;}'
      );

    my $cleanup = body( $capture, '_cleanup_active' );
    die 'unknown interrupted capture cleanup'
      unless in_order(
        $cleanup,                                                 'my$deadline=_now()+$CLEANUP_TIMEOUT;',
        'my@active;',                                             'formy$pid(sort{$a<=>$b}keys%ACTIVE){',
        'my$active=$ACTIVE{$pid};',                               'nextif$active->{owner}!=$$;',
        'my$capture=$active->{capture};',                         'push@active,[$pid,$capture];',
        'my$stop=$capture->{starting}?\&_stop_starting:\&_stop;', 'eval{_restore_start_signals($capture);1}',
        'eval{$stop->(',                                          '_close_capture(',
        'formy$active(@active){',                                 'my($pid,$capture)=@{$active};',
        'if(!$capture->{reaped}){',                               'my$waited=eval{',
        'delete$ACTIVE{$pid}',                                    'return;}'
      ) && count_fragment( $cleanup, '$stop->' ) == 1;
    die 'unknown active capture exit hook'
      if index( compact($capture), 'END{my$status=$?;_cleanup_active();$?=$status;}' ) < 0;
    my $shares_reap_deadline = in_order(
        $cleanup,                 'my$deadline=_now()+$CLEANUP_TIMEOUT;',
        'formy$active(@active){', 'my$waited=eval{_reap_until($capture,$deadline);1};',
        'delete$ACTIVE{$pid}'
    ) ? 1 : 0;
    my $shares_stop_deadline = count_fragment( $cleanup, '$stop->($capture,$deadline)' ) == 1 ? 1 : 0;
    my $release              = body( $capture, '_active_releasable' );
    my $source               = compact($capture);
    my $released_custody =
      $release eq
      '{my($capture)=@_;return$capture->{reaped}&&(!$capture->{tree_owned}||$capture->{descendants_drained});}'
      && count_fragment( $source, 'delete$ACTIVE{' ) == 3
      && count_fragment( $source, 'delete$ACTIVE{$capture->{pid}}if_active_releasable($capture);' ) == 2
      && count_fragment( $source, 'delete$ACTIVE{$pid}if_active_releasable($capture);' ) == 1;
    return ( $shares_reap_deadline, $shares_stop_deadline, $released_custody ? 1 : 0 );
}

sub capture_control_reader_rule ($capture) {
    my $supervisor = body( $capture, '_become_supervisor' );
    my $supervise  = body( $capture, '_supervise_worker' );
    return 0 if index( $supervise,  'close$stop' ) >= 0;
    return 0 if index( $supervisor, 'close$child->{stop}' ) >= 0;
    return in_order(
        $supervisor,
        '_supervise_worker($worker,$child->{stop})',
        '_write_record($child->{status_writer},"$status\t$cleanup_record\t$cleanup_retry\n")'
    ) ? 1 : 0;
}

sub capture_guardian_release_rule ($capture) {
    my $supervisor = body( $capture, '_become_supervisor' );
    my $supervise  = body( $capture, '_supervise_worker' );
    my $release    = body( $capture, '_await_supervisor_release' );
    my $record     = in_order(
        $release,
        'while(1){',
        'my$read=sysread$stop,my$record,2;',
        'nextif!defined$read&&$!==Errno::EINTR();',
        'die"read capture stop request: $!\n"if!defined$read;',
        'returnif!$read||$recordeq"K\n";',
        'die"invalid capture control request\n"if!defined$RECORD_SIGNAL{$record};'
      )
      && count_fragment( $release, 'returnif!$read||$recordeq"K\n";' ) == 1
      && count_fragment( $release, 'return' ) == 2;
    my $stopping = in_order(
        $supervise,
        'my$stopping=0;',
        'return($?,$stopping);',
        'my$signal=!$read||$recordeq"K\n"?\'KILL\':$RECORD_SIGNAL{$record};',
        'die"invalid capture control request\n"if!defined$signal;',
        'if($signaleq\'KILL\'){',
        '$stopping=1;'
      )
      && count_fragment( $supervise, '$stopping' ) == 3
      && count_fragment( $supervise, 'my$stopping=0;' ) == 1
      && count_fragment( $supervise, '$stopping=1;' ) == 1;
    my $waiting = in_order(
        $supervisor,
        '_write_record($child->{status_writer},"$status\t$cleanup_record\t$cleanup_retry\n")',
        'close$child->{status_writer}',
        'if(!$stopping){',
        'my$released=eval{_await_supervisor_release($child->{stop});1};',
        'POSIX::_exit(125)if!$released;',
        'POSIX::_exit(0);'
    ) && count_fragment( $supervisor, '_await_supervisor_release($child->{stop})' ) == 1;
    return $record && $stopping && $waiting;
}

sub capture_worker_lifetime_rules ($capture) {
    my $supervisor = body( $capture, '_become_supervisor' );
    my $supervise  = body( $capture, '_supervise_worker' );
    my $worker_wait =
      in_order( $supervise, 'my$waited=waitpid$pid,POSIX::WNOHANG();', 'if($waited==$pid){', 'return($?,$stopping);' )
      && in_order(
        $supervisor,
        '_supervise_worker($worker,$child->{stop})',
        '_write_record($child->{status_writer},"$status\t$cleanup_record\t$cleanup_retry\n")'
      );
    my $waits_for_release = capture_guardian_release_rule($capture);
    my $drain             = body( $capture, '_drain' );
    my $drain_handle      = body( $capture, '_drain_handle' );
    die 'unknown worker status capture'
      unless in_order(
        $drain,
        '{my($output,$errors,$status,$control)=@_;',
        'status_handle=>fileno($status),',
        'tree_owned=>$control->{tree_owned},',
        '_drain_handle($ready,$_,$state,$control)for@readable;',
        '$state->{bytes}{worker_status}=$state->{worker_status};',
        '$state->{bytes}{descendant_cleanup_signals}=$state->{descendant_cleanup_signals};'
      )
      && in_order(
        $drain_handle,
        'if(fileno($handle)==$state->{status_handle}){',
        '_capture_status($ready,$handle,$state)',
        '_begin_cleanup($state,$control);', 'return;}'
      );
    my $status_independent = index( $drain, 'IO::Select->new($output,$errors,$status);' ) >= 0;

    my $begin        = body( $capture, '_begin_cleanup' );
    my $worker_stops = in_order(
        $drain_handle,
        '$control->{complete}->($state->{worker_status},$state->{descendant_cleanup_signals},$state->{descendant_cleanup_retry});',
        '_begin_cleanup($state,$control);'
    ) && in_order( $begin, '$control->{stop}->();', '$control->{cleanup_deadline}=', '$state->{cleanup_deadline}=' );

    my $finish     = body( $capture, '_finish' );
    my $known_reap = in_order(
        $finish,
        'my$control={',
        '$bytes=_drain(',
        '$control);',
        'my$cleanup_deadline=$control->{cleanup_deadline};',
        '$cleanup_deadline=_now()+$CLEANUP_TIMEOUTif!defined$cleanup_deadline;',
        'my$cleanup_expired=$drained&&$bytes->{cleanup_expired};',
        'my$supervisor_status=$capture->{supervisor_status};',
        'if(!$capture->{reaped}&&!$cleanup_expired){',
        'my$waited=eval{',
        'my$status=defined$capture->{worker_status}?$capture->{worker_status}:$supervisor_status;'
    ) && index( $finish, '$capture->{reaped}=1;' ) < 0;
    die 'unknown confirmed supervisor reap' if !$known_reap;
    my $finish_shares_deadline = in_order(
        $finish, '$bytes=_drain(', '$control);',
        'my$cleanup_deadline=$control->{cleanup_deadline};',
        'my$waited=eval{$supervisor_status=_reap_until($capture,$cleanup_deadline);1};'
    );
    my $drain_at = index( $finish, '$bytes=_drain(' );
    my $reap_at  = index( $finish, '_reap_until($capture,' );
    my $reaps_after_stop =
         $worker_stops
      && $drain_at >= 0
      && $reap_at > $drain_at
      && index( $finish, '_wait_child($capture->{pid})' ) < 0;

    return (
        'def workerStatusAfterExactWait : Bool := ' .         ( $worker_wait            ? 'true' : 'false' ),
        'def supervisorHoldsLifetimeToken : Bool := ' .       ( $waits_for_release      ? 'true' : 'false' ),
        'def guardianWaitsForReleaseAfterStatus : Bool := ' . ( $waits_for_release      ? 'true' : 'false' ),
        'def workerStatusIndependentOfOutput : Bool := ' .    ( $status_independent     ? 'true' : 'false' ),
        'def workerStatusStopsGroup : Bool := ' .             ( $worker_stops           ? 'true' : 'false' ),
        'def supervisorReapedAfterGroupStop : Bool := ' .     ( $reaps_after_stop       ? 'true' : 'false' ),
        'def finishSharesDeadline : Bool := ' .               ( $finish_shares_deadline ? 'true' : 'false' ),
    );
}

sub capture_status_decode_rules ($capture) {
    my $decode             = body( $capture, '_decode_status_record' );
    my $numeric_preserved  = count_fragment( $decode, ':0+$cleanup,$retry);' ) == 1;
    my $unknown_preserved  = count_fragment( $decode, "\$cleanupeq'U'?undef:" ) == 1;
    my $verified_unknown   = count_fragment( $decode, "\$tree_owned&&(\$cleanupeq'U'||" ) == 1;
    my $unverified_numeric = count_fragment( $decode, "!\$tree_owned&&(\$cleanupne'U'||\$retryne'N')" ) == 1;
    my $rejects_oversized  = count_fragment( $decode, '$cleanup>POSIX::INT_MAX()' ) == 1;
    my $range_uses_intmax  = $decode =~ /\$cleanup(?:==|!=|<=|>=|<|>)POSIX::INT_MAX\(\)/;
    return (
        'def cleanupCountPreservedAfterParse : Bool := ' . ( $numeric_preserved  ? 'true' : 'false' ),
        'def unknownCleanupParsedAsUndef : Bool := ' .     ( $unknown_preserved  ? 'true' : 'false' ),
        'def verifiedCustodyRejectsUnknown : Bool := ' .   ( $verified_unknown   ? 'true' : 'false' ),
        'def unverifiedCustodyRejectsNumeric : Bool := ' . ( $unverified_numeric ? 'true' : 'false' ),
        'def cleanupParserRejectsOversized : Bool := ' .   ( $rejects_oversized  ? 'true' : 'false' ),
        'def cleanupRangeUsesIntMax : Bool := ' .          ( $range_uses_intmax  ? 'true' : 'false' ),
    );
}

sub _guardian_release_rules ( $retain_subroutine, $retain ) {
    my $release_wait       = _direct_compound( $retain_subroutine->block, 'if(!$release_requested)' );
    my $release_block      = _compound_block($release_wait);
    my @release_statements = $release_block ? $release_block->schildren                               : ();
    my $release_loop       = $release_block ? _direct_compound( $release_block, 'while(!$released)' ) : undef;
    my $release_attempt    = '$released=eval{_await_supervisor_release($stop);1};';
    my $release_backoff    = 'Time::HiRes::sleep(0.005)if!$released;';
    my $waits_for_release =
         $release_wait
      && @release_statements == 2
      && compact( $release_statements[0] ) eq 'my$released=0;'
      && $release_loop
      && compact( $release_statements[1] ) eq compact($release_loop)
      && in_order( $retain, 'close$status_writer;', 'if(!$release_requested){' )
      && count_fragment( $retain, 'close$status_writer;' ) == 1
      && count_fragment( $retain, '_await_supervisor_release($stop)' ) == 1;
    my $release_failure_retries_autonomously = $waits_for_release
      && _retry_loop_has_must_backedge( $release_loop, [ $release_attempt, $release_backoff ], [] );
    return ( $waits_for_release, $release_failure_retries_autonomously );
}

sub _compound_precedes_statement ( $block, $compound, $expected ) {
    my @statements = $block->schildren;
    for my $index ( 0 .. $#statements - 1 ) {
        next unless $compound && compact( $statements[$index] ) eq compact($compound);
        return compact( $statements[ $index + 1 ] ) eq $expected;
    }
    return 0;
}

sub _guardian_terminal_drain_rules ( $retain_subroutine, $waits_for_release, $drained_exit ) {
    my $drain_attempt        = 'my$drained=eval{_drain_descendants(1,\'X\');1};';
    my $terminal_loop        = _direct_compound( $retain_subroutine->block, 'while(1)' );
    my $terminal_success     = 'lastif$drained;';
    my $terminal_backoff     = 'Time::HiRes::sleep(0.005);';
    my $terminal_block       = _compound_block($terminal_loop);
    my @terminal_statements  = $terminal_block           ? $terminal_block->schildren         : ();
    my $terminal_retry       = @terminal_statements == 3 ? compact( $terminal_statements[2] ) : undef;
    my $drains_until_success = defined $terminal_retry
      && _retry_loop_has_must_backedge( $terminal_loop, [ $drain_attempt, $terminal_success, $terminal_retry ],
        [$terminal_success] );
    my $exit_follows_drain =
      _compound_precedes_statement( $retain_subroutine->block, $terminal_loop, 'POSIX::_exit(0);' );
    my $exit_requires_drain   = $waits_for_release   && $drains_until_success && $exit_follows_drain && $drained_exit;
    my $failure_keeps_custody = $exit_requires_drain && $terminal_retry eq $terminal_backoff;
    return ( $exit_requires_drain, $failure_keeps_custody );
}

sub capture_terminal_guardian_rules ($capture) {
    my $retain_subroutine = subroutine( $capture, '_retain_descendant_custody' );
    my $retain            = compact( $retain_subroutine->block );
    my @terminal_exits    = terminal_exit_calls($retain_subroutine);
    my $drained_exit =
         @terminal_exits == 1
      && $terminal_exits[0]->content eq 'POSIX::_exit'
      && compact( $terminal_exits[0]->statement ) eq 'POSIX::_exit(0);';
    my ( $waits_for_release, $release_failure_retries_autonomously ) =
      _guardian_release_rules( $retain_subroutine, $retain );
    my ( $exit_requires_drain, $failure_keeps_custody ) =
      _guardian_terminal_drain_rules( $retain_subroutine, $waits_for_release, $drained_exit );
    return ( $exit_requires_drain, $failure_keeps_custody, $release_failure_retries_autonomously );
}

sub capture_completion_routes_failure ($capture) {
    my $complete = body( $capture, '_complete_descendant_cleanup' );
    return in_order(
        $complete,
        'my$drained=eval{',
        '($signals,$cleanup_retry)=_drain_descendants($tree_owned,$retry);',
        'POSIX::_exit(125)if!$drained&&!$tree_owned;',
        '_retain_descendant_custody($status_writer,$stop,$release_requested)if!$drained;',
        'return($signals,$cleanup_retry);'
      )
      && count_fragment( $complete, '_drain_descendants($tree_owned,$retry)' ) == 1
      && count_fragment( $complete, '_retain_descendant_custody(' ) == 1;
}

sub capture_guardian_call_graph_rules ( $capture, $complete_routes_failure, $terminal_failure_keeps_custody ) {
    my $supervisor   = body( $capture, '_become_supervisor' );
    my $tree_cleanup = in_order(
        $supervisor,
        '_supervise_worker($worker,$child->{stop})',
        '_complete_descendant_cleanup($tree_owned,',
        '_write_record($child->{status_writer},"$status\t$cleanup_record\t$cleanup_retry\n")'
      )
      && count_fragment( $supervisor, '_complete_descendant_cleanup(' ) == 1
      && $complete_routes_failure;
    my $status_after_tree = in_order(
        $supervisor,
        '_supervise_worker($worker,$child->{stop})',
        '_complete_descendant_cleanup(',
        '_write_record($child->{status_writer},"$status\t$cleanup_record\t$cleanup_retry\n")'
      )
      && count_fragment( $supervisor, '_write_record($child->{status_writer},' ) == 1
      && $complete_routes_failure;
    my $supervision_keeps_custody = in_order(
        $supervisor,
        "CORE::kill'KILL',-\$\$if!\$supervised&&!\$tree_owned;",
        '_complete_descendant_cleanup($tree_owned,'
      )
      && $complete_routes_failure
      && $terminal_failure_keeps_custody;
    return ( $tree_cleanup, $status_after_tree, $supervision_keeps_custody );
}

sub capture_descendant_guardian_rules ($capture) {
    my $supervisor         = body( $capture, '_become_supervisor' );
    my $drain              = body( $capture, '_drain_descendants' );
    my $status             = body( $capture, '_capture_status' );
    my $finish             = body( $capture, '_finish' );
    my $adopts_before_fork = in_order( $supervisor, 'my$tree_owned=adopt_descendants();', 'my$worker=fork;' );
    my ( $terminal_exit_requires_drain, $terminal_failure_keeps_custody, $release_failure_retries_autonomously ) =
      capture_terminal_guardian_rules($capture);
    my $complete_routes_failure = capture_completion_routes_failure($capture);
    my ( $tree_cleanup, $status_after_tree, $supervision_keeps_custody ) =
      capture_guardian_call_graph_rules( $capture, $complete_routes_failure, $terminal_failure_keeps_custody );
    my $count_after_reap = in_order( $drain, 'my$signals=0;', '$signals=reap_descendants_until(',
        '\\$signals);', 'return($signals,$retry)if$drained;' )
      && count_fragment( $drain, '$signals=' ) == 2;
    my $retries = in_order(
        $drain, 'while(1){', 'my$drained=eval{',
        'return($signals,$retry)if$drained;',
        '$retry=_cleanup_retry_code($@)if$retryeq\'N\';',
        'Time::HiRes::sleep(0.005);'
    );
    my $keeps_custody = $retries && index( $drain, 'POSIX::_exit' ) < 0 && $terminal_failure_keeps_custody;
    my $unknown_encoded =
      count_fragment( $supervisor, "defined\$descendant_cleanup_signals?\$descendant_cleanup_signals:'U'" ) == 1;
    my $before_result = in_order(
        $finish,
        'complete=>sub{($capture->{worker_status},$capture->{descendant_cleanup_signals},$capture->{descendant_cleanup_retry})=@_;',
        '$capture->{worker_done}=1;',
        'descendant_cleanup_signals=>$capture->{descendant_cleanup_signals},'
    );
    my $release_after_drain = $status_after_tree
      && in_order(
        $status,
        '$state->{status_bytes}.=$chunk;',
        'my$started=delete$state->{status_started};',
        '$started->()if$started;', '_decode_status_record('
      )
      && count_fragment( $finish, 'status_started=>sub{$capture->{descendants_drained}=1}' ) == 1;
    return (
        'def subreaperRegisteredBeforeWorkerFork : Bool := ' . ( $adopts_before_fork ? 'true' : 'false' ),
        'def treeCleanupCannotBeBypassed : Bool := ' .         ( $tree_cleanup       ? 'true' : 'false' ),
        'def statusPublishedAfterDescendantDrain : Bool := ' . ( $status_after_tree  ? 'true' : 'false' ),
        'def cleanupCountPreservedAfterReap : Bool := ' .      ( $count_after_reap   ? 'true' : 'false' ),
        'def cleanupCountPreservedBeforeResult : Bool := ' .   ( $before_result      ? 'true' : 'false' ),
        'def unverifiedCleanupEncodedUnknown : Bool := ' .     ( $unknown_encoded    ? 'true' : 'false' ),
        'def guardianRetriesAfterCleanupFailure : Bool := ' .  ( $retries            ? 'true' : 'false' ),
        'def guardianRetainsCustodyAcrossRetry : Bool := ' .   ( $keeps_custody      ? 'true' : 'false' ),
        'def guardianReleaseFailureRetriesAutonomously : Bool := '
          . ( $release_failure_retries_autonomously ? 'true' : 'false' ),
        'def statusReleaseFollowsDescendantDrain : Bool := ' .  ( $release_after_drain            ? 'true' : 'false' ),
        'def supervisionFailureRetainsCustody : Bool := ' .     ( $supervision_keeps_custody      ? 'true' : 'false' ),
        'def terminalCleanupExitRequiresDrain : Bool := ' .     ( $terminal_exit_requires_drain   ? 'true' : 'false' ),
        'def terminalCleanupFailureRetainsCustody : Bool := ' . ( $terminal_failure_keeps_custody ? 'true' : 'false' ),
    );
}

sub capture_supervisor_rules ($capture) {
    my $control_reader = capture_control_reader_rule($capture);
    return (
        capture_worker_lifetime_rules($capture),
        capture_status_decode_rules($capture),
        capture_descendant_guardian_rules($capture),
        'def controlReaderCoversDescendantCleanup : Bool := ' . ( $control_reader ? 'true' : 'false' ),
    );
}

sub capture_operation_deadline_rule ($capture) {
    my $entry  = body( $capture, 'capture_owned_process' );
    my $start  = body( $capture, '_start' );
    my $finish = body( $capture, '_finish' );
    return 1
      if in_order(
        $entry,
        'my$deadline=_now()+$arg{timeout};',
        'my$capture=_start(\%arg,$deadline);',
        '$result=_finish($capture,\%arg,$deadline);'
      )
      && count_fragment( $entry,  '$deadline' ) == 3
      && count_fragment( $start,  '_confirm_owned($ready,$capture,$deadline)' ) == 1
      && count_fragment( $finish, 'deadline=>$deadline' ) == 1;
    return 0;
}

sub capture_tree_clock_rule ($tree) {
    my $remaining = body( $tree, '_remaining' );
    die 'unknown descendant cleanup deadline helper'
      unless in_order( $remaining, '{my($deadline)=@_;', 'returnif!defined$deadline;', 'my$remaining=$deadline-',
        'die"capture descendant cleanup deadline expired\n"if$remaining<=0;',
        'return$remaining;}' );
    return $remaining =~ /CLOCK_MONOTONIC/ ? 1 : 0;
}

sub capture_tree_read_deadline_rule ($tree) {
    my $read = body( $tree, '_read_proc' );
    die 'unknown bounded procfs read'
      unless in_order(
        $read,                                    '{my($path,$deadline)=@_;',
        "openmy\$handle,'<:raw',\$pathorreturn;", 'while(1){',
        'my$count=sysread$handle,my$chunk,8192;', 'nextif!defined$count&&$!==Errno::EINTR();',
        'returnif!defined$count;',                'lastif!$count;',
        '$text.=$chunk;',                         'returnif!close$handle;',
        'return$text;}'
      );
    return in_order( $read, 'while(1){', '_remaining($deadline);', 'my$count=sysread$handle,my$chunk,8192;' )
      ? 1
      : 0;
}

sub capture_tree_pid_deadline_rule ($tree) {
    my $children = body( $tree, '_children' );
    die 'unknown bounded descendant enumeration'
      unless in_order(
        $children,                                             '{my($deadline)=@_;',
        q!_read_proc('/proc/self/status',$deadline)!,          '$status!~/^NStgid:',
        '_read_proc("/proc/self/task/$$/children",$deadline)', 'formy$pid(@pids){',
        '$pid==$$',                                            '$pid>POSIX::INT_MAX()',
        'return\@pids;}'
      );
    return in_order( $children, 'formy$pid(@pids){', '_remaining($deadline);', 'returnif$pid!~' ) ? 1 : 0;
}

sub capture_tree_reap_deadline_rules ($tree) {
    my $exited = body( $tree, '_reap_exited' );
    die 'unknown bounded descendant reap'
      unless in_order( $exited, '{my($deadline)=@_;', 'while(1){', 'my$waited=waitpid-1,',
        'nextif$waited>0;', 'die"reap captured descendant: $!\n"if$waited<0;', 'return0;}' );
    my $reap_checked  = in_order( $exited, 'while(1){', '_remaining($deadline);', 'my$waited=waitpid-1,' );
    my $eintr_checked = $reap_checked
      && count_fragment( $exited, 'nextif$waited<0&&$!==Errno::EINTR();' ) == 1;
    return ( $reap_checked ? 1 : 0, $eintr_checked ? 1 : 0 );
}

sub capture_tree_signal_deadline_rule ($tree) {
    my $drain = body( $tree, 'reap_descendants_until' );
    return in_order( $drain, 'formy$pid(@$children){', '_remaining($deadline);', 'local$!=0;',
        q!my$sent=CORE::kill'KILL',! ) ? 1 : 0;
}

sub capture_tree_rules ($tree) {
    die 'unknown bounded Linux process tree package'
      unless index( compact($tree), 'packageBoundedLinuxProcessTree;' ) == 0;
    my $adopt               = body( $tree, 'adopt_descendants' );
    my $subreaper_confirmed = in_order(
        $adopt,
        'syscall($prctl,$SET_CHILD_SUBREAPER,1,0,0,0)',
        'syscall($prctl,$GET_CHILD_SUBREAPER,$active,0,0,0)',
        "unpack('i',\$active)==1"
    );
    my $exited      = body( $tree, '_reap_exited' );
    my $drain       = body( $tree, 'reap_descendants_until' );
    my $nonblocking = count_fragment( $exited, 'waitpid-1,POSIX::WNOHANG()' ) == 1;
    my $no_children = in_order( $exited, 'my$waited=waitpid-1,', 'return1if$waited<0&&$!==Errno::ECHILD();' )
      && in_order( $drain, 'return$signalsif_reap_exited($deadline);', 'my$children=_children($deadline);' );
    my $direct_children = in_order( $drain, 'my$children=_children($deadline);',
        'formy$pid(@$children){', q!my$sent=CORE::kill'KILL',$pid;! )
      && count_fragment( $drain, "CORE::kill'KILL',-\$pid" ) == 0;
    my $monotonic     = capture_tree_clock_rule($tree);
    my $read_deadline = capture_tree_read_deadline_rule($tree);
    my $pid_deadline  = capture_tree_pid_deadline_rule($tree);
    my ( $reap_deadline, $eintr_deadline ) = capture_tree_reap_deadline_rules($tree);
    my $signal_deadline = capture_tree_signal_deadline_rule($tree);
    my $signals_counted = in_order(
        $drain,
        'my$signals=defined$accumulator?${$accumulator}:0;',
        'return$signalsif_reap_exited($deadline);',
        q!my$sent=CORE::kill'KILL',!,
        'die"stop captured descendant $pid: $!\n"if!$sent&&$!!=Errno::ESRCH();',
        'if($sent){',
        '++$signals;',
        '${$accumulator}=$signalsifdefined$accumulator;'
    ) && count_fragment( $drain, '++$signals;' ) == 1;
    my @operations = sort map { $_->content } process_calls($tree);
    die 'unverified bounded descendant process call: ' . join( q{ }, @operations )
      unless join( q{ }, @operations ) eq join( q{ }, 'CORE::kill', ('syscall') x 3, 'waitpid' );
    return (
        'def subreaperRegistrationConfirmed : Bool := ' .            ( $subreaper_confirmed ? 'true' : 'false' ),
        'def descendantDrainUsesNonblockingWait : Bool := ' .        ( $nonblocking         ? 'true' : 'false' ),
        'def descendantDrainWaitsForNoChildren : Bool := ' .         ( $no_children         ? 'true' : 'false' ),
        'def descendantSignalsUseDirectChildren : Bool := ' .        ( $direct_children     ? 'true' : 'false' ),
        'def descendantDrainUsesMonotonicDeadline : Bool := ' .      ( $monotonic           ? 'true' : 'false' ),
        'def descendantReapIterationChecksDeadline : Bool := ' .     ( $reap_deadline       ? 'true' : 'false' ),
        'def descendantEintrRetryChecksDeadline : Bool := ' .        ( $eintr_deadline      ? 'true' : 'false' ),
        'def descendantProcReadIterationChecksDeadline : Bool := ' . ( $read_deadline       ? 'true' : 'false' ),
        'def descendantPidValidationChecksDeadline : Bool := ' .     ( $pid_deadline        ? 'true' : 'false' ),
        'def descendantSignalIterationChecksDeadline : Bool := ' .   ( $signal_deadline     ? 'true' : 'false' ),
        'def descendantCleanupSignalsCounted : Bool := ' .           ( $signals_counted     ? 'true' : 'false' ),
    );
}

sub capture_process_rules ( $capture, $tree ) {
    my ( $ready, $reaped, $target )            = capture_group_decision($capture);
    my ( $observation, $observation_deadline ) = capture_observation_rule($capture);
    my ( $startup, $startup_target_deadline )  = capture_startup_target_rule($capture);
    my @lifecycle = capture_startup_lifecycle_rules($capture);
    my ( $reap_nonblocking, $reap_monotonic, $reap_interrupt_deadline ) = check_capture_identity_operations($capture);
    my ( $keeps_token, $startup_retry, $startup_stop_deadline, $tree_channel, $root_signal_channel,
        $forced_stop_release )
      = check_capture_signal_paths($capture);
    my ( $active_reap_deadline, $active_stop_deadline, $active_release ) = check_active_capture_cleanup($capture);
    my @supervisor = capture_supervisor_rules($capture);
    my $abort_stop_deadline =
      grep { $_ eq 'def startupStopSharesDeadline : Bool := true' } @lifecycle;
    my $startup_observation_deadline =
         $observation_deadline
      && $startup_target_deadline
      && $startup_stop_deadline
      && $abort_stop_deadline
      && $active_stop_deadline;
    my $active_shares_deadline = $active_reap_deadline && $active_stop_deadline;
    my $operation_deadline     = capture_operation_deadline_rule($capture);
    return (
        'def captureChild (pid limit : Int) : Prop := 2 ≤ pid ∧ pid ≤ limit',
        'instance (pid limit : Int) : Decidable (captureChild pid limit) := '
          . 'inferInstanceAs (Decidable (2 ≤ pid ∧ pid ≤ limit))',
        "def ownedGroup (pid limit : Int) (ready reaped : Bool) : Option Int := if captureChild pid limit ∧ ready = $ready ∧ reaped = $reaped then some $target else none",
        'def ownedRoot (pid limit : Int) (ready reaped : Bool) : Option Int := '
          . 'if captureChild pid limit ∧ ready = true ∧ reaped = false then some pid else none',
        $observation,
        $startup,
        @lifecycle,
        @supervisor,
        capture_tree_rules($tree),
        'def treeStopUsesSupervisorChannel : Bool := ' .        ( $tree_channel                 ? 'true' : 'false' ),
        'def groupStopKeepsSupervisorToken : Bool := ' .        ( $keeps_token                  ? 'true' : 'false' ),
        'def reapUsesNonblockingWait : Bool := ' .              ( $reap_nonblocking             ? 'true' : 'false' ),
        'def reapUsesMonotonicDeadline : Bool := ' .            ( $reap_monotonic               ? 'true' : 'false' ),
        'def activeCleanupSharesDeadline : Bool := ' .          ( $active_shares_deadline       ? 'true' : 'false' ),
        'def operationPhasesShareDeadline : Bool := ' .         ( $operation_deadline           ? 'true' : 'false' ),
        'def startupStopRetriesDeliveryFailure : Bool := ' .    ( $startup_retry                ? 'true' : 'false' ),
        'def reapChecksDeadlineAfterInterrupt : Bool := ' .     ( $reap_interrupt_deadline      ? 'true' : 'false' ),
        'def startupObservationChecksDeadline : Bool := ' .     ( $startup_observation_deadline ? 'true' : 'false' ),
        'def rootSignalsUseSupervisorChannel : Bool := ' .      ( $root_signal_channel          ? 'true' : 'false' ),
        'def forcedStopRequiresReleasedCustody : Bool := ' .    ( $forced_stop_release          ? 'true' : 'false' ),
        'def activeRemovalRequiresReleasedCustody : Bool := ' . ( $active_release               ? 'true' : 'false' ),
    );
}

sub capture_lean ( $source, $tree_source ) {
    my $capture = _document($source)      || die 'cannot parse bounded process capture';
    my $tree    = _document($tree_source) || die 'cannot parse bounded Linux process tree';
    die 'unknown bounded process capture package'
      unless index( compact($capture), 'packageBoundedProcessCapture;' ) == 0;
    return join "\n", 'namespace BoundedProcessCapture', capture_budget_rules($capture),
      capture_signal_request_rules($capture),
      capture_process_rules( $capture, $tree ), 'end BoundedProcessCapture', q{};
}

sub windows_budget_rules ($capture) {
    my $retain = body( $capture, '_retain' );
    my ($keep) =
      $retain =~
      /my\$kept=length\(\$chunk\)(<=|>=|==|!=|<|>)\$state->\{remaining\}\?length\(\$chunk\):\$state->\{remaining\};/;
    my ($spend)    = $retain =~ /\$state->\{remaining\}(-=|\+=)\$kept;/;
    my ($overflow) = $retain =~ /returnlength\(\$chunk\)(<=|>=|==|!=|<|>)\$kept\?1:0;/;
    die 'unknown Windows shared output budget'
      unless defined $keep
      && defined $spend
      && defined $overflow
      && in_order( $retain, 'my$kept=length($chunk)', '$state->{bytes}[$index].=substr$chunk,0,$keptif$kept;',
        '$state->{remaining}', 'returnlength($chunk)' );

    my $drain = body( $capture, '_drain_streams' );
    die 'unknown Windows stream budget consumer'
      unless in_order(
        $drain, 'formy$index(0,1){',
        'my@read=$process->read_stream($index);',
        '$state->{overflowed}=1if_retain($state,$index,$read[0]);', 'return;}'
      );

    my %operator = ( '<'  => '<', '>'  => '>', '<=' => '≤', '>=' => '≥', '==' => '=', '!=' => '≠' );
    my %update   = ( '-=' => '-', '+=' => '+' );
    return (
        "def keepBytes (count remaining : Nat) : Nat := if count $operator{$keep} remaining then count else remaining",
        "def remainingBytes (remaining kept : Nat) : Nat := remaining $update{$spend} kept",
        "def readOverflow (count kept : Nat) : Bool := count $operator{$overflow} kept",
    );
}

sub windows_capture_end_policy ($body) {
    my ( $overflow, $deadline ) =
      $body =~ /if\(!\$ended_job&&\((!?\$state->\{overflowed\})\|\|\$remaining(<=|>=|==|!=|<|>)0\)\)\{/;
    my ($root) = $body =~ /if\((!?defined)\$exit&&!\$ended_job\)\{/;
    die 'unknown Windows capture end policy'
      unless defined $overflow
      && defined $deadline
      && defined $root
      && in_order(
        $body,                                           "if(!\$ended_job&&($overflow||\$remaining${deadline}0)){",
        '$state->{timed_out}=1if!$state->{overflowed};', '$cleanup_deadline=_end_job($process);',
        '$ended_job=1;}',                                'my$wait=',
        '_drain_streams($process,$state);',              '$exit=$process->exit_codeif!defined$exit;',
        "if($root\$exit&&!\$ended_job){",                '$cleanup_deadline=_end_job($process);',
        '$ended_job=1;}',                                'if(!$completed){',
        'if(!$ended_job){',                              'Carp::croak('
      )
      && count_fragment( $body, '_end_job($process)' ) == 2
      && count_fragment( $body, '$process->end_job;' ) == 1;
    return ( $overflow, $deadline, $root );
}

sub windows_capture_owner_rules ($body) {
    my $failure_release = in_order(
        $body, 'if(!$completed){',
        'my$released=eval{$process->release;1};',
        'push@cleanup_errors,$@if!$released;',
        'nextif!eval{Carp::carp("Windows capture cleanup: $cleanup_error");1};',
        'Carp::croak($primary);}'
    );
    my $success_release = in_order( $body, 'Carp::croak(', '$process->release;', 'return{' );
    my $primary_failure =
      in_order( $body, '$primary=$@if!$completed;',
        'nextif!eval{Carp::carp("Windows capture cleanup: $cleanup_error");1};',
        'Carp::croak($primary);}' )
      && count_fragment( $body, 'Carp::croak(' ) == 1
      && $body !~ /(?:\A|[;{}])die(?:\(|["'])/;
    return ( $success_release, $failure_release, $primary_failure );
}

sub windows_end_rules ($capture) {
    my $body = body( $capture, '_capture' );
    my ( $overflow, $deadline, $root )                          = windows_capture_end_policy($body);
    my ( $success_release, $failure_release, $primary_failure ) = windows_capture_owner_rules($body);
    my $end_job = body( $capture, '_end_job' );
    die 'unknown Windows Job deadline boundary'
      unless $end_job eq '{$process->end_job;return$NOW->()+$CLEANUP_TIMEOUT;}';
    my $cleanup_wait = body( $capture, '_cleanup_wait' );
    die 'unknown Windows stream cleanup deadline'
      unless in_order(
        $cleanup_wait,
        'return$remainingif!defined$cleanup_deadline;',
        'my$cleanup_remaining=$cleanup_deadline-$NOW->();',
        'if$cleanup_remaining<=0;',
        'return$cleanup_remainingif$remaining<=0||$cleanup_remaining<$remaining;',
        'return$remaining;}'
      );
    my $bounded_stream = count_fragment( $body, 'my$wait=_cleanup_wait($remaining,$cleanup_deadline);' ) == 1;
    die 'unknown Windows stream cleanup wait'
      unless $bounded_stream || count_fragment( $body, 'my$wait=$remaining;' ) == 1;
    my $source = compact($capture);
    my ($clock) =
      $source =~ /our\$NOW=sub\{returnTime::HiRes::(clock_gettime\(Time::HiRes::CLOCK_MONOTONIC\(\)\)|time\(\))\};/;
    die 'unknown Windows capture deadline clock' unless defined $clock;
    my $monotonic = $clock =~ /CLOCK_MONOTONIC/ ? 1 : 0;
    return (
        'def monotonicDeadline : Bool := ' .              ( $monotonic                          ? 'true' : 'false' ),
        'def overflowRequestsEnd : Bool := ' .            ( $overflow eq '$state->{overflowed}' ? 'true' : 'false' ),
        'def deadlineRequestsEnd : Bool := ' .            ( $deadline eq '<='                   ? 'true' : 'false' ),
        'def rootExitRequestsEnd : Bool := ' .            ( $root eq 'defined'                  ? 'true' : 'false' ),
        'def boundedStreamCleanup : Bool := ' .           ( $bounded_stream                     ? 'true' : 'false' ),
        'def captureSuccessReleasesOwner : Bool := ' .    ( $success_release                    ? 'true' : 'false' ),
        'def captureFailureReleasesOwner : Bool := ' .    ( $failure_release                    ? 'true' : 'false' ),
        'def captureFailurePreservesPrimary : Bool := ' . ( $primary_failure                    ? 'true' : 'false' ),
    );
}

sub windows_critical_native_source_is_bound ($job) {
    my @function = (
        [
            'tm_remaining(ULONGLONG started)',
            <<'NATIVE'
static DWORD
tm_remaining(ULONGLONG started)
{
ULONGLONG elapsed = GetTickCount64() - started;
return elapsed >= TM_STOP_TIMEOUT_MILLISECONDS ? 0 : TM_STOP_TIMEOUT_MILLISECONDS - (DWORD)elapsed;
}
NATIVE
        ],
        [
            'tm_stop_started(tm_process *process, ULONGLONG started)',
            <<'NATIVE'
static DWORD
tm_stop_started(tm_process *process, ULONGLONG started)
{
JOBOBJECT_BASIC_ACCOUNTING_INFORMATION accounting;
DWORD waited;
if (!process->root || process->stopped)
    return ERROR_SUCCESS;
if (!TerminateJobObject(process->job, 1))
    return GetLastError();
waited = WaitForSingleObject(process->root, tm_remaining(started));
if (waited == WAIT_FAILED)
    return GetLastError();
if (waited == WAIT_TIMEOUT)
    return ERROR_TIMEOUT;
if (waited != WAIT_OBJECT_0)
    return ERROR_GEN_FAILURE;
for (;;) {
    if (!QueryInformationJobObject(process->job, JobObjectBasicAccountingInformation,
                                   &accounting, sizeof(accounting), NULL))
        return GetLastError();
    if (!accounting.ActiveProcesses) {
        process->stopped = TRUE;
        return ERROR_SUCCESS;
    }
    if (!tm_remaining(started))
        return ERROR_TIMEOUT;
    Sleep(1);
}
}
NATIVE
        ],
        [
            'tm_quiesce(tm_stream *stream, ULONGLONG started)',
            <<'NATIVE'
static DWORD
tm_quiesce(tm_stream *stream, ULONGLONG started)
{
DWORD size, error, waited;
if (!stream->pending)
    return ERROR_SUCCESS;
if (!CancelIoEx(stream->pipe, &stream->read)) {
    error = GetLastError();
    if (error != ERROR_NOT_FOUND)
        return error;
}
waited = WaitForSingleObject(stream->read.hEvent, tm_remaining(started));
if (waited == WAIT_FAILED)
    return GetLastError();
if (waited == WAIT_TIMEOUT)
    return ERROR_TIMEOUT;
if (waited != WAIT_OBJECT_0)
    return ERROR_GEN_FAILURE;
if (!GetOverlappedResult(stream->pipe, &stream->read, &size, FALSE)) {
    error = GetLastError();
    stream->pending = FALSE;
    if (error != ERROR_OPERATION_ABORTED && error != ERROR_BROKEN_PIPE && error != ERROR_PIPE_NOT_CONNECTED)
        return error;
}
stream->pending = FALSE;
return ERROR_SUCCESS;
}
NATIVE
        ],
        [
            'tm_unregister(tm_process *process, ULONGLONG started)',
            <<'NATIVE'
static DWORD
tm_unregister(tm_process *process, ULONGLONG started)
{
DWORD error, waited;
if (!process->root_wait)
    return ERROR_SUCCESS;
if (!process->unregister_event) {
    process->unregister_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!process->unregister_event)
        return GetLastError();
    if (!UnregisterWaitEx(process->root_wait, process->unregister_event)) {
        error = GetLastError();
        if (error != ERROR_IO_PENDING) {
            tm_close(process->unregister_event);
            process->unregister_event = NULL;
            return error;
        }
    }
}
waited = WaitForSingleObject(process->unregister_event, tm_remaining(started));
if (waited == WAIT_FAILED)
    return GetLastError();
if (waited == WAIT_TIMEOUT)
    return ERROR_TIMEOUT;
if (waited != WAIT_OBJECT_0)
    return ERROR_GEN_FAILURE;
tm_close(process->unregister_event);
process->unregister_event = NULL;
process->root_wait = NULL;
return ERROR_SUCCESS;
}
NATIVE
        ],
        [
            'tm_release_started(tm_process *process, BOOL *released, ULONGLONG started)',
            <<'NATIVE'
static DWORD
tm_release_started(tm_process *process, BOOL *released, ULONGLONG started)
{
DWORD error = ERROR_SUCCESS;
DWORD current;
BOOL quiescent = TRUE;
size_t i;
*released = FALSE;
if (!process) {
    *released = TRUE;
    return ERROR_SUCCESS;
}
current = tm_stop_started(process, started);
if (current) {
    error = current;
    quiescent = FALSE;
}
current = tm_unregister(process, started);
if (current) {
    if (!error)
        error = current;
    quiescent = FALSE;
}
for (i = 0; i < 2; ++i) {
    current = tm_quiesce(&process->streams[i], started);
    if (current) {
        if (!error)
            error = current;
        quiescent = FALSE;
    }
}
if (!quiescent)
    return error;
for (i = 0; i < 2; ++i) {
    tm_stream *stream = &process->streams[i];
    current = tm_release_handle(&stream->pipe);
    if (current && !error)
        error = current;
    current = tm_release_handle(&stream->read.hEvent);
    if (current && !error)
        error = current;
}
current = tm_release_handle(&process->root);
if (current && !error)
    error = current;
current = tm_release_handle(&process->job);
if (current && !error)
    error = current;
current = tm_release_handle(&process->port);
if (current && !error)
    error = current;
if (error)
    return error;
if (!HeapFree(GetProcessHeap(), 0, process))
    return GetLastError();
*released = TRUE;
return error;
}
NATIVE
        ],
        [
            'tm_spawn(tm_process *process, HANDLE port, WCHAR *program, WCHAR *search, WCHAR *command, WCHAR *environment, WCHAR *cwd, HANDLE witness, BOOL relay, const char *input, size_t input_length, BOOL *command_failed)',
            <<'NATIVE'
static DWORD
tm_spawn(tm_process *process, HANDLE port, WCHAR *program, WCHAR *search, WCHAR *command, WCHAR *environment, WCHAR *cwd,
         HANDLE witness, BOOL relay, const char *input, size_t input_length, BOOL *command_failed)
{
STARTUPINFOEXW startup = {0};
PROCESS_INFORMATION child = {0};
JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
SECURITY_ATTRIBUTES inherit = {sizeof(SECURITY_ATTRIBUTES), NULL, TRUE};
HANDLE handles[4] = {NULL, NULL, NULL, witness};
SIZE_T attribute_size = 0;
BOOL attributes_ready = FALSE;
WCHAR *application = NULL;
DWORD error = ERROR_SUCCESS;
size_t i;

if (!DuplicateHandle(GetCurrentProcess(), port, GetCurrentProcess(), &process->port, 0, FALSE,
                     DUPLICATE_SAME_ACCESS))
    return GetLastError();
process->job = CreateJobObjectW(NULL, NULL);
if (!process->job)
    return GetLastError();
limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
if (!SetInformationJobObject(process->job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)))
    return GetLastError();
if (relay) {
    for (i = 0; i < 3; ++i) {
        error = tm_standard(i, &handles[i], &inherit);
        if (error)
            goto done;
    }
} else {
    error = tm_input(&handles[0], &inherit, input, input_length);
    if (error)
        goto done;
    for (i = 0; i < 2; ++i) {
        error = tm_pipe(process, &process->streams[i], &handles[i + 1], &inherit);
        if (error)
            goto done;
    }
}
InitializeProcThreadAttributeList(NULL, 2, 0, &attribute_size);
startup.lpAttributeList = HeapAlloc(GetProcessHeap(), 0, attribute_size);
if (!startup.lpAttributeList) {
    error = ERROR_NOT_ENOUGH_MEMORY;
    goto done;
}
if (!InitializeProcThreadAttributeList(startup.lpAttributeList, 2, 0, &attribute_size)) {
    error = GetLastError();
    goto done;
}
attributes_ready = TRUE;
if (!UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                               handles, (witness ? 4 : 3) * sizeof(HANDLE), NULL, NULL)
    || !UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
                                  &process->job, sizeof(HANDLE), NULL, NULL)) {
    error = GetLastError();
    goto done;
}
startup.StartupInfo.cb = sizeof(startup);
startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
startup.StartupInfo.hStdInput = handles[0];
startup.StartupInfo.hStdOutput = handles[1];
startup.StartupInfo.hStdError = handles[2];
error = tm_application(program, search, &application);
if (error) {
    *command_failed = TRUE;
    goto done;
}
if (!CreateProcessW(application, command, NULL, NULL, TRUE,
                    EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | (relay ? 0 : CREATE_NEW_PROCESS_GROUP),
                    environment, cwd, &startup.StartupInfo, &child)) {
    error = GetLastError();
    *command_failed = TRUE;
    goto done;
}
process->root = child.hProcess;
process->pid = child.dwProcessId;
tm_close(child.hThread);
if (!RegisterWaitForSingleObject(&process->root_wait, process->root, tm_root_exited, process->port,
                                 INFINITE, WT_EXECUTEONLYONCE))
    error = GetLastError();
done:
if (application)
    HeapFree(GetProcessHeap(), 0, application);
if (attributes_ready)
    DeleteProcThreadAttributeList(startup.lpAttributeList);
if (startup.lpAttributeList)
    HeapFree(GetProcessHeap(), 0, startup.lpAttributeList);
for (i = 0; i < 3; ++i)
    tm_close(handles[i]);
return error;
}
NATIVE
        ],
    );
    return !grep { !_native_function_matches( $job, @$_ ) } @function;
}

sub windows_quiesce_rules ($job) {
    my $remaining = _native_function_body( $job, 'tm_remaining(ULONGLONG started)' );
    die 'unknown Windows release deadline'
      unless defined $remaining
      && _native_token_in_order(
        $remaining,
        'ULONGLONG elapsed = GetTickCount64() - started;',
        'return elapsed >= TM_STOP_TIMEOUT_MILLISECONDS ? 0 : TM_STOP_TIMEOUT_MILLISECONDS - (DWORD)elapsed;'
      );
    my $quiesce = _native_function_body( $job, 'tm_quiesce(tm_stream *stream, ULONGLONG started)' );
    die 'unknown Windows stream quiescence' unless defined $quiesce;
    my @stream_wait = grep { _native_token_contains( $quiesce, $_ ) } (
        'WaitForSingleObject(stream->read.hEvent, tm_remaining(started))',
        'WaitForSingleObject(stream->read.hEvent, INFINITE)'
    );
    my @overlapped_wait = grep { _native_token_contains( $quiesce, $_ ) } (
        'GetOverlappedResult(stream->pipe, &stream->read, &size, FALSE)',
        'GetOverlappedResult(stream->pipe, &stream->read, &size, TRUE)'
    );
    die 'unknown Windows stream completion observation'
      unless @stream_wait == 1
      && @overlapped_wait == 1
      && _native_token_in_order(
        $quiesce,
        'if (!stream->pending) return ERROR_SUCCESS;',
        'CancelIoEx(stream->pipe, &stream->read)',
        'waited = WaitForSingleObject(',
        'GetOverlappedResult(stream->pipe, &stream->read, &size,',
        'stream->pending = FALSE;',
        'return ERROR_SUCCESS;'
      );
    return (
        'def releaseObservationIsNonblocking : Bool := '
          . ( _native_token_contains( $overlapped_wait[0], 'FALSE' ) ? 'true' : 'false' ),
        'def releaseStreamsWaitIsBounded : Bool := '
          . ( _native_token_contains( $stream_wait[0], 'tm_remaining(started)' ) ? 'true' : 'false' ),
    );
}

sub windows_unregister_rules ($job) {
    my $unregister = _native_function_body( $job, 'tm_unregister(tm_process *process, ULONGLONG started)' );
    die 'unknown Windows callback quiescence' unless defined $unregister;
    my @unregister_target = grep { _native_token_contains( $unregister, $_ ) } (
        'UnregisterWaitEx(process->root_wait, process->unregister_event)',
        'UnregisterWaitEx(process->root_wait, INVALID_HANDLE_VALUE)'
    );
    my @callback_wait = grep { _native_token_contains( $unregister, $_ ) } (
        'WaitForSingleObject(process->unregister_event, tm_remaining(started))',
        'WaitForSingleObject(process->unregister_event, INFINITE)'
    );
    die 'unknown Windows callback completion observation'
      unless @unregister_target == 1
      && @callback_wait == 1
      && _native_token_in_order(
        $unregister,
        'if (!process->unregister_event) {',
        'process->unregister_event = CreateEventW(NULL, TRUE, FALSE, NULL);',
        'if (!process->unregister_event) return GetLastError();',
        'if (!UnregisterWaitEx(',
        'if (error != ERROR_IO_PENDING) {',
        'waited = WaitForSingleObject(',
        'tm_close(process->unregister_event);',
        'process->unregister_event = NULL;',
        'process->root_wait = NULL;',
        'return ERROR_SUCCESS;'
      );
    my $event_survives = _native_token_in_order(
        $unregister,
        'if (waited == WAIT_TIMEOUT) return ERROR_TIMEOUT;',
        'if (waited != WAIT_OBJECT_0) return ERROR_GEN_FAILURE;',
        'tm_close(process->unregister_event);'
    ) && _native_token_count( $unregister, 'tm_close(process->unregister_event);' ) == 2;
    return (
        'def releaseUnregisterUsesCompletionEvent : Bool := '
          . ( _native_token_contains( $unregister_target[0], 'process->unregister_event' ) ? 'true' : 'false' ),
        'def releaseCallbackWaitIsBounded : Bool := '
          . ( _native_token_contains( $callback_wait[0], 'tm_remaining(started)' ) ? 'true' : 'false' ),
        'def unregisterEventSurvivesIncompleteWait : Bool := ' . ( $event_survives ? 'true' : 'false' ),
    );
}

sub windows_release_rules ($job) {
    my $release =
      _native_function_body( $job, 'tm_release_started(tm_process *process, BOOL *released, ULONGLONG started)' );
    my $wrapper = _native_function_body( $job, 'tm_release(tm_process *process, BOOL *released)' );
    die 'unknown Windows Job release' unless defined $release;
    my @stream_deadline = grep { _native_token_contains( $release, $_ ) } (
        'current = tm_quiesce(&process->streams[i], started);',
        'current = tm_quiesce(&process->streams[i], GetTickCount64());'
    );
    die 'unknown Windows Job release'
      unless defined $wrapper
      && @stream_deadline == 1
      && _native_token_in_order(
        $release,
        'current = tm_stop_started(process, started);',
        'current = tm_unregister(process, started);',
        'current = tm_quiesce(&process->streams[i],',
        'current = tm_release_handle(&process->job);'
      );
    my $shares_deadline = _native_token_in_order(
        $release,
        'current = tm_stop_started(process, started);',
        'current = tm_unregister(process, started);',
        'current = tm_quiesce(&process->streams[i],'
      )
      && _native_token_contains( $stream_deadline[0], 'started' )
      && _native_token_count( $release, 'GetTickCount64()' ) == 0
      && _native_tokens_equal( $wrapper, 'return tm_release_started(process, released, GetTickCount64());' );
    my $retains_storage = _native_token_in_order(
        $release,
        'current = tm_stop_started(process, started);',
        'quiescent = FALSE;',
        'current = tm_unregister(process, started);',
        'quiescent = FALSE;',
        'current = tm_quiesce(&process->streams[i],',
        'quiescent = FALSE;',
        'if (!quiescent) return error;',
        'current = tm_release_handle(&process->root);',
        'if (!HeapFree(GetProcessHeap(), 0, process))'
      )
      && _native_token_count( $release, 'quiescent = FALSE;' ) == 3
      && _native_token_count( $release,
        'current = tm_stop_started(process, started); if (current) { error = current; quiescent = FALSE; }' ) == 1
      && _native_token_count( $release, 'if (current) { if (!error) error = current; quiescent = FALSE; }' ) == 2
      && _native_token_count( $release, 'HeapFree(GetProcessHeap(), 0, process)' ) == 1;
    my $reports_ownership = _native_token_in_order(
        $release,
        '*released = FALSE;',
        'if (!process) { *released = TRUE; return ERROR_SUCCESS; }',
        'current = tm_release_handle(&process->root);',
        'current = tm_release_handle(&process->job);',
        'current = tm_release_handle(&process->port);',
        'if (error) return error;',
        'if (!HeapFree(GetProcessHeap(), 0, process)) return GetLastError();',
        '*released = TRUE;',
        'return error;'
      )
      && _native_token_count( $release, 'tm_release_handle(' ) == 5
      && _native_token_count( $release, '*released = TRUE;' ) == 2;
    return (
        'def releaseSharesDeadline : Bool := ' .         ( $shares_deadline   ? 'true' : 'false' ),
        'def quiesceFailureRetainsStorage : Bool := ' .  ( $retains_storage   ? 'true' : 'false' ),
        'def nativeReleaseReportsOwnership : Bool := ' . ( $reports_ownership ? 'true' : 'false' ),
    );
}

sub windows_deferred_owner_is_unique ( $defer, $retry, $guard ) {
    return
         _native_token_contains( $guard, 'process->cleanup_deferred' )
      && _native_fragment_has_direct_path( $defer, $guard, 0 )
      && _native_fragment_has_direct_path( $defer,
        'tm_cleanup_pending_tail = process; ReleaseSRWLockExclusive(&tm_cleanup_lock);', 0 )
      && _native_token_count( $defer, 'process->cleanup_deferred = TRUE;' ) == 1
      && _native_token_count( $defer, 'process->cleanup_deferred = FALSE;' ) == 0
      && _native_token_count( $retry, 'process->cleanup_deferred = FALSE;' ) == 0
      && _native_token_count( $defer, 'AcquireSRWLockExclusive(&tm_cleanup_lock);' ) == 1
      && _native_token_count( $defer, 'ReleaseSRWLockExclusive(&tm_cleanup_lock);' ) == 2;
}

sub windows_deferred_retry_keeps_incomplete_owner ( $retry, $preprocessor_resolved ) {
    my $detach_header  = 'while (tm_cleanup_pending && count < TM_DEFERRED_RETRY_LIMIT) {';
    my $process_header = 'while (process) {';
    my $process_body   = _native_direct_control_body( $retry, $process_header, 0 );
    my $failed_retry =
      defined $process_body ? _native_direct_control_body( $process_body, 'if (!released) {', 0 ) : undef;
    my $failed_append = <<'NATIVE';
if (retry_tail)
    retry_tail->cleanup_next = process;
else
    retry = process;
retry_tail = process;
NATIVE
    my $expected_process = <<'NATIVE';
tm_process *next = process->cleanup_next;
DWORD current;
BOOL released;
process->cleanup_next = NULL;
current = tm_release_started(process, &released, started);
if (current && !error)
    error = current;
if (!released) {
    if (retry_tail)
        retry_tail->cleanup_next = process;
    else
        retry = process;
    retry_tail = process;
}
process = next;
NATIVE
    my $retry_guard    = 'if (retry) {';
    my $retry_body     = _native_direct_control_body( $retry, $retry_guard, 0 );
    my $detach_marker  = "\0TM_OWNER_DETACH\0";
    my $process_marker = "\0TM_PROCESS_RETRY\0";
    my $splice_marker  = "\0TM_RETRY_SPLICE\0";
    my $top_level      = _native_top_level_skeleton(
        $retry,
        [ $detach_header,  $detach_marker ],
        [ $process_header, $process_marker ],
        [ $retry_guard,    $splice_marker ]
    );
    my $expected_suffix = join q{ }, $detach_marker,
      native_token_sequence('ReleaseSRWLockExclusive(&tm_cleanup_lock); process = batch;'),
      $process_marker, $splice_marker, native_token_sequence('return error;');
    my $suffix_reaches_splice = defined $top_level
      && ( $top_level eq $expected_suffix || $top_level =~ / \Q$expected_suffix\E\z/ );
    my $expected_splice = <<'NATIVE';
AcquireSRWLockExclusive(&tm_cleanup_lock);
if (tm_cleanup_pending_tail)
    tm_cleanup_pending_tail->cleanup_next = retry;
else
    tm_cleanup_pending = retry;
tm_cleanup_pending_tail = retry_tail;
ReleaseSRWLockExclusive(&tm_cleanup_lock);
NATIVE
    return
         $preprocessor_resolved
      && defined $process_body
      && _native_tokens_equal( $process_body, $expected_process )
      && defined $failed_retry
      && _native_tokens_equal( $failed_retry, $failed_append )
      && defined $retry_body
      && _native_tokens_equal( $retry_body, $expected_splice )
      && $suffix_reaches_splice
      && _native_token_count( $retry, 'tm_cleanup_pending = NULL;' ) == 0;
}

sub windows_deferred_batch_is_counted ( $retry, $preprocessor_resolved ) {
    my $detach        = 'while (tm_cleanup_pending && count < TM_DEFERRED_RETRY_LIMIT) {';
    my $batch_body    = _native_direct_control_body( $retry, $detach, 0 );
    my $detach_marker = "\0TM_DETACH_BATCH\0";
    my $top_level     = _native_top_level_skeleton( $retry, [ $detach, $detach_marker ] );
    my $prefix        = <<'NATIVE';
tm_process *batch = NULL;
tm_process *batch_tail = NULL;
tm_process *retry = NULL;
tm_process *retry_tail = NULL;
tm_process *process;
ULONGLONG started = GetTickCount64();
DWORD error = ERROR_SUCCESS;
size_t count = 0;
AcquireSRWLockExclusive(&tm_cleanup_lock);
NATIVE
    my $expected_prefix = join q{ }, native_token_sequence($prefix), $detach_marker,
      native_token_sequence('ReleaseSRWLockExclusive(&tm_cleanup_lock);');
    my $prefix_reaches_detach = defined $top_level
      && ( $top_level eq $expected_prefix || index( $top_level, "$expected_prefix " ) == 0 );
    my $expected_batch = <<'NATIVE';
process = tm_cleanup_pending;
tm_cleanup_pending = process->cleanup_next;
if (!tm_cleanup_pending)
    tm_cleanup_pending_tail = NULL;
process->cleanup_next = NULL;
if (batch_tail)
    batch_tail->cleanup_next = process;
else
    batch = process;
batch_tail = process;
++count;
NATIVE
    my $counted_detach = defined $batch_body
      && _native_tokens_equal( $batch_body, $expected_batch );
    my $lock_region =
        'AcquireSRWLockExclusive(&tm_cleanup_lock);'
      . $detach
      . $expected_batch
      . '} ReleaseSRWLockExclusive(&tm_cleanup_lock);';
    my ($detach_range) = _native_token_ranges( $retry, $detach );
    my $bounded_batch =
         $preprocessor_resolved
      && $prefix_reaches_detach
      && $counted_detach
      && _native_token_count( $retry, $lock_region ) == 1
      && _native_fragment_has_direct_path( $retry, 'AcquireSRWLockExclusive(&tm_cleanup_lock);', 0 )
      && defined $detach_range
      && _native_fragment_has_direct_path( $retry, 'ReleaseSRWLockExclusive(&tm_cleanup_lock);', 0, $detach_range->[0] )
      && _native_token_in_order(
        $retry,
        'size_t count = 0;',
        'AcquireSRWLockExclusive(&tm_cleanup_lock);',
        'while (tm_cleanup_pending && count < TM_DEFERRED_RETRY_LIMIT) {',
        'process = tm_cleanup_pending;',
        'tm_cleanup_pending = process->cleanup_next;',
        'batch_tail = process;',
        '++count;',
        '} ReleaseSRWLockExclusive(&tm_cleanup_lock);'
      )
      && _native_token_count( $retry, '++count;' ) == 1
      && _native_token_count( $retry, 'count' ) == 3;
    return $bounded_batch;
}

sub windows_deferred_release_rules ($job_source) {
    my $defer_source = _native_function_body( $job_source, 'tm_defer_release(tm_process *process)' );
    my $retry_source = _native_function_body( $job_source, 'tm_retry_releases(void)' );
    my $preprocessor_resolved =
         _native_preprocessor_path_is_resolved($defer_source)
      && _native_preprocessor_path_is_resolved($retry_source)
      && _native_macro_declarations_match( $job_source, qw(TM_STOP_TIMEOUT_MILLISECONDS TM_DEFERRED_RETRY_LIMIT) );
    my $batch_limit       = _native_macro_integer_value( $job_source, 'TM_DEFERRED_RETRY_LIMIT' );
    my $batch_limit_known = defined $batch_limit;
    $batch_limit = 0 unless $batch_limit_known;
    die 'unknown Windows deferred release owner'
      unless defined $defer_source && defined $retry_source;
    my @guard = grep { _native_token_contains( $defer_source, $_ ) } (
        'if (process->cleanup_deferred) { ReleaseSRWLockExclusive(&tm_cleanup_lock); return; }',
        'if (FALSE) { ReleaseSRWLockExclusive(&tm_cleanup_lock); return; }'
    );
    die 'unknown Windows deferred release owner'
      unless @guard == 1
      && _native_token_in_order(
        $defer_source,                                'if (!process) return;',
        'AcquireSRWLockExclusive(&tm_cleanup_lock);', $guard[0],
        'process->cleanup_deferred = TRUE;',          'process->cleanup_next = NULL;',
        'tm_cleanup_pending_tail = process;',         'ReleaseSRWLockExclusive(&tm_cleanup_lock);'
      )
      && _native_token_in_order(
        $retry_source,
        'started = GetTickCount64();',
        'AcquireSRWLockExclusive(&tm_cleanup_lock);',
        'while (tm_cleanup_pending && count < TM_DEFERRED_RETRY_LIMIT) {',
        'ReleaseSRWLockExclusive(&tm_cleanup_lock);',
        'current = tm_release_started(process, &released, started);',
        'if (!released) {',
        'if (retry) {',
        'AcquireSRWLockExclusive(&tm_cleanup_lock);',
        'tm_cleanup_pending_tail = retry_tail;',
        'ReleaseSRWLockExclusive(&tm_cleanup_lock);'
      );
    my $unique = $preprocessor_resolved && windows_deferred_owner_is_unique( $defer_source, $retry_source, $guard[0] );
    my $keeps_incomplete = windows_deferred_retry_keeps_incomplete_owner( $retry_source, $preprocessor_resolved );
    my $bounded_batch    = windows_deferred_batch_is_counted( $retry_source, $preprocessor_resolved );
    return (
        'def deferredOwnerIsUnique : Bool := ' .             ( $unique           ? 'true' : 'false' ),
        'def deferredRetryKeepsIncompleteOwner : Bool := ' . ( $keeps_incomplete ? 'true' : 'false' ),
        'def deferredRetryBatchIsBounded : Bool := ' .       ( $bounded_batch    ? 'true' : 'false' ),
        'def deferredRetryBatchLimit : Nat := ' . $batch_limit,
        'def deferredRetryBatchLimitPositive : Bool := '
          . ( $batch_limit_known && $batch_limit > 0 ? 'true' : 'false' ),
    );
}

sub windows_cleanup_warning_rule ($xs) {
    my $cleanup_warning = _native_function_body( $xs, 'tm_cleanup_warning(const char *operation, DWORD error)' );
    die 'unknown Windows cleanup warning boundary'
      if !defined $cleanup_warning
      || ( !_native_token_contains( $cleanup_warning, 'PerlIO_printf(Perl_error_log,' )
        && !_native_token_contains( $cleanup_warning, 'warn(' ) );
    return
         _native_token_contains( $cleanup_warning, 'PerlIO_printf(Perl_error_log,' )
      && !_native_token_contains( $cleanup_warning, 'warn(' )
      && !_native_token_contains( $cleanup_warning, 'ERRSV' );
}

sub windows_retry_boundary_rules ($xs) {
    my $new_port = _xs_scope_source_if_unique( $xs, '_new_port()' );
    my $launch =
      _xs_scope_source_if_unique( $xs,
        '_launch(port, program, search, command, environment, cwd, witness, relay, input)' );
    my $port =
      _xs_scope_source_if_unique( $xs, 'MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Port' );
    return ( 0, 0, 0, 0 ) unless defined $new_port && defined $launch && defined $port;
    my $new_port_retry =
      _native_token_in_order( $new_port, 'cleanup_error = tm_retry_releases();', 'CreateIoCompletionPort(' )
      && _native_token_contains(
        $new_port,
        'CODE: cleanup_error = tm_retry_releases(); if (cleanup_error) tm_cleanup_warning("Deferred test job", cleanup_error); port = CreateIoCompletionPort('
      );
    my $launch_retry = _native_token_in_order( $launch, 'cleanup_error = tm_retry_releases();', 'tm_spawn(' )
      && _native_token_contains(
        $launch,
        'PPCODE: cleanup_error = tm_retry_releases(); if (cleanup_error) tm_cleanup_warning("Deferred test job", cleanup_error); handle = tm_pointer(port, TM_PORT);'
      );
    my $port_retry = _native_token_in_order(
        $port,
        'tm_close(tm_pointer(object, TM_PORT));',
        'sv_setiv(SvRV(object), 0);',
        'cleanup_error = tm_retry_releases();'
      )
      && _native_token_contains(
        $port,
        'CODE: tm_close(tm_pointer(object, TM_PORT)); sv_setiv(SvRV(object), 0); cleanup_error = tm_retry_releases();'
      );
    return ( $new_port_retry && $launch_retry && $port_retry, $new_port_retry, $launch_retry, $port_retry );
}

sub windows_process_owner_rules ($xs) {
    my $process_object = _native_function_body( $xs, 'tm_process_object(tm_process *process, SV *port)' );
    my $process_module =
      _xs_scope_source_if_unique( $xs, 'MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Process' );
    return ( 0, 0, 0 ) unless defined $process_module;
    my $end_job = _xs_scope_source_if_unique( $process_module, 'end_job(object)' );
    return ( 0, 0, 0 ) unless defined $end_job;
    die 'unknown end_job native boundary'
      unless _native_token_count( $end_job, 'tm_stop(tm_pointer(object, TM_PROCESS))' ) == 1;
    my $release = _xs_scope_source_if_unique( $process_module, 'release(object)' );
    my $destroy = _xs_scope_source_if_unique( $process_module, 'DESTROY(object)' );
    return ( 0, 0, 0 ) unless defined $release && defined $destroy;
    die 'unknown Windows Process release boundary'
      unless _native_token_count( $release, 'tm_release(process, &released)' ) == 1
      && _native_token_count( $destroy, 'tm_release(process, &released)' ) == 1;
    my $explicit_keeps_pointer = _native_token_in_order(
        $release,
        'error = tm_release(process, &released);',
        'if (released) tm_clear_pointer(object, TM_PROCESS);'
    ) && _native_token_count( $release, 'tm_clear_pointer(object, TM_PROCESS);' ) == 1;
    my $destructor_defers = _native_token_in_order(
        $destroy,
        'error = tm_release(process, &released);',
        'if (!released) tm_defer_release(process);',
        'tm_clear_pointer(object, TM_PROCESS);'
    );
    my $process_retains_port = defined $process_object
      && _native_token_in_order(
        $process_object,
        'AV *owner = newAV();',
        'av_push(owner, newSViv(PTR2IV(process)));',
        'av_push(owner, newSVsv(port));',
        'return sv_bless(newRV_noinc((SV *)owner), gv_stashpv(TM_PROCESS, GV_ADD));'
      )
      && _native_token_count( $xs, 'tm_process_object(process, port)' ) == 1;
    return ( $explicit_keeps_pointer, $destructor_defers, $process_retains_port );
}

sub windows_critical_xs_source_is_bound ($xs) {
    my @windows_range =
      _xs_scope_range_if_unique( $xs, 'MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows' );
    my @process_range =
      _xs_scope_range_if_unique( $xs, 'MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Process' );
    my @port_range =
      _xs_scope_range_if_unique( $xs, 'MODULE = Test::Mutation  PACKAGE = Test::Mutation::Pool::Windows::Port' );
    return 0 unless @windows_range == 2 && @process_range == 2 && @port_range == 2;

    my $windows  = substr $xs, $windows_range[0], $windows_range[1] - $windows_range[0];
    my $process  = substr $xs, $process_range[0], $process_range[1] - $process_range[0];
    my $port     = substr $xs, $port_range[0],    $port_range[1] - $port_range[0];
    my $new_port = <<'XS';
SV *
_new_port()
    PREINIT:
        HANDLE port;
        DWORD cleanup_error;
    CODE:
        cleanup_error = tm_retry_releases();
        if (cleanup_error)
            tm_cleanup_warning("Deferred test job", cleanup_error);
        port = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 1);
        if (!port)
            tm_error("CreateIoCompletionPort", GetLastError());
        RETVAL = sv_setref_pv(newSV(0), TM_PORT, port);
    OUTPUT:
        RETVAL
XS
    my $launch = <<'XS';
void
_launch(port, program, search, command, environment, cwd, witness, relay, input)
        SV *port
        SV *program
        SV *search
        SV *command
        SV *environment
        SV *cwd
        UV witness
        int relay
        SV *input
    PREINIT:
        tm_process *process;
        HANDLE handle;
        DWORD error;
        DWORD cleanup_error;
        BOOL released;
        STRLEN input_length = 0;
        char *input_bytes = NULL;
        BOOL command_failed = FALSE;
    PPCODE:
        cleanup_error = tm_retry_releases();
        if (cleanup_error)
            tm_cleanup_warning("Deferred test job", cleanup_error);
        handle = tm_pointer(port, TM_PORT);
        if (SvOK(input))
            input_bytes = SvPVbyte(input, input_length);
        process = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*process));
        if (!process)
            tm_error("HeapAlloc", ERROR_NOT_ENOUGH_MEMORY);
        error = tm_spawn(process, handle, (WCHAR *)SvPVbyte_nolen(program), (WCHAR *)SvPVbyte_nolen(search),
                         (WCHAR *)SvPVbyte_nolen(command),
                         (WCHAR *)SvPVbyte_nolen(environment), (WCHAR *)SvPVbyte_nolen(cwd),
                         INT2PTR(HANDLE, witness), relay, input_bytes, input_length, &command_failed);
        if (error) {
            cleanup_error = tm_release(process, &released);
            if (!released)
                tm_defer_release(process);
            if (cleanup_error)
                tm_cleanup_warning("Starting test job", cleanup_error);
            if (!command_failed)
                tm_error("Starting test job", error);
            PostQueuedCompletionStatus(handle, 0, 0, NULL);
            XPUSHs(&PL_sv_undef);
            mXPUSHu(error);
        } else {
            XPUSHs(sv_2mortal(tm_process_object(process, port)));
            mXPUSHu(process->pid);
        }
XS
    my $end_job = <<'XS';
void
end_job(object)
        SV *object
    PREINIT:
        DWORD error;
    CODE:
        error = tm_stop(tm_pointer(object, TM_PROCESS));
        if (error)
            tm_error("Ending test job", error);
XS
    my $release = <<'XS';
void
release(object)
        SV *object
    PREINIT:
        tm_process *process;
        DWORD error;
        BOOL released;
    CODE:
        process = tm_pointer(object, TM_PROCESS);
        error = tm_release(process, &released);
        if (released)
            tm_clear_pointer(object, TM_PROCESS);
        if (error)
            tm_error("Releasing test job", error);
XS
    my $process_destroy = <<'XS';
void
DESTROY(object)
        SV *object
    PREINIT:
        tm_process *process;
        DWORD error;
        BOOL released;
    CODE:
        process = tm_pointer(object, TM_PROCESS);
        error = tm_release(process, &released);
        if (!released)
            tm_defer_release(process);
        tm_clear_pointer(object, TM_PROCESS);
        if (error)
            tm_cleanup_warning("Releasing test job", error);
XS
    my $port_destroy = <<'XS';
void
DESTROY(object)
        SV *object
    PREINIT:
        DWORD cleanup_error;
    CODE:
        tm_close(tm_pointer(object, TM_PORT));
        sv_setiv(SvRV(object), 0);
        cleanup_error = tm_retry_releases();
        if (cleanup_error)
            tm_cleanup_warning("Deferred test job", cleanup_error);
XS
    return _xs_scope_matches( $windows, '_new_port()', $new_port )
      && _xs_scope_matches( $windows,
        '_launch(port, program, search, command, environment, cwd, witness, relay, input)', $launch )
      && _xs_scope_matches( $process, 'end_job(object)', $end_job )
      && _xs_scope_matches( $process, 'release(object)', $release )
      && _xs_scope_matches( $process, 'DESTROY(object)', $process_destroy )
      && _xs_scope_matches( $port,    'DESTROY(object)', $port_destroy );
}

sub windows_job_creation_rules ($job) {
    my $spawn = _native_function_body( $job,
        'tm_spawn(tm_process *process, HANDLE port, WCHAR *program, WCHAR *search, WCHAR *command, WCHAR *environment, WCHAR *cwd, HANDLE witness, BOOL relay, const char *input, size_t input_length, BOOL *command_failed)'
    );
    die 'unknown Windows Job assignment at creation'
      unless _native_token_count( $job, 'PROC_THREAD_ATTRIBUTE_JOB_LIST' ) == 1
      && _native_token_in_order(
        $job,
        'limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;',
        'SetInformationJobObject(process->job, JobObjectExtendedLimitInformation, &limits, sizeof(limits))',
        'UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &process->job, sizeof(HANDLE), NULL, NULL)',
        'CreateProcessW('
      );
    die 'unknown Windows process creation flags'
      unless _native_token_in_order( $spawn, 'CreateProcessW(application, command, NULL, NULL, TRUE,',
        'environment, cwd,' );
    my $job_attribute = <<'NATIVE';
if (!UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                               handles, (witness ? 4 : 3) * sizeof(HANDLE), NULL, NULL)
    || !UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
                                  &process->job, sizeof(HANDLE), NULL, NULL)) {
    error = GetLastError();
    goto done;
}
NATIVE
    my @flags = grep { _native_token_contains( $spawn, $_ ) } (
        'EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | (relay ? 0 : CREATE_NEW_PROCESS_GROUP)',
        '0 | CREATE_UNICODE_ENVIRONMENT | (relay ? 0 : CREATE_NEW_PROCESS_GROUP)',
        'EXTENDED_STARTUPINFO_PRESENT | CREATE_BREAKAWAY_FROM_JOB | CREATE_UNICODE_ENVIRONMENT | (relay ? 0 : CREATE_NEW_PROCESS_GROUP)'
    );
    die 'unknown Windows process creation flags' unless @flags == 1;
    my $assigned           = _native_token_count( $spawn, $job_attribute ) == 1;
    my $extended           = _native_token_contains( $flags[0],  'EXTENDED_STARTUPINFO_PRESENT' );
    my $breakaway_disabled = !_native_token_contains( $flags[0], 'CREATE_BREAKAWAY_FROM_JOB' );
    return ( $assigned, $extended, $breakaway_disabled );
}

sub windows_job_stop_rules ($job) {
    my $stop         = _native_function_body( $job, 'tm_stop_started(tm_process *process, ULONGLONG started)' );
    my $stop_wrapper = _native_function_body( $job, 'tm_stop(tm_process *process)' );
    die 'missing Windows whole-Job stop' unless defined $stop;
    my @active = grep { _native_token_contains( $stop, $_ ) } (
        'if (!accounting.ActiveProcesses) { process->stopped = TRUE; return ERROR_SUCCESS; }',
        'if (accounting.ActiveProcesses) { process->stopped = TRUE; return ERROR_SUCCESS; }'
    );
    my $waits_for_root = _native_token_in_order(
        $stop,
        'waited = WaitForSingleObject(process->root, tm_remaining(started));',
        'if (waited == WAIT_FAILED) return GetLastError();',
        'if (waited == WAIT_TIMEOUT) return ERROR_TIMEOUT;',
        'if (waited != WAIT_OBJECT_0) return ERROR_GEN_FAILURE;',
        'if (!tm_remaining(started)) return ERROR_TIMEOUT;'
      )
      && defined $stop_wrapper
      && _native_tokens_equal( $stop_wrapper, 'return tm_stop_started(process, GetTickCount64());' );
    die 'unknown Windows whole-Job stop'
      unless @active == 1
      && _native_token_in_order(
        $stop,
        'TerminateJobObject(process->job, 1)',
        'WaitForSingleObject(process->root, tm_remaining(started))',
        'QueryInformationJobObject(process->job, JobObjectBasicAccountingInformation, &accounting, sizeof(accounting), NULL)',
        $active[0]
      )
      && $waits_for_root;
    my $active_retry = _native_token_in_order(
        $stop,
        'QueryInformationJobObject(process->job, JobObjectBasicAccountingInformation, &accounting, sizeof(accounting), NULL)',
        $active[0],
        'Sleep(1);'
    );
    my $zero_active = _native_token_contains( $active[0], '!accounting.ActiveProcesses' );
    return ( $zero_active, $waits_for_root, $active_retry );
}

sub _windows_xs_sources_are_bound ( $xs_source, $report_source, $xs_baseline_source, $report_baseline_source ) {
    return $xs_source eq $xs_baseline_source && $report_source eq $report_baseline_source;
}

sub _windows_xs_source_rules ( $job_source, $xs_source, $report_source, $xs_baseline_source, $report_baseline_source ) {
    my $raw_sources_bound =
      _windows_xs_sources_are_bound( $xs_source, $report_source, $xs_baseline_source, $report_baseline_source );
    my $xs = _windows_xs_translation_source( $xs_source, $report_source );
    return ( 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 ) unless defined($xs) && eval { _native_lex($xs); 1 };
    return (
        $raw_sources_bound && windows_source_owned_translation_unit_is_bound( $job_source, $xs ),
        windows_critical_xs_source_is_bound($xs), windows_cleanup_warning_rule($xs),
        windows_retry_boundary_rules($xs),        windows_process_owner_rules($xs),
    );
}

sub windows_native_rules ( $job_source, $xs_source, $report_source, $xs_baseline_source, $report_baseline_source ) {
    my $job             = $job_source;
    my $critical_native = windows_critical_native_source_is_bound($job);
    my ( $assigned, $extended, $breakaway_disabled ) = windows_job_creation_rules($job);
    my ( $active, $waits_for_root, $active_retry )   = windows_job_stop_rules($job);
    my @release_rules = (
        windows_quiesce_rules($job), windows_unregister_rules($job),
        windows_release_rules($job), windows_deferred_release_rules($job_source),
    );

    my (
        $source_owned,      $critical_xs,  $warning_preserves_exception, $retry_boundaries,
        $new_port_retry,    $launch_retry, $port_retry,                  $explicit_keeps_pointer,
        $destructor_defers, $process_retains_port
      )
      = _windows_xs_source_rules( $job_source, $xs_source, $report_source,
        $xs_baseline_source, $report_baseline_source );
    return (
        'def sourceOwnedTranslationUnitBound : Bool := ' . ( $source_owned       ? 'true' : 'false' ),
        'def criticalNativeSourceBound : Bool := ' .       ( $critical_native    ? 'true' : 'false' ),
        'def criticalXsSourceBound : Bool := ' .           ( $critical_xs        ? 'true' : 'false' ),
        'def jobAssignedAtCreation : Bool := ' .           ( $assigned           ? 'true' : 'false' ),
        'def extendedStartupInfoPresent : Bool := ' .      ( $extended           ? 'true' : 'false' ),
        'def jobBreakawayDisabled : Bool := ' .            ( $breakaway_disabled ? 'true' : 'false' ),
        'def endJobCallsNativeStop : Bool := true',
        'def stopTerminatesJob : Bool := true',
        'def stopWaitsForRoot : Bool := ' .                         ( $waits_for_root              ? 'true' : 'false' ),
        'def stopWaitsForNoActiveProcesses : Bool := ' .            ( $active                      ? 'true' : 'false' ),
        'def activeProcessesRetry : Bool := ' .                     ( $active_retry                ? 'true' : 'false' ),
        'def explicitReleaseKeepsPointerUntilReleased : Bool := ' . ( $explicit_keeps_pointer      ? 'true' : 'false' ),
        'def destructorDefersIncompleteRelease : Bool := ' .        ( $destructor_defers           ? 'true' : 'false' ),
        'def deferredRetryRunsAtLifecycleBoundaries : Bool := ' .   ( $retry_boundaries            ? 'true' : 'false' ),
        'def cleanupWarningPreservesException : Bool := ' .         ( $warning_preserves_exception ? 'true' : 'false' ),
        'def newPortRetriesDeferredCleanup : Bool := ' .            ( $new_port_retry              ? 'true' : 'false' ),
        'def launchRetriesDeferredCleanup : Bool := ' .             ( $launch_retry                ? 'true' : 'false' ),
        'def portDestroyRetriesDeferredCleanup : Bool := ' .        ( $port_retry                  ? 'true' : 'false' ),
        'def processRetainsPortCleanupBoundary : Bool := ' .        ( $process_retains_port        ? 'true' : 'false' ),
        @release_rules,
    );
}

sub windows_observation_rules ( $witness_source, $lease_source, $windows_source, $pool_source, $shim_source ) {
    my $witness             = _document($witness_source) || die 'cannot parse Windows observation witness';
    my $lease               = _document($lease_source)   || die 'cannot parse Windows marker lease';
    my $windows             = _document($windows_source) || die 'cannot parse Windows pool adapter';
    my $pool                = _document($pool_source)    || die 'cannot parse process pool';
    my $shim                = _document($shim_source)    || die 'cannot parse measurement shim';
    my $build               = body( $lease,   'BUILD' );
    my $release             = body( $lease,   'release' );
    my $release_impl        = body( $lease,   '_release' );
    my $destroy             = body( $lease,   'DESTROY' );
    my $native              = body( $witness, 'native_handle' );
    my $release_handle      = body( $witness, 'release_native_handle' );
    my $launch              = body( $windows, '_launch_task' );
    my $release_observation = body( $windows, 'release_observation' );
    my $close               = body( $pool,    '_close_streams' );
    my $resolve             = body( $shim,    '_write_native_record_directory' );
    my $marker              = body( $shim,    '_native_marker_identity' );
    my $marker_read         = body( $shim,    '_native_marker_read' );
    my $marker_close        = body( $shim,    '_native_marker_close' );
    my %rule                = (
        markerReferenceCounted => in_order( $build, '++$self->owners->{$self->path};', 'return;' ),
        lastOwnerRemovesMarker => in_order(
            $release_impl,             'if($owners->{$path}>1){',
            '--$owners->{$path};',     '$self->_released(1);',
            'return;',                 '}',
            'my$removed=unlink$path;', 'my$reason="$!";',
            'if($removed||!-e$path){', 'delete$owners->{$path};',
            '$self->_released(1);',    'return;'
        ),
        checkedReleaseReportsFailure => in_order( $release, '$self->_release(1);', 'return;' ),
        failedReleaseRetainsOwner    => in_order(
            $release_impl,                                      'my$removed=unlink$path;',
            'my$reason="$!";',                                  'if($removed||!-e$path){',
            'delete$owners->{$path};',                          '$self->_released(1);',
            'return;',                                          '}',
            "Test::Mutation::Error::raise('file-unremovable',", 'reason=>$reason',
            'if$checked;'
        ),
        uncheckedFailureDiscardsOwner => in_order(
            $release_impl,             'my$reason="$!";',
            'if($removed||!-e$path){', 'delete$owners->{$path};',
            '$self->_released(1);',    'return;',
            '}',                       'delete$owners->{$path};',
            '$self->_released(1);',    'return;'
        ),
        destructorRetriesUnreleasedMarker => in_order( $destroy, '$self->_release(0);', 'return;' ),
        publicationFailureRemovesMarker   => in_order(
            $native,
            'my$lease;',
            'sysopenmy$marker,$hint,',
            '$lease=Test::Mutation::Witness::MarkerLease->new(',
            'my$written=syswrite$marker,$published,length$published;',
            "Test::Mutation::Error::raise('file-unwritable',",
            'close$markerorTest::Mutation::Error::raise(',
            '$HANDLE_LEASE{$handle}=$lease;'
        ),
        nativeHandleReleasePrecedesLeaseDrop => in_order(
            $release_handle,                 'my$lease=$HANDLE_LEASE{$handle};',
            'returnunless$lease;',           '$lease->release;',
            'delete$HANDLE_LEASE{$handle};', 'return;'
        ),
        nativeJobRetainsObservationOwner => in_order(
            $launch,                       'Test::Mutation::Witness::native_handle(',
            'my($process,$code)=_launch(', 'if($owner){',
            'if($process){$self->{observations}{Scalar::Util::refaddr($process)}=$owner}',
            'return[$process,$code];'
        ),
        launchFailureReleasesObservationOwner => in_order(
            $launch, 'if($owner){', 'if($process){', '}else{Test::Mutation::Witness::release_native_handle($owner)}',
            '}',     'return[$process,$code];'
        ),
        observationReleasePrecedesOwnerDrop => in_order(
            $release_observation,                                      'my$address=Scalar::Util::refaddr($process);',
            'my$owner=$self->{observations}{$address};',               'if($owner){',
            'Test::Mutation::Witness::release_native_handle($owner);', 'delete$self->{observations}{$address};',
            'return;'
        ),
        poolCleanupReleasesBeforeStateChange => in_order(
            $close, 'my$job=$slot->{job};',
            '$pool->{windows}->release_observation($job)if$job;',
            '$pool->{windows}{streams}-=$slot->{open};',
            'delete$slot->{job};', 'return;'
        ),
        nativeJobCompletionReleasesObservationOwner =>
          index( $close, '$pool->{windows}->release_observation($job)if$job;' ) >= 0,
        markerBindsDirectoryIdentity => in_order(
            $native,                                  'my@identity=stat$handle;',
            "my\$published=join'-',\@identity[0,1];", 'my$written=syswrite$marker,$published,length$published;'
        ),
        resolverValidatesMarkerIdentity => in_order(
            $resolve,                      'my$expected=_native_marker_identity("$records/handle-$number");',
            'nextunlessdefined$expected;', "my\$key=join'-',\@stat[0,1];",
            'nextunless$keyeq$expected;',  '$directories{$key}=1if-d"$records/$key";'
          )
          && in_order(
            $marker,
            'my$count=_native_marker_read($marker,\$identity,128);',
            'my$extra=defined$count&&$count<128?_native_marker_read($marker,\$discard,1):undef;',
            'my$closed=_native_marker_close($marker);',
            'returnif!$closed||!defined$count||!$count||$count>=128||!defined$extra||$extra;',
            'return$identity=~/\\A(\\d+-\\d+)\\z/?$1:undef;'
          )
          && index( $marker_read,  'returnsysread$marker,${$buffer},$length;' ) >= 0
          && index( $marker_close, 'returnclose$marker;' ) >= 0,
    );
    return join "\n",
      map { _boolean_rule( $_, $rule{$_} ) }
      qw(markerReferenceCounted lastOwnerRemovesMarker checkedReleaseReportsFailure failedReleaseRetainsOwner uncheckedFailureDiscardsOwner destructorRetriesUnreleasedMarker publicationFailureRemovesMarker nativeHandleReleasePrecedesLeaseDrop nativeJobRetainsObservationOwner launchFailureReleasesObservationOwner observationReleasePrecedesOwnerDrop poolCleanupReleasesBeforeStateChange nativeJobCompletionReleasesObservationOwner markerBindsDirectoryIdentity resolverValidatesMarkerIdentity);
}

sub windows_capture_lean (
    $capture_source, $job_source, $xs_source, $report_source,
    $xs_baseline_source, $report_baseline_source, $witness_source = undef, $lease_source = undef,
    $windows_source = undef, $pool_source = undef, $shim_source = undef
  )
{
    die 'incomplete Windows XS source baselines'
      unless defined $xs_baseline_source && defined $report_baseline_source;
    my $capture = _document($capture_source) || die 'cannot parse bounded Windows process capture';
    die 'unknown bounded Windows process capture package'
      unless index( compact($capture), 'packageBoundedWindowsProcessCapture;' ) == 0;
    my @observation;
    my @sources = ( $witness_source, $lease_source, $windows_source, $pool_source, $shim_source );
    if ( grep { defined } @sources ) {
        die 'incomplete Windows observation source rules' if grep { !defined } @sources;
        @observation = windows_observation_rules(@sources);
    }
    return join "\n", 'namespace BoundedWindowsProcessCapture', windows_budget_rules($capture),
      windows_end_rules($capture),
      windows_native_rules( $job_source, $xs_source, $report_source, $xs_baseline_source, $report_baseline_source ),
      @observation, 'end BoundedWindowsProcessCapture', q{};
}

sub _boolean_rule ( $name, $holds ) {
    return "def $name : Bool := " . ( $holds ? 'true' : 'false' );
}

# The verdict model names each row of the TAP table by its action and each phase as @PHASES lists it.
my %TAP_KIND = (
    '\&_test'       => 'test',
    '$NOTHING'      => 'comment',
    '\&_plan'       => 'plan',
    '\&_version'    => 'version',
    '\&_bail_out'   => 'bailOut',
    '\&_open_block' => 'blockStart',
    '\&_pragma'     => 'pragma',
    '\&_unknown'    => 'unknown',
);
my @TAP_PHASES = qw(start versioned planned unplanned closed failed);

sub _statement ( $document, $prefix ) {
    my @found = grep { index( compact($_), $prefix ) == 0 } $document->schildren;
    die "expected one statement $prefix" unless @found == 1;
    return compact( $found[0] );
}

# Each row gives the next phase of every phase, as the loop over @KINDS in Tap.pm builds %follows.
sub _tap_rows ($tap) {
    my ($listed) = _statement( $tap, 'my@PHASES=' ) =~ /\Amy\@PHASES=qw\(([^)]*)\);\z/;
    die 'unknown TAP phases' unless defined $listed;
    my @phases = split q{ }, $listed;
    die 'unknown TAP phases' unless join( q{ }, sort @phases ) eq join q{ }, sort @TAP_PHASES;
    my %known = map { $_ => 1 } @TAP_PHASES;
    my $kinds = _statement( $tap, 'my@KINDS=' );
    my %row;
    while (
        $kinds =~ m{
            \[ [^\[\]]*? , [^\[\]]*? ,
            ( \[qw\( [^)]* \)\] | \\\@PHASES ) ,
            ( \\&\w+ | \$NOTHING ) \]
        }gx
      )
    {
        my ( $after, $action ) = ( $1, $2 );
        my $kind = $TAP_KIND{$action};
        die "unknown TAP action $action" unless defined $kind;
        die "two TAP rows for $kind" if $row{$kind};
        my @after = $after eq '\@PHASES' ? @phases : split q{ }, substr $after, 4, -2;
        die "the TAP row of $kind lists no phase for each phase" unless @after == @phases;
        die "unknown TAP phase in the row of $kind" if grep { !$known{$_} } @after;
        my %follows;
        @follows{@phases} = @after;
        $row{$kind}       = '[' . join( ', ', map { ".$follows{$_}" } @TAP_PHASES ) . ']';
    }
    die 'missing TAP row' unless keys %row == keys %TAP_KIND;
    return map { "    | .$_ => $row{$_}" } qw(test comment plan version bailOut blockStart pragma unknown);
}

# Each flag of the verdict rules holds for the statement of the source.
# A single edit that the model describes turns exactly one flag false.
sub _verdict_flags ($verdict) {
    my $step      = body( $verdict, 'step' );
    my $timed_out = body( $verdict, '_timed_out' );
    return (
        decidedGuard  => index( $step, q[{return$stateifdefined$state->{status};] ) == 0,
        conflictWaits =>
          index( $step,
            q[return$decide->('NoVerdict',$anomaly->@{qw(reason detail)})if$anomaly->{reason}ne'conflicting-test';] )
          >= 0,
        limitBeforeLoad => in_order(
            $step,
            q[return_timed_out(\%next,$test,$outcome->{served},$limit)ifdefined$limit;],
            q[return\%nextif!$outcome->{served};]
        ),
        servedAfterLoad  => in_order( $step, q[return\%nextif!$outcome->{served};], q[$next{served}=1;] ),
        loadFailureFirst => in_order(
            $step,
            q[if($outcome->{load_failed}){my$syntax=$outcome->{syntax};],
            q[return$decide->('CompileError',$syntax,$COMPILE_DETAIL{$syntax})if$syntaxne'ok';}],
            q[return$decide->('Killed',undef,"$test failed")if$outcome->{result}eq'fail';return\%next;}]
        ),
        timeoutKeepsWaiting =>
          index( $timed_out, q[$waiting=$resultif!$waiting||($served&&$waiting->{status}ne'Timeout');] ) >= 0,
        waitsBelowBudget => index( $timed_out, q[return$state{timeouts}<$TIMEOUTS_TRIED?\%state:conclude(\%state);] )
          >= 0,
        survivedNeedsLoad =>
          index( body( $verdict, 'conclude' ), q[return{$state->%*,status=>'Survived'}if$state->{served};] ) >= 0,
    );
}

# The rest of the statements that the verdict model transcribes.
sub _verdict_statements ( $verdict, $tap, $pool, $runner, $score ) {
    my $step      = body( $verdict, 'step' );
    my $timed_out = body( $verdict, '_timed_out' );
    my $conclude  = body( $verdict, 'conclude' );
    my $inventory = body( $verdict, 'conclude_inventory' );
    my $all_tap   = compact($tap);
    return (
        stepChecksInOrder => in_order(
            $step,
            q[my%next=($state->%*,tests=>$state->{tests}+1);],
            q[return{%next,status=>$status,reason=>$reason,by=>$test,detail=>$detail,waiting=>undef};],
            q[if(my$anomaly=$outcome->{anomaly}){],
            q[return{%next,waiting=>{status=>'NoVerdict',by=>$test,$anomaly->%*}};],
            q[return$decide->('NoVerdict','loaded-around-hook',"$test loaded the target without the hook")]
              . q[if$outcome->{bypassed};],
            q[return$decide->('CompileError','parse',"the introduced function $outcome->{invalid_call} is undefined")]
              . q[ifdefined$outcome->{invalid_call};],
            q[if(defined$outcome->{read_check}){my$check=$outcome->{read_check};],
            q[return$decide->('CompileError',$outcome->{syntax},$COMPILE_DETAIL{$outcome->{syntax}})]
              . q[if$checkeq'compile-error';],
            q[return$decide->('Killed',undef,"$test failed twice with the changed source")if$checkeq'fail';],
            q[return$decide->('NoVerdict','unstable-test',],
            q[my$limit=limit($outcome->{result});]
        ),
        concludeKeepsTheRest => index(
            $conclude,
            q[{return$stateifdefined$state->{status};return{$state->%*,$state->{waiting}->%*,waiting=>undef}]
              . q[if$state->{waiting};]
          ) == 0
          && substr( $conclude,
            -length q[return{$state->%*,status=>'NoCoverage',reason=>$state->{tests}?'not-loaded':'unreached'};}] ) eq
          q[return{$state->%*,status=>'NoCoverage',reason=>$state->{tests}?'not-loaded':'unreached'};}]
          && body( $verdict, 'final' ) eq q[{returnconclude($state)->{status};}],
        timeoutResultIsRead => in_order(
            $timed_out,
            q[my$result=$served?{status=>'Timeout',reason=>$limit,by=>$test,],
            q[:{status=>'NoVerdict',reason=>'unstable-test',by=>$test,],
            q[my$waiting=$next->{waiting};],
            q[my%state=($next->%*,waiting=>$waiting,timeouts=>$next->{timeouts}+]
          )
          && index( compact($verdict), q[my%LIMIT=(timeout=>'time-limit',overflow=>'output-limit');] ) >= 0
          && body( $verdict, 'limit' ) eq q[{return$LIMIT{$result};}],
        tapFailureIsKept => index( body( $tap, '_read' ),
            q[$work->{phase}=$kind->{follows}{$work->{phase}};$kind->{act}->($work,@parts);] ) >= 0
          && count_fragment( $all_tap, q[{phase}=] ) == 1 + count_fragment( $all_tap, q[{phase}='failed'] )
          && count_fragment( $all_tap, q[{bailed}=] ) == count_fragment( $all_tap, q[{bailed}=1;] )
          && body( $tap, 'failed_already' ) eq q[{return$state->{phase}eq'failed'||$state->{bailed}?1:0;}],
        poolEndingIsRead => index(
            body( $pool, '_result' ),
            q[my$overflowed=$slot->{overflowed}||(_overlong($slot->{task},$tap)||_dropped($slot))&&!$slot->{stopped}]
              . q[&&!$slot->{timed_out};my$limited=$slot->{timed_out}||$overflowed;]
          ) >= 0
          && index( body( $pool, '_result' ),
            q[passed=>!$limited&&Test::Mutation::Tap::passed($tap,$slot->{status})?1:0,] ) >= 0
          && body( $runner, '_ending' ) eq
          q[{return'timeout'if$result->{timed_out};return'overflow'if$result->{overflowed};]
          . q[return$result->{passed}?'pass':'fail';}]
          && index( body( $runner, '_next_test' ), q[stop_on_failure=>1,] ) >= 0,
        detectorRestartsTheJob => index( body( $runner, '_eligible_detector' ),
            q[{returnunlessdefined$hint;returnunlessList::Util::first{$tests->[$_]eq$hint}1..$#$tests;] ) == 0
          && body( $runner, '_observation_release_transition' ) eq
          q[{return{kind=>!defined$job->{detector}?'record':'release'};}]
          && in_order(
            body( $runner, '_record_observation' ),
            q[$job->{verdict}=Test::Mutation::Verdict::step($job->{verdict},$job->{outcome});],
            q[return_discard_detector($run,$job)if$transition->{kind}eq'discard';]
          )
          && index( body( $runner, '_discard_detector' ),
            q[$job->%*=_fresh_job($job->{mutant},$job->{tests},$job->{duration})->%*;] ) >= 0
          && index( body( $runner, '_fresh_job' ), q[index=>0,verdict=>Test::Mutation::Verdict::start(),] ) >= 0,
        inventoryIsRead => in_order(
            $inventory,
            q[my$entry=_observed_verdict($raw);my$code=$entry->{compiled_digest};],
            q[my$seen=$first{$mutant->path}||={};if(defined$seen->{$code}){push@result,{$entry->%*,status=>'Ignored',],
            q[next;}$seen->{$code}=$mutant->id;}push@result,$entry;}return\@result;}]
          )
          && index(
            body( $score, 'tally' ),
            q[formy$row(Test::Mutation::Status::rows()->@*){$side{$row->role}+=]
              . q[$counts{$row->name};}my$detected=$side{detected};my$valid=$detected+$side{undetected};]
          ) >= 0,
    );
}

# The verdict model reads the budget of timeouts, the checks of a step, the TAP table, and the causes that end a test.
# It also reads the condition of a detector trial and the entries that join a group of equal code.
sub verdict_lean ( $verdict_source, $tap_source, $pool_source, $runner_source, $score_source ) {
    my $verdict = _document($verdict_source) || die 'cannot parse the verdict rules';
    my $tap     = _document($tap_source)     || die 'cannot parse the TAP reader';
    my $pool    = _document($pool_source)    || die 'cannot parse the pool';
    my $runner  = _document($runner_source)  || die 'cannot parse the runner';
    my $score   = _document($score_source)   || die 'cannot parse the score';
    my %flag    = _verdict_flags($verdict);
    my ($step)  = body( $verdict, '_timed_out' ) =~ /timeouts=>\$next->\{timeouts\}\+([0-9]+)\);/;
    my %rule    = (
        stopFirst => index(
            body( $pool, '_supervise' ),
            q[my$cause=$task->{stop_on_failure}&&Test::Mutation::Tap::failed_already($slot->{tap})?'stopped']
              . q[:$now>=$slot->{deadline}?'timed_out']
              . q[:_overflowed($slot,$task)?'overflowed':undef;]
        ) >= 0,
        trialNeedsKilled => index( body( $runner, '_observation_record_transition' ),
            q[my$record=!defined$job->{restore_error}&&Test::Mutation::Verdict::final($job->{verdict})eq'Killed';] ) >=
          0,
        dedupUndetectedOnly => index( body( $verdict, 'conclude_inventory' ),
            q[if(defined$code&&Test::Mutation::Status::of($entry->{status})->roleeq'undetected'){] ) >= 0,
        _verdict_statements( $verdict, $tap, $pool, $runner, $score ),
    );
    my $flag = sub ($name) { return "  $name := " . ( $flag{$name} ? 'true' : 'false' ) };
    return join "\n", 'import VerdictCore', q{}, 'namespace VerdictRules', 'open VerdictCore', q{},
      'def verdict : Rules where', '  timeoutsTried := ' . _count_constant( $verdict_source, 'TIMEOUTS_TRIED' ),
      ( map { $flag->($_) } qw(decidedGuard conflictWaits limitBeforeLoad servedAfterLoad loadFailureFirst) ),
      $flag->('timeoutKeepsWaiting'), '  timeoutStep := ' . ( defined $step ? 0 + $step : 0 ),
      ( map { $flag->($_) } qw(waitsBelowBudget survivedNeedsLoad) ), q{},
      'def tap : Tap.Table where', '  rows := fun', _tap_rows($tap),
      '  heldBytes := ' . _byte_constant( $tap_source, 'HELD_BYTES' ), q{},
      ( map { _boolean_rule( $_, $rule{$_} ) } sort keys %rule ),
      'end VerdictRules', q{};
}

sub cache_verification_lean ( $store_source, $runner_source, $key_source ) {
    my $store       = _document($store_source)  || die 'cannot parse cache store';
    my $runner      = _document($runner_source) || die 'cannot parse cache runner';
    my $key         = _document($key_source)    || die 'cannot parse cache key';
    my $rotate      = body( $store,  '_rotating_sample' );
    my $generation  = body( $store,  '_cache_generation' );
    my $snapshot    = body( $store,  'verification_snapshot' );
    my $begin       = body( $store,  'begin_verification' );
    my $finish      = body( $store,  'finish_verification' );
    my $transaction = body( $store,  'transaction' );
    my $connect     = body( $store,  '_connect' );
    my $outcome     = body( $runner, '_verification_outcome' );
    my $check       = body( $runner, '_check_reused' );
    my $mutants     = body( $runner, '_mutants' );
    my $open_cache  = body( $runner, '_open_cache' );
    my %rule        = (
        boundedRotation => in_order(
            $rotate,
            'my@ordered=sort@$ids;',
            'my$offset=((($sequence-1)%$count)*$take)%$count;',
            'return[map{$ordered[($offset+$_)%$count]}0..$take-1];'
        ),
        generationCoversReusableContent =>
          in_order( $generation, 'qw(verdict original)', 'ORDER BY id', "WHERE id = 'build'", 'Key::digest(@parts)' ),
        recordsAndGenerationShareSnapshot => in_order( $snapshot, 'returntransaction($db,sub{',
            "return{records=>_stored(\$db,'verdict',\$ids),generation=>_cache_generation(\$db)};" )
          && in_order(
            $open_cache,                      'Test::Mutation::Store::verification_snapshot($path,$ids);',
            'records=>$snapshot->{records},', 'generation=>$snapshot->{generation}'
          ),
        beginRequiresSnapshotGeneration => in_order(
            $begin,                                         'my$generation=_cache_generation($db);',
            'return[]if$generationne$expected_generation;', 'my$sequence=$state->{sequence}+1;',
            "'cache-verification'"
        ),
        verificationUsesSerializedTransaction => index( $connect, 'sqlite_use_immediate_transaction=>1' ) >= 0
          && index( $snapshot, 'returntransaction($db,sub{' ) >= 0
          && index( $begin,    'my$result=transaction($db,sub{' ) >= 0
          && index( $finish,   'returntransaction($db,sub{' ) >= 0,
        pendingReplayRequiresGeneration =>
          index( $begin, 'if$pending&&$pending->{inventory}eq$inventory&&$pending->{generation}eq$generation;' ) >= 0,
        tokenBindsInventoryGenerationSequence =>
          index( $begin, "Key::digest('cache verification token',\$inventory,\$generation,\$sequence)" ) >= 0,
        agreementRequiresCurrentPending => in_order(
            $finish,
            'if($consistent){',
            'if!$state->{pending}||$state->{pending}{sequence}!=$verification->{sequence}'
              . '||$state->{pending}{token}ne$verification->{token}'
              . '||$state->{pending}{generation}ne$verification->{generation};'
        ),
        mismatchRequiresCurrentGeneration => in_order(
            $finish,            'return0if_cache_generation($db)ne$verification->{generation};',
            'if($consistent){', 'else{'
        ),
        rejectionIsAtomic => in_order(
            $finish,                                                 'returntransaction($db,sub{',
            '_update($db,{},[],{},{build=>[],tests=>{},reset=>1});', 'delete$state->{pending};',
            "'cache-verification'",                                  'return1;'
        ),
        rollbackRestoresState => in_order(
            $transaction,                            'Test::Mutation::Try::attempt(',
            "'interruption'",                        'return$committed->{value}ifexists$committed->{value};',
            'if(!$db->{AutoCommit}){$db->rollback}', "\$db->do('ROLLBACK');",
            'die$committed->{error};'
        ),
        interruptionPrecedesCompletion => in_order(
            $check,
            '$run->{stats}{verifications}+=scalar@$observations;',
            'return$observationsif$run->{interrupted};',
            'my$outcome=_verification_outcome($sample,$observations,$entries);'
        ),
        observationSetValidated => in_order(
            $outcome,
            'my%expected=map{$_=>1}@$sample;',
            'my$valid=keys(%expected)==@$sample;',
            'if(!$expected{$id}||!$entries->{$id}){$valid=0;next;}',
            'if(exists$seen{$id}){$valid=0}else{$seen{$id}=1;delete$remaining{$id};}',
            'complete=>$valid&&!keys%remaining'
        ),
        completeSampleRequired     => index( $outcome, 'complete=>$valid&&!keys%remaining' ) >= 0,
        mismatchDominatesMalformed => in_order(
            $check,                    'my$outcome=_verification_outcome($sample,$observations,$entries);',
            'if(defined$changed_id){', 'finish_verification($cache->{path},$verification,0);',
            'if(!$outcome->{complete}){'
        ),
        publicationRequiresAcceptedAgreement => in_order(
            $check,
            'my$completed=Test::Mutation::Store::finish_verification($cache->{path},$verification);',
            'if(!$completed){_retry_cache($run);return;}',
            q!$run->{listener}->('mutant',$entries->{$_})for@hits;!
        ),
        staleSnapshotRetriesWithoutCache => in_order(
            $check,
            'Test::Mutation::Store::begin_verification($cache->{path},\@hits,$cache->{generation});',
            'if(!$verification){_retry_cache($run);return;}',
            'my$sample=$verification->{ids};',
            q!$run->{listener}->('cache_verification_started'!
          )
          && in_order(
            $mutants,
            'if($run->{cache_mismatch}||$run->{cache_retry}||$interrupted){',
            '_measurement_jobs($run,$mutants,$baseline,undef,\%entry_of);'
          ),
        staleCompletionRetriesWithoutCache => in_order( $check, 'if(!$completed){_retry_cache($run);return;}' )
          && in_order(
            $mutants,
            'if($run->{cache_mismatch}||$run->{cache_retry}||$interrupted){',
            '_measurement_jobs($run,$mutants,$baseline,undef,\%entry_of);'
          ),
        _cache_reuse_rules( $runner, $key ),
    );
    return join "\n", 'namespace CacheVerificationRules',
      ( map { _boolean_rule( $_, $rule{$_} ) } sort keys %rule ),
      'end CacheVerificationRules', q{};
}

# Each reuse rule binds one statement of the cache key, reuse, save, or digest code to CacheVerification.lean.
sub _cache_reuse_rules ( $runner, $key ) {
    my $verdict_key = body( $runner, '_verdict_key' );
    my $reused      = body( $runner, '_reused_entry' );
    my $save        = body( $runner, '_save_observation' );
    my $original    = body( $runner, '_original_key' );
    my $open_cache  = body( $runner, '_open_cache' );
    my $jobs        = body( $runner, '_measurement_jobs' );
    my $run         = body( $runner, 'run' );
    my $digest      = body( $key,    'digest' );
    my $trial_key   = body( $runner, '_trial_key' );
    return (
        trialVerdictsKeepTrialKey => in_order(
            $save,
            'my$trial=$run->{trial_of_mutant}{$mutant->id};',
            'my$key=$trial?_trial_key($run,$cache,$mutant,$entry->{covered_by},$entry->{status},$entry->{by})',
            'my$record={inputs=>$key,$trial?(trial=>1):(),'
          )
          && index( $reused,
            'my$key=$record->{trial}?_trial_key($run,$cache,$mutant,$tests,$record->{status},$record->{by})' ) >= 0
          && index( body( $runner, '_finish' ),      '_count_trial($run,$job,$status)ifdefined$job->{detector};' ) >= 0
          && index( body( $runner, '_count_trial' ), '{$run->{trial_of_mutant}{$job->{mutant}->id}=1;' ) == 0,
        trialReuseNeedsTrials           => index( $trial_key, '{returnunless$run->{config}->detector_trials;' ) == 0,
        trialReuseNeedsEligibleDetector =>
          index( $trial_key, 'returnunlessdefined_eligible_detector($run->{rules},$tests,$detector);' ) >= 0,
        trialKeyIncludesDetectorFacts => in_order(
            $trial_key,
            q{returnunless$statuseq'Killed'&&exists$cache->{facts}{$detector};},
            q{returnTest::Mutation::Store::Key::digest(_mutation_key($cache,$mutant),'detector-trial',$detector,}
              . '$cache->{facts}{$detector});}'
        ),
        noCoverageKeyNeedsNoTests => in_order(
            $verdict_key,
            q{returnif$statuseq'NoCoverage'&&@$tests;},
            q{returnTest::Mutation::Store::Key::digest($cache->{shared},$mutation,'no-tests')if$statuseq'NoCoverage';}
        ),
        reuseComparesKey => index( $reused, 'returnunlessdefined$key&&$keyeq$record->{inputs};' ) >= 0,
        unobservedCompileReadsNeedStaticCheck => index(
            $reused, 'returnif!defined$record->{compiler_inputs}&&_may_read_at_compile_time($run,$mutant->path);'
        ) >= 0,
        compileReadsCompared => in_order(
            $reused,                     'my$inputs=$record->{compiler_inputs}||{};',
            'formy$path(keys%$inputs){', 'my$digest=_compiler_input_digest($run,$path);',
            'returnunlessdefined$digest&&$digesteq$inputs->{$path};'
        ),
        keyIncludesTestFacts =>
          index( $verdict_key,
            'returnTest::Mutation::Store::Key::digest($mutation,map{($_,$cache->{facts}{$_})}@needed);' ) >= 0,
        factCoversRunInputs =>
          index( $original, 'returnTest::Mutation::Store::Key::digest($shared,$test,$test_digest,@digests);' ) >= 0
          && in_order(
            $open_cache,                                                'my$shared=_run_inputs($run,$baseline);',
            '$facts{$test}=_original_key($run,$shared,$test,$record);', 'shared=>$shared,'
          ),
        killedKeyEndsAtDetector =>
          in_order( $verdict_key, 'my($index)=grep{$needed[$_]eq$killer}0..$#needed;', 'splice@needed,$index+1;' ),
        cacheDisablesDetectorHints => index( $run,    'detector_hints=>$config->cache||$filtered?{}:$hints,' ) >= 0,
        digestFramesParts          => index( $digest, '$sha->add(length($bytes).q{:}.$bytes);' ) >= 0,
        reuseShapeMatchesModel     => in_order(
            $verdict_key,
            q{returnTest::Mutation::Store::Key::digest($cache->{shared},$mutation,'no-tests')if$statuseq'NoCoverage';},
            'my@needed=@$tests;',
            "if(\$statuseq'Killed'){",
            'returnunlessdefined$killer&&exists$cache->{facts}{$killer};',
            'my($index)=grep{$needed[$_]eq$killer}0..$#needed;',
            'returnunlessdefined$index;',
            'returnTest::Mutation::Store::Key::digest($cache->{facts}{$killer},$mutation)if!$index;',
            q{$mutation=Test::Mutation::Store::Key::digest($mutation,'through-detector');},
            'returnifgrep{!exists$cache->{facts}{$_}}@needed;'
          )
          && in_order(
            $reused,
            ':_verdict_key($cache,$mutant,$tests,$record->{status},$record->{by});',
            'my$entry=_entry($mutant,$record->@{qw(status reason detail by)},$tests,'
              . '$record->@{qw(tests_run duration)});'
          )
          && in_order(
            $save,
            ':_verdict_key($cache,$mutant,$entry->{covered_by},$entry->{status},$entry->{by});',
            'return1unlessdefined$key;',
            'my$record={inputs=>$key,',
            '$entry->%{qw(status reason detail by tests_run duration)},',
            'defined$run->{compiler_of_mutant}{$mutant->id}?(compiler_inputs=>$run->{compiler_of_mutant}{$mutant->id}):()'
          )
          && in_order(
            $jobs,
            '$entries->{$id}=_reused_entry($run,$cache,$mutant,$tests_for->($mutant));',
            'my$tests=$tests_for->($mutant);',
            'my$job=_fresh_job($mutant,$tests);'
          ),
    );
}

## no critic (Subroutines::ProhibitExcessComplexity)
sub report_compiler_boundary_lean (
    $publication_source, $lock_source,   $failure_source, $cli_source,
    $compiler_source,    $runner_source, $store_key_source
  )
{
    my $publication          = _document($publication_source) || die 'cannot parse report publication';
    my $lock                 = _document($lock_source)        || die 'cannot parse publication lock';
    my $transaction          = _document($failure_source)     || die 'cannot parse publication failure';
    my $cli                  = _document($cli_source)         || die 'cannot parse command line interface';
    my $compiler             = _document($compiler_source)    || die 'cannot parse compiler input observer';
    my $runner               = _document($runner_source)      || die 'cannot parse runner';
    my $store_key            = _document($store_key_source)   || die 'cannot parse store key';
    my $publication_text     = compact($publication);
    my $lock_text            = compact($lock);
    my $transaction_text     = compact($transaction);
    my $directory_lock       = body( $publication, 'directory_lock' );
    my $publish              = body( $publication, 'publish' );
    my $release_lock         = body( $publication, 'release_lock' );
    my $state                = body( $publication, '_state' );
    my $live_state           = body( $publication, '_live_state' );
    my $validate_reader      = body( $publication, 'validate_reader' );
    my $authorize            = body( $publication, '_authorize' );
    my $complete             = body( $publication, 'complete' );
    my $mark                 = body( $publication, '_mark' );
    my $unmark               = body( $publication, '_unmark' );
    my $rollback             = body( $publication, '_rollback' );
    my $file_reports         = body( $cli,         '_file_reports' );
    my $stage_report         = body( $cli,         '_stage_report' );
    my $failure              = body( $cli,         '_publication_failure' );
    my $render_failure       = body( $cli,         '_failure' );
    my $locked_failure       = body( $transaction, 'from_locked_operation' );
    my $locked_operation     = body( $cli,         '_locked_operation_failure' );
    my $previous_report      = body( $cli,         '_previous_report' );
    my $read_report          = body( $cli,         '_read_report' );
    my $directory_files      = body( $store_key,   '_directory_files' );
    my $load_path            = body( $compiler,    '_load_windows_path' );
    my $modules              = body( $compiler,    '_modules' );
    my $compiler_inputs      = body( $runner,      '_compiler_inputs' );
    my $backup_removal       = q{Test::Mutation::Error::raise('file-unremovable',path=>$backup->{path},reason=>"$!")};
    my $backup_removal_count = () = $publication_text =~ /\Q$backup_removal\E/g;
    my $locked_critical_sections_do_not_fork = !grep { index( $_, 'fork' ) >= 0 || index( $_, 'Pool::' ) >= 0 }
      ( $file_reports, $previous_report, $read_report, $directory_files );
    my %rule = (
        opaquePublicationCapability => in_order( $publication_text, 'my$CAPABILITY_SEAL={};',
                'my$issue_lock=sub($handle,$identity,$exclusive){my$state;'
              . q{my$lock=bless\$state,'Test::Mutation::Report::Publication::Lock';}
              . '$state={active=>1,exclusive=>$exclusive,handle=>$handle,identity=>$identity,issuer=>$$,'
              . 'owner=>$lock,seal=>$CAPABILITY_SEAL};Scalar::Util::weaken($state->{owner});return$lock;};' )
          && index(
            $directory_lock,
            q!return{outcome=>'Acquired',!
              . 'lock=>$issue_lock->($attempt->{value}{handle},$attempt->{value}{identity},$mode&LOCK_EX?1:0)};'
          ) >= 0
          && index( $lock_text, 'subCLONE_SKIP($self){return1}' ) >= 0
          && index( $lock_text, 'subnew' ) < 0
          && index( $lock_text, '->{' ) < 0,
        issuedPublicationCapability => index(
            $state,
            q!{my$state=Scalar::Util::reftype($lock)eq'REF'?$$lock:undef;!
              . q{Test::Mutation::Error::raise('report-lock-invalid')unlessref$stateeq'HASH'}
              . '&&ref$state->{owner}&&Scalar::Util::refaddr($state->{owner})==Scalar::Util::refaddr($lock)'
              . '&&ref$state->{seal}&&Scalar::Util::refaddr($state->{seal})==Scalar::Util::refaddr($CAPABILITY_SEAL);'
          ) >= 0
          && index( $live_state,      'my$state=_state($lock);' ) >= 0
          && index( $authorize,       'my$state=_live_state($lock);' ) >= 0
          && index( $validate_reader, 'my$state=_live_state($lock);' ) >= 0
          && index( $release_lock,    'my$state=_state($lock);' ) >= 0,
        livePublicationCapability => index( $live_state, 'unless$state->{active}&&_handle_live($state->{handle});' ) >=
          0,
        exclusivePublicationCapability =>
          index( $authorize, q{Test::Mutation::Error::raise('report-lock-shared')unless$state->{exclusive};} ) >= 0,
        ownedPublicationDirectory        => index( $authorize, 'unless$identityeq$state->{identity};' ) >= 0,
        logicalPublicationBindingChecked => in_order(
            $stage_report,                                                  'my$logical_path=$path;',
            'if(-l$path){my$target=Test::Mutation::Tree::physical($path);', 'unlessdefined$target;$path=$target;}',
            'logical_path=>$logical_path,'
          )
          && index( $file_reports, 'logical_path=>$report->{logical_path},' ) >= 0
          && index( $publish,      'logical_path=>$output->{logical_path},' ) >= 0
          && in_order(
            $authorize,
            'my$parent=Test::Mutation::Tree::parent($entry->{logical_path});',
            'my$destination=$entry->{logical_path};',
            '$destination=Test::Mutation::Tree::physical($destination)if-l$destination;',
            'unlessdefined$destination&&$destinationeq$entry->{path};'
          )
          && index( $publication_text,
            'return{path=>$path,logical_path=>$path,name=>$path,file=>$file,observed=>$observed};' ) >= 0,
        publicationReleaseInvalidatesCapability => in_order(
            $release_lock,         'my$state=_state($lock);',
            '$state->{active}=0;', 'my$handle=delete$state->{handle};',
            'my$released=close$handle;'
        ),
        capabilityIssuerChecked => index( $publication_text, 'issuer=>$$' ) >= 0
          && index( $state, q{Test::Mutation::Error::raise('report-lock-foreign-process')unless$state->{issuer}==$$;} )
          >= 0
          && index( $authorize,       'my$state=_live_state($lock);' ) >= 0
          && index( $validate_reader, 'my$state=_live_state($lock);' ) >= 0
          && index( $release_lock,    'my$state=_state($lock);' ) >= 0,
        readerDirectoryIdentityChecked => in_order(
            $validate_reader,
            'my$state=_live_state($lock);',
            'my$identity=_directory_identity($directory,$display);',
            q{Test::Mutation::Error::raise('report-lock-mismatch',path=>$display)},
            'unless$identityeq$state->{identity};'
          )
          && count_fragment( $previous_report,
            'Test::Mutation::Report::Publication::validate_reader($lock,$directory,$directory);' ) == 2
          && count_fragment( $read_report,
            'Test::Mutation::Report::Publication::validate_reader($lock,$directory,$display);' ) == 2
          && in_order(
            $read_report,
            'Test::Mutation::Report::Publication::validate_reader($lock,$directory,$display);',
            'my$report=_read_report_file($path,$absolute);',
            'Test::Mutation::Report::Publication::validate_reader($lock,$directory,$display);'
          )
          && count_fragment( $directory_files,
            'Test::Mutation::Report::Publication::validate_reader($lock,$directory,$directory)' ) == 2,
        publicationInstallsEveryFormat => in_order(
            $publish,                                                  'formy$output(@$outputs){',
            'push@entries,',                                           'formy$entry(@entries){',
            '_rename($entry->{stage},$entry->{path},$entry->{name});', '$entry->{installed}=1;'
        ),
        publicationMarksBeforeInstall => index( $publication_text, q{my$INCOMPLETE='.test-mutation-incomplete';} ) >= 0
          && in_order(
            $publish,
            '_prepare(\@entries,\@backups);',
            '$mark=_mark(\@entries);',
            "return{outcome=>'Unchanged',primary=>\$prepared->{error}};",
            '_rename($backup->{target},$backup->{path},$backup->{name});'
          )
          && in_order(
            $mark,
            'my$parent=Test::Mutation::Tree::parent($entries->[0]{logical_path});',
            'my$path="$parent/$INCOMPLETE";',
            'my$handle=_marker($path,O_RDWR|O_CREAT);',
            'return{path=>$path,created=>1,clears=>1};'
          ),
        rollbackUnmarksAfterRestore =>
          in_order( $publish, '_rollback(\@entries,\@backups);', '_unmark($mark)if$mark->{created};' )
          && index( $rollback, 'die$errors[0]if@errors;' ) >= 0
          && index( $unmark,   'unlink$mark->{path}orTest::Mutation::Error::raise(' ) >= 0,
        commitUnmarksAfterInstall => count_fragment( $publish, '_unmark($mark)' ) == 2 && in_order(
            $publish, '$entry->{installed}=1;',
            '_unmark($mark)if$mark->{created};',
            'my$unmarked=Test::Mutation::Try::attempt_effect(sub{_unmark($mark)',
            'push@errors,$unmarked->{error}ifexists$unmarked->{error};'
        ),
        commitKeepsUnfinishedMark => index( $publication_text, 'my@FILES=qw(mutation.json mutation.html);' ) >= 0
          && in_order(
            $mark,
            'my$handle=_marker($path,O_RDWR|O_CREAT);',
            'if(!$handle){',
            'my%replaced=map{Test::Mutation::Tree::name($_->{logical_path})=>1}@$entries;',
            q{my@unreplaced=grep{!$replaced{$_}&&(-e"$parent/$_"||-l"$parent/$_")}@FILES;},
            'return{path=>$path,created=>0,clears=>@unreplaced?0:1};',
            'return{path=>$path,created=>1,clears=>1};'
          )
          && index( $publish, 'attempt_effect(sub{_unmark($mark)if$mark->{clears};return},' ) >= 0,
        reportsNeverReplaceTheMark => in_order(
            $authorize,
            '$destination=Test::Mutation::Tree::physical($destination)if-l$destination;',
            q{Test::Mutation::Error::raise('report-destination-reserved',path=>$entry->{name})}
              . 'iffc(Test::Mutation::Tree::name($destination))eqfc($INCOMPLETE);',
            '}return;}'
        ),
        lockedReadersRefuseIncompletePublication => in_order(
            $complete,                                 'validate_reader($lock,$directory,$display);',
            'return0iflstat"$directory/$INCOMPLETE";', 'return$!{ENOENT}?1:0;'
          )
          && in_order(
            $read_report,
            'Test::Mutation::Report::Publication::validate_reader($lock,$directory,$display);',
            q{Test::Mutation::Error::raise('report-publication-incomplete',path=>$display)}
              . 'unlessTest::Mutation::Report::Publication::complete($lock,$directory,$display);',
            'my$report=_read_report_file($path,$absolute);'
          )
          && in_order(
            $previous_report,
            'Test::Mutation::Report::Publication::validate_reader($lock,$directory,$directory);',
            'return{selected=>undef}unlessTest::Mutation::Report::Publication::complete($lock,$directory,$directory);',
            'formy$format(qw(json html)){'
          )
          && index( $directory_files,
            'if(@candidates&&Test::Mutation::Report::Publication::complete($lock,$directory,$directory)){' ) >= 0,
        lockedCriticalSectionsDoNotFork => $locked_critical_sections_do_not_fork,
        primaryFailureClassified => index( $publish, "return{outcome=>'Unchanged',primary=>\$prepared->{error}};" ) >=
          0 && index( $publish, "return{outcome=>'Unchanged',primary=>\$attempt->{error}};" ) >= 0,
        rollbackFailureClassified => in_order( $publish, 'ifexists$rollback->{error};',
            "return{outcome=>'Unchanged',primary=>\$attempt->{error}};" )
          && index( $publish,
            "return{outcome=>'Indeterminate',primary=>\$attempt->{error},rollback=>\$rollback->{error}}" ) >= 0,
        cleanupFailureClassified => index( $publish, "return{outcome=>'Committed',cleanup=>\$cleanup->{error}};" ) >= 0
          && $backup_removal_count == 2,
        publicationFailureContextPreserved => index( $transaction_text, 'hasoutcome=>' ) >= 0
          && index( $transaction_text, 'hasprimary=>' ) >= 0
          && index( $transaction_text, 'hasrollback=>' ) >= 0
          && index( $transaction_text, 'hasrelease=>' ) >= 0
          && in_order(
            $failure,
            'my$primary=exists$published->{primary}?$published->{primary}:$published->{cleanup};',
            'my$release=$released->{error};',
            'returnif!defined$primary&&!defined$release;',
            'if(!defined$primary){',
            'outcome=>$published->{outcome},',
            'primary=>$release',
            'Test::Mutation::Report::Publication::Failure->new(',
            'outcome=>$published->{outcome},',
            'primary=>$primary,',
            'rollback=>$published->{rollback},',
            'release=>$release'
          )
          && in_order(
            $render_failure,
            'my$failure=_failure($error->primary,$command);',
            q!Committed=>sub{returnTest::Mutation::Message::text_of('report-publication-committed')}!,
            q!Indeterminate=>sub{returnTest::Mutation::Message::text_of('report-publication-indeterminate');}!,
            q!Unchanged=>sub{returnTest::Mutation::Message::text_of('report-publication-unchanged')}!,
            'my@context=($state{$error->outcome}->());',
            '$error->rollback',
            '$error->release',
            '$failure->{text}.=joinq{},map{Test::Mutation::Message::line($_)}@context;'
          ),
        primaryFailurePrecedesReleaseFailure => in_order(
            $file_reports,
            'my$transaction=Test::Mutation::Try::attempt(',
            '$output{$format}=_stage_report(',
            'Test::Mutation::Report::Publication::stage_receipt(',
            '$public_started=1;',
            'returnTest::Mutation::Report::Publication::publish($lock,\@staged);',
            'my$published=',
            "outcome=>\$public_started?'Indeterminate':'Unchanged',primary=>\$transaction->{error}",
            'my$released=Test::Mutation::Try::attempt(sub{return_release_report_lock($lock,$directory)});',
            'my$failure=_publication_failure($published,$released);',
            'die$failureifdefined$failure;'
          )
          && in_order(
            $render_failure,    'my$failure=_failure($error->primary,$command);',
            '$error->rollback', '$error->release'
          ),
        mergeReaderUsesSharedLock => count_fragment( $read_report, '_read_report_file(' ) == 1 && in_order(
            $read_report,
            'Test::Mutation::Report::Publication::blocking_directory_lock($directory,LOCK_SH,$display)',
            'my$read=Test::Mutation::Try::attempt(',
            'my$report=_read_report_file($path,$absolute);'
        ),
        mergeReaderReleasesAfterFailure => in_order(
            $read_report,
            'my$read=Test::Mutation::Try::attempt(',
            'my$report=_read_report_file($path,$absolute);',
            'my$released=Test::Mutation::Try::attempt(sub{return_release_merge_lock($lock,$display)});',
            'my$failure=_locked_operation_failure($read->{error},$released->{error});',
            'die$failureifdefined$failure;'
        ),
        lockedReadersPreserveFailures => in_order(
            $locked_failure,
            'return$releaseif!defined$primary;',
            'return$primaryif!defined$release;',
            "return\$class->new(outcome=>'Unchanged',primary=>\$primary,release=>\$release);"
          )
          && index( $locked_operation,
            'Test::Mutation::Report::Publication::Failure->from_locked_operation($primary,$release)' ) >= 0
          && in_order(
            $previous_report,
            'my$read=Test::Mutation::Try::attempt(',
            'Test::Mutation::Report::Publication::release_lock($lock,$directory)',
            'my$failure=_locked_operation_failure($read->{error},$released->{error});',
            'die$failureifdefined$failure;'
          )
          && in_order(
            $directory_files,
            'my$read=Test::Mutation::Try::attempt(',
            'Test::Mutation::Report::Publication::release_lock($lock,$directory)',
            'Test::Mutation::Report::Publication::Failure->from_locked_operation(',
            'die$failureifdefined$failure;'
          ),
        compilerTargetCanonicalized => in_order(
            $compiler_inputs,
            'my$binding=Test::Mutation::Tree::find_root(',
            'my$path=Test::Mutation::Tree::physical($binding);',
            'returnunlessdefined$path;',
            'my$covered=grep{Test::Mutation::Tree::contains($_,$path)}@roots;',
            'nextif$covered&&grep{Test::Mutation::Tree::contains($_,$binding)}@roots;',
            'my$digest=_compiler_input_digest($run,$path);'
        ),
        compilerBindingIdentityRetained => in_order(
            $compiler_inputs,                                'my$binding=Test::Mutation::Tree::find_root(',
            'my$digest=_compiler_input_digest($run,$path);', '$inputs{$binding}=$digest;'
        ),
        pathDependencyCachedAfterRequire => in_order(
            $load_path,
            "my\$dependency=defined\$WINDOWS_PATH_FILE?\$WINDOWS_PATH_FILE:'Test/Mutation/Windows/LexicalPath.pm';",
            'require$dependency;', '$path_dependency=$dependency;'
        ),
        privatePathDependencySkipped => in_order(
            $modules, 'nextifdefined$path_dependency&&$nameeq$path_dependency;', 'my$file=_absolute($loaded);'
        ),
    );
    return join "\n", 'namespace ReportCompilerBoundaryRules',
      ( map { _boolean_rule( $_, $rule{$_} ) } sort keys %rule ),
      'end ReportCompilerBoundaryRules', q{};
}
## use critic

# A zero bound keeps a whole stream through a negative substr offset, and a leading zero makes perl read octal.
sub _byte_constant ( $source, $name ) {
    my ($value) = $source =~ /^my \$\Q$name\E\s*=\s*([1-9][0-9_]*);/m
      or die "cannot read the positive decimal bound \$$name";
    return 0 + ( $value =~ tr/_//dr );
}

# A count may be zero, and a leading zero beside other digits makes perl read octal.
sub _count_constant ( $source, $name ) {
    my ($value) = $source =~ /^my \$\Q$name\E\s*=\s*(0|[1-9][0-9_]*);/m
      or die "cannot read the decimal count \$$name";
    return 0 + ( $value =~ tr/_//dr );
}

# The TAP reader and the pool bound the bytes that each test keeps, whatever the test prints.
sub _test_buffer_rules ( $tap_source, $pool_source ) {
    my $tap  = _document($tap_source)  || die 'cannot parse the TAP reader';
    my $pool = _document($pool_source) || die 'cannot parse the pool';
    my $feed = body( $tap, 'feed' );
    return (
        tapCompleteLineBounded => index( body( $tap, '_take' ), '{if(length$line>$HELD_BYTES){$work->{overlong}=1;}' )
          == 0,
        tapReadStopsAtOverlong   => in_order( $feed, '_take($work,$line);', 'lastif$work->{overlong};' ),
        tapOverlongIgnoresInput  => index( $feed, '{return$stateif$state->{overlong};' ) == 0,
        tapUnfinishedLineBounded => body( $tap, '_bounded' ) eq
          '{return$workif!$work->{overlong}&&length$work->{rest}<=$HELD_BYTES;'
          . 'return{$work->%*,rest=>q{},block=>undef,overlong=>1};}'
          && substr( $feed, -length 'return_bounded($work);}' ) eq 'return_bounded($work);}',
        tapBlockBounded => in_order(
            body( $tap, '_continue_block' ),                                '$block->{bytes}+=$size;',
            'if($block->{bytes}>$HELD_BYTES){$work->{overlong}=1;return;}', 'push$block->{lines}->@*'
          )
          && in_order(
            body( $tap, '_read' ),
            'return_continue_block($work,$line,length$bytes)if$work->{block};',
            '$work->{block}{bytes}=length$bytesif$work->{block};'
          ),
        poolKeepsStreamTails =>
          index( body( $pool, '_consume' ), '$slot->{$name}=substr$slot->{$name}.$chunk,-$KEPT_BYTES;' ) >= 0,
        poolReadsBoundedChunks => index( body( $pool, '_take' ), 'sysread($handle,my$chunk,$CHUNK_BYTES)' ) >= 0,
        poolDigestTailBounded  => in_order(
            body( $pool, '_digest_output' ), 'length($line)>$CHUNK_BYTES',
            'if(!$complete&&!$long){$slot->{digest_tail}=$line;'
        ),
        overlongTestEndsAsOverflow => body( $pool, '_overlong' ) eq
          '{return$task->{tap_verdict}&&Test::Mutation::Tap::overlong($tap);}'
          && index( body( $pool, '_overflowed' ), '{return_overlong($task,$slot->{tap})||' ) == 0
          && index( body( $pool, '_result' ),     '||(_overlong($slot->{task},$tap)||_dropped($slot))&&' ) >= 0,
    );
}

sub self_measurement_memory_lean ( $docker_source, $measure_source, $guard_source, $tap_source, $pool_source ) {
    my ( $soft_limit, $hard_limit ) =
      $docker_source =~ /prlimit --as=([0-9]+):([0-9]+) -- perl xt\/bin\/confirm-self-measurement/;
    my $process_bytes = defined $soft_limit ? 0 + $soft_limit : 0;
    my ( $container_amount, $container_unit ) =
      $measure_source =~ /0:\)\s+task=measure\s+cpus=[0-9]+\s+memory=([0-9]+)([gGmM])\b/;
    my %factor = ( g => 1024**3, m => 1024**2 );
    my $container_bytes =
      defined $container_amount
      ? $container_amount * $factor{ lc $container_unit }
      : 0;
    my ($processors) = $measure_source =~ /0:\)\s+task=measure\s+cpus=([0-9]+)\s/;

    my $guard           = _document($guard_source) || die 'cannot parse the self-measurement memory guard';
    my $all             = compact($guard);
    my $count           = body( $guard, 'memory_counts' );
    my $reap            = body( $guard, 'reap' );
    my $stop            = body( $guard, 'stop_and_reap' );
    my $docker_compact  = $docker_source  =~ s/[\\\s]+//gr;
    my $measure_compact = $measure_source =~ s/[\\\s]+//gr;

    my %rule = (
        perProcessAddressSpaceBound => defined $soft_limit
          && defined $hard_limit
          && $soft_limit eq $hard_limit
          && $process_bytes > 0,
        aggregateMemoryBound => $container_bytes > $process_bytes && in_order(
            $measure_compact,                          '0:)task=measure',
            "memory=$container_amount$container_unit", 'set--dockerrun',
            '--memory="${memory}"--memory-swap="${memory}"'
        ),
        liveCountersObserved => in_order(
            $all,                             'my$before=memory_counts();',
            'my$pid=fork;',                   'while(1){',
            'my$waited=waitpid$pid,WNOHANG;', 'my$current=memory_counts();',
            'sleep0.25;',                     'my$after=memory_counts();'
          )
          && index( $count, 'qw(oom oom_kill)' ) >= 0,
        readFailureStopsAndReaps =>
          index( $all, 'if(!defined$current){$read_failure=1;$wait=stop_and_reap($pid);last;}' ) >= 0,
        changedCountersStopAndReap =>
          index( $all, 'if($currentne$before){$memory_failure=1;$wait=stop_and_reap($pid);last;}' ) >= 0,
        exactChildStopTarget => count_fragment( $stop, q{kill'TERM',$pid} ) == 1
          && count_fragment( $stop, q{kill'KILL',$pid} ) == 1
          && index( $stop, 'kill\'TERM\',-$pid' ) < 0
          && index( $stop, 'kill\'KILL\',-$pid' ) < 0,
        boundedStopEscalation => in_order(
            $stop, q{kill'TERM',},
            'clock_gettime(CLOCK_MONOTONIC)+1',
            'while(clock_gettime(CLOCK_MONOTONIC)<$deadline)',
            'waitpid$pid,WNOHANG', 'sleep0.05', q{kill'KILL',$pid}
        ),
        terminalReapRequired => index( $stop, 'returnreap($pid);' ) >= 0
          && in_order( $reap, 'waitpid$pid,0', 'return$?if$waited==$pid' ),
        reportRequiresMemoryCheck => in_order(
            $docker_compact,                   'memory_checked=$(perlxt/bin/run-with-memory-check"$events"',
            'if["$memory_checked"=checked]&&', 'catmutation-report/mutation.json;'
          )
          && count_fragment( $docker_compact, 'catmutation-report/mutation.json' ) == 1
          && scalar(
            $docker_compact =~ m{if\["\$memory_checked"=checked\]&&[^;]*;thencatmutation-report/mutation\.json;fi;}
          ),
        _test_buffer_rules( $tap_source, $pool_source ),
    );
    return join "\n", 'namespace SelfMeasurementMemoryRules',
      "def processAddressSpaceBytes : Nat := $process_bytes",
      "def containerMemoryBytes : Nat := $container_bytes",
      'def measureProcessors : Nat := ' . ( defined $processors ? 0 + $processors : 0 ),
      'def tapHeldBytes : Nat := ' . _byte_constant( $tap_source, 'HELD_BYTES' ),
      'def poolKeptBytes : Nat := ' . _byte_constant( $pool_source, 'KEPT_BYTES' ),
      'def poolChunkBytes : Nat := ' . _byte_constant( $pool_source, 'CHUNK_BYTES' ),
      ( map { _boolean_rule( $_, $rule{$_} ) } sort keys %rule ),
      'end SelfMeasurementMemoryRules', q{};
}

# The literal seconds of a constant as whole milliseconds, so the proof compares exact numbers.
sub _millisecond_constant ( $source, $name ) {
    my ( $whole, $fraction ) = $source =~ /^my \$\Q$name\E\s*=\s*([0-9]+)(?:[.]([0-9]{1,3}))?;/m;
    return 0 unless defined $whole;
    return 1000 * $whole + ( defined $fraction ? substr( $fraction . '000', 0, 3 ) : 0 );
}

sub _first_capture ( $text, $pattern ) {
    my ($value) = $text =~ $pattern;
    return $value;
}

# The milliseconds of a sum of named constants, and none for any other expression.
sub _millisecond_sum ( $source, $expression ) {
    return 0 unless defined $expression && $expression =~ /\A\$[A-Z_]+(?:[+]\$[A-Z_]+)*\z/;
    my $total = 0;
    $total += _millisecond_constant( $source, substr $_, 1 ) for split /[+]/, $expression;
    return $total;
}

# Each wait of the driver and the pool lasts as long as the wait inside it and a relay margin.
# A startup that fails before the driver sends START released no command, and the pool retries it a bounded number of times.
sub posix_deadlines_lean ( $posix_source, $pool_source ) {
    my $posix = _document($posix_source) || die 'cannot parse the POSIX supervisor';
    my $pool  = _document($pool_source)  || die 'cannot parse the pool';
    my $spawn = body( $pool, '_spawn' );
    my $await =
        '{my$clock=$pool->{clock};my$until=$clock->now+$seconds;while(@running){my$now=$clock->now;'
      . 'lastif$now>=$until;my$signals=IO::Select->new($pool->{wake},map{$_->{handles}{control}}@running);'
      . '_take($pool,$_)for$clock->wait_for($signals,$until-$now)->@*;@running=grep{!$_->{collecting}}@running;}'
      . 'return@running;}';
    my $end_all_force = _first_capture( body( $pool, '_end_all' ),
        qr/;Test::Mutation::Pool::Posix::request\(\$_->\{process\},'K'\)for\@running;_collect\(\$pool,\$_\)for_await_frames\(\$pool,([^,;]+),\@running\);/
    );
    $end_all_force = undef if body( $pool, '_await_frames' ) ne $await;
    my %posix_wait = (
        driverReadyMillis =>
          _first_capture( body( $posix, '_ready' ), qr/\A\{my\$reply=_frame_before\(\$channel,\$clock,([^;]+)\);/ ),
        custodianReadyMillis =>
          _first_capture( body( $posix, '_guard_startup_frame' ), qr/\A\{my\$until=\$clock->now\+([^;]+);/ ),
        abortMillis => _first_capture(
            body( $posix, '_abort_startup' ),
            qr/;my\$until=\$clock->now\+([^;]+);return_reap_supervisor\(\$process->\{pid\},\$process->\{channel\},\$clock,\$until\);\}\z/
        ),
        expiryMillis => _first_capture(
            body( $posix, '_expire_supervisor' ),
            qr/;my\$until=\$cleanup_clock->now\+([^;]+);while\(1\)\{/
        ),
        sessionStopMillis => _first_capture(
            body( $posix, '_guard_driver_request' ),
            qr/_send\(\$session,'K'\);IO::Select->new\(\$session\)->can_read\(([^;()]+)\);my\$stopped=_stop_session_supervisor\(\$pid\);/
        ),
        descendantCleanupMillis => _first_capture(
            body( $posix, '_reap_adopted' ),
            qr/\A\{local\$SIG\{CHLD\}='DEFAULT';my\$until=\$clock->now\+([^;]+);while\(1\)\{/
        ),
    );
    my %pool_wait = (
        endAllForceMillis    => $end_all_force,
        superviseForceMillis => _first_capture(
            body( $pool, '_supervise' ),
            qr/\}elsif\(\$now>=\$slot->\{killed\}\+([^)]+)\)\{_collect\(\$pool,\$slot\);\}return;\}\z/
        ),
    );
    my $start =
        q[_partition_driver($worker,$streams);_ready($host,$clock);]
      . q[_send($host,'S')orTest::Mutation::Error::raise('process-unstartable',reason=>"$!");]
      . q[return{pid=>$pid,channel=>$host,guarded=>1};}];
    my $attempt =
        'my$started=Test::Mutation::Try::attempt(sub{returnTest::Mutation::Pool::Posix::start('
      . 'sub{return_exec_child($task,@writers)},\@controllers,\@writers);});'
      . 'return_started($task,$started->{value},$now,\%pipe)unlessexists$started->{error};';
    my %rule = (
        custodianRepliesAtDeadline =>
          index( body( $posix, '_guard_startup_frame' ), 'if($remaining<=0){_reply($driver,0,0,Errno::ETIMEDOUT());' )
          >= 0,
        startSendsStartLast => index( body( $posix, 'start' ), $start ) >= 0,
        retryWrapsOnlyStart => index( $spawn,                  $attempt ) >= 0
          && body( $pool, '_unstarted' ) eq
          q[{returnScalar::Util::blessed($error)&&$error->isa('Test::Mutation::Error')&&$error->ideq'process-unstartable';}],
        retryBounded => in_order( $spawn, 'my$failures=0;while(1){',
            'die$started->{error}if!_unstarted($started->{error})||++$failures>=$STARTUP_ATTEMPTS;' )
          && count_fragment( $spawn, '$failures' ) == 2,
    );
    return join "\n", 'namespace PosixDeadlineRules',
      'def relayMillis : Nat := ' . _millisecond_constant( $posix_source, 'RELAY_SECONDS' ),
      ( map { "def $_ : Nat := " . _millisecond_sum( $posix_source, $posix_wait{$_} ) } sort keys %posix_wait ),
      ( map { "def $_ : Nat := " . _millisecond_sum( $pool_source,  $pool_wait{$_} ) } sort keys %pool_wait ),
      'def startupAttempts : Nat := ' . _count_constant( $pool_source, 'STARTUP_ATTEMPTS' ),
      ( map { _boolean_rule( $_, $rule{$_} ) } sort keys %rule ),
      'end PosixDeadlineRules', q{};
}

my $GATE_PASSES  = q[)if$lower<$floor;return_decision('measured','success');}];
my $BOUND_COUNTS = 'my($detected,$timeouts)=($side{detected},$counts->{Timeout});';

# A statement ahead of an early outcome can return first, so the binding reads the whole body.
my $EARLY_OUTCOMES = join q{}, '{my$signal=$result->interrupted;',
  q[return_decision('interrupted',$signal,Test::Mutation::Message::text_of('interrupted',signal=>$signal))],
  'ifdefined$signal;my$failed=scalar$result->baseline_failures->@*;',
  q[return_decision('baseline-failed','baseline-failed',],
  q[Test::Mutation::Message::text_of('baseline-failed',failed=>$failed))if$failed;],
  'if(my$invalid=$result->invalid_entry){my$mutant=$invalid->{mutant};',
  q[return_decision('invalid-mutant','internal',],
  q[Test::Mutation::Message::text_of('invalid-mutant',id=>$mutant->id,path=>$mutant->path));}],
  'return_inconclusive()if$result->cache_mismatch||$result->problems->@*;return;}';

sub outcome_lean ( $outcome_source, $merge_source, $status_source ) {
    my $outcome        = _document($outcome_source) || die 'cannot parse the outcome module';
    my $merge          = _document($merge_source)   || die 'cannot parse the merge module';
    my $early          = body( $outcome, '_early_outcome' );
    my $measured       = body( $outcome, '_measured' );
    my $bounds         = body( $outcome, '_bounds' );
    my $common         = body( $merge,   '_common_floor' );
    my ($timeout_role) = ( $status_source =~ s/\s+//gr ) =~ /\['Timeout','\w+','timeout','Timeout','(\w+)',/;

    my %rule = (
        earlyOutcomesFirst => body( $outcome, 'of' ) eq
          '{return_early_outcome($result)||_measured($result,$floor,$result->tally);}'
          && index( body( $outcome, 'assessment' ),
            'my$outcome=_early_outcome($result)||_measured($result,$floor,$tally);' ) >= 0,
        earlyOutcomesStopTheRun  => $early eq $EARLY_OUTCOMES,
        incompleteIsInconclusive => in_order(
            $measured,
            'my$incomplete=grep{$_->incomplete&&$counts->{$_->name}}Test::Mutation::Status::rows()->@*;',
            'return_inconclusive()if$incomplete||!defined$score&&$counts->{Timeout};'
        ),
        boundsCountEachTimeoutOnce => ( $timeout_role // q{} ) eq 'outside' && in_order(
            $bounds,
            q{$side{$row->role}+=$counts->{$row->name}if$row->rolene} . q{'outside';},
            'my$measured=$detected+$side{undetected}+$timeouts;',
            'my$percent=sub($part){return100*$part/$measured};'
        ),
        lowerCountsTimeoutsUndetected => in_order( $bounds, $BOUND_COUNTS, 'return($percent->($detected),' ),
        upperCountsTimeoutsDetected   => in_order( $bounds, $BOUND_COUNTS, ',$percent->($detected+$timeouts));}' ),
        failureReadsUpperBound        => in_order(
            $measured,                                   'my($lower,$upper)=_bounds($counts);',
            q{return_decision('measured','below-gate',}, ')if$upper<$floor;'
        ),
        undecidedReadsLowerBound => in_order(
            $measured,                                         ')if$upper<$floor;',
            q{return_decision('inconclusive','inconclusive',}, q{'gate-undecided',},
            ')if$lower<$floor;'
          )
          && substr( $measured, -length $GATE_PASSES ) eq $GATE_PASSES,
        mergeRefusesOtherFloor =>
          index( body( $merge, 'merge' ), 'my@results=map{$_->{result}}@parts;$floor//=_common_floor(@parts);' ) >= 0
          && in_order(
            $common,
            'my$floor=$first->{result}->min_score;',
            'formy$part(@rest){my$other=$part->{result}->min_score;',
            q{nextif($shown->($other)eq$shown->($floor));Test::Mutation::Error::raise('merge-other-floor',},
            'return$floor;}'
          ),
    );
    return join "\n", 'namespace OutcomeRules', ( map { _boolean_rule( $_, $rule{$_} ) } sort keys %rule ),
      'end OutcomeRules', q{};
}

# The sorted words of a table that maps each word of one qw list to a true value.
sub _word_table ( $document, $name ) {
    my @tables = grep { index( compact($_), "my$name=" ) == 0 } @{ $document->find('PPI::Statement::Variable') || [] };
    die "expected one table $name" unless @tables == 1;
    my @words = grep { $_->isa('PPI::Token::QuoteLike::Words') } $tables[0]->tokens;
    die "expected the table $name to map one word list"
      unless @words == 1 && compact( $tables[0] ) eq "my$name=map{\$_=>1}" . $words[0]->content . ';';
    my @sorted = sort $words[0]->literal;
    return @sorted;
}

sub _lean_strings (@strings) {
    return '[' . join( ', ', map { '"' . s/(["\\])/\\$1/gr . '"' } @strings ) . ']';
}

sub pattern_flag_lean ( $flags_source, $syntax_source, $catalog_source ) {
    my $flags   = _document($flags_source)   || die 'cannot parse the pattern flag rule';
    my $syntax  = _document($syntax_source)  || die 'cannot parse the syntax analysis';
    my $catalog = _document($catalog_source) || die 'cannot parse the mutator catalog';
    my %table   = (
        lineReaders        => '%LINE_READER',
        anyReaders         => '%ANY_READER',
        classes            => '%CLASS',
        assertions         => '%ASSERTION',
        arrangingTokens    => '%ARRANGING_TOKEN',
        arrangingGroups    => '%ARRANGING_GROUP',
        arrangingOperators => '%ARRANGING_OPERATOR',
        arrangingControls  => '%ARRANGING_CONTROL',
    );
    my @readers = grep { compact($_) eq 'my%READER=(m=>\%LINE_READER,s=>\%ANY_READER);' }
      @{ $flags->find('PPI::Statement::Variable') || [] };
    my %rule = (
        readersByFlag          => @readers == 1,
        unreadChecksEveryToken => body( $flags, 'unread' ) eq
          q[{my$pattern=$regex->regular_expressionorreturn{};return{}if_escapes_a_delimiter($pattern);]
          . q[my%unread=(m=>1,s=>1);formy$token($pattern->tokens){my$spelling=_spelling($token);]
          . q[return{}if!defined$spelling;formy$flag(keys%unread){$unread{$flag}=0if$READER{$flag}{$spelling};}}]
          . q[return{map{$_=>1}grep{$unread{$_}}keys%unread};}],
        escapedDelimiterReadsEveryFlag => body( $flags, '_escapes_a_delimiter' ) eq
          q[{my$text=$pattern->content;my%delimiter=map{$_=>1}grep{$_ne'/'}substr($text,0,1),substr($text,-1);]
          . q[my@escaped=substr($text,1,-1)=~/\\\\(.)/gs;returnscalargrep{$delimiter{$_}}@escaped;}],
        spellingsComeFromTheTables => body( $flags, '_spelling' ) eq q[{my$content=$token->content;]
          . q[return$contentif$token->isa('PPIx::Regexp::Token::CharClass::Simple')&&$CLASS{$content};]
          . q[return$contentif$token->isa('PPIx::Regexp::Token::Assertion')&&$ASSERTION{$content};]
          . q[returnq{}if$token->isa('PPIx::Regexp::Token::Literal');]
          . q[returnq{}if$token->isa('PPIx::Regexp::Token::CharClass::POSIX');]
          . q[returnq{}ifgrep{$token->isa("PPIx::Regexp::Token::$_")}keys%ARRANGING_TOKEN;]
          . q[returnq{}ifgrep{$token->isa("PPIx::Regexp::Token::GroupType::$_")}keys%ARRANGING_GROUP;]
          . q[returnq{}if$token->isa('PPIx::Regexp::Token::Operator')&&$ARRANGING_OPERATOR{$content};]
          . q[returnq{}if$token->isa('PPIx::Regexp::Token::Control')&&$ARRANGING_CONTROL{$content};]
          . q[returnq{}if_keeps_line_flags($token);return;}],
        lineFlagModifierReadsEveryFlag => body( $flags, '_keeps_line_flags' ) eq
          q[{return0if!$token->isa('PPIx::Regexp::Token::GroupType::Modifier')]
          . q[&&!$token->isa('PPIx::Regexp::Token::Modifier');return$token->content=~/[ms^]/?0:1;}],
        regexpObjectsKeepFlags => body( $syntax, '_unread_flags' ) eq
          q[{return{}if$token->isa('PPI::Token::QuoteLike::Regexp');]
          . q[returnTest::Mutation::Syntax::PatternFlags::unread($regex);}],
        flagFactFollowsTheRule => index( body( $syntax, '_regex_sites' ),
            q[if($roleeq'flag'){_regex_flags($context,$token,$scope,$text,$from,_unread_flags($token,$regex));}] ) >= 0
          && body( $syntax, '_regex_flags' ) eq
          q[{while($text=~/([imsg])/g){nextif$1eq'g'&&!$token->isa('PPI::Token::Regexp::Substitute');]
          . q[my$at=$from+$-[0];_add($context,kind=>'regex',role=>'flag',start=>$at,end=>$at+1,scope=>$scope,]
          . q[$unread->{$1}?(facts=>{unread=>1}):());}return;}],
        unreadFlagYieldsNoMutant => index(
            body( $catalog, '_regex_flag' ),
            q[{returnif$site->kindne'regex';my$text=$site->text;returnif$site->facts->{unread};]
              . q[return{replacement=>q{},description=>"removed the flag $text"}if$site->roleeq'flag';]
        ) == 0,
    );
    return join "\n", 'namespace PatternFlagRules',
      ( map { "def $_ : List String := " . _lean_strings( _word_table( $flags, $table{$_} ) ) } sort keys %table ),
      ( map { _boolean_rule( $_, $rule{$_} ) } sort keys %rule ),
      'end PatternFlagRules', q{};
}

# The anonymous subroutine that the table of record handlers maps one kind to.
sub _record_handler ( $document, $kind ) {
    my @tables =
      grep { index( compact($_), 'my%APPLY=(' ) == 0 } @{ $document->find('PPI::Statement::Variable') || [] };
    my @lists   = @tables == 1  ? grep { $_->isa('PPI::Structure::List') } $tables[0]->schildren : ();
    my @entries = @lists == 1   ? $lists[0]->schildren                                           : ();
    my @parts   = @entries == 1 ? $entries[0]->schildren                                         : ();
    my @at = grep { $parts[$_]->content eq $kind && $parts[ $_ + 1 ] && $parts[ $_ + 1 ]->content eq '=>' } keys @parts;
    return unless @at == 1;
    my ( $word, $signature, $block, $next ) = @parts[ $at[0] + 2 .. $at[0] + 5 ];
    return if !$word      || $word->content ne 'sub';
    return if !$signature || !$signature->isa('PPI::Structure::List');
    return if !$block     || !$block->isa('PPI::Structure::Block');
    return if $next && $next->content ne q{,};
    return ( $word, $signature, $block );
}

sub coverage_record_lean ($record_source) {
    my $record  = _document($record_source) || die 'cannot parse the record module';
    my $parse   = subroutine( $record, 'parse' );
    my $served  = subroutine( $record, '_served' );
    my %handler = map { $_ => [ _record_handler( $record, $_ ) ] } qw(hit seen blind);
    my $handler = sub ($kind) {
        join q{}, map { compact($_) } $handler{$kind}->@*;
    };
    my ( $declaration, $loop, $return, @more ) = map { compact($_) } $parse->block->schildren;
    my ($table) = ( $declaration // q{} ) =~ /\Amy%record=\(([^;]*)\);\z/;
    my @bound   = map { $_->isa('PPI::Token') ? $_ : $_->tokens } $parse, $served, map { $_->@* } values %handler;
    my %bound   = map { Scalar::Util::refaddr($_) => 1 } @bound;
    my $rest    = join q{},
      map { $_->content } grep { $_->significant && !$bound{ Scalar::Util::refaddr($_) } } $record->tokens;

    # PPI reads a signature as one token with its spaces, so the head of a declaration drops every space.
    my $head = sub ($declaration) { ( compact($declaration) =~ s/\s+//gr ) =~ s/\{.*\z//sr };
    my %rule = (
        oneRecordForAllStreams => $head->($parse) eq 'subparse($texts,$targets)'
          && !@more
          && defined $table
          && index( ",$table,", ',served=>{},' ) >= 0
          && count_fragment( $table, 'served' ) == 1
          && index( $table, 'hits' ) < 0
          && ( $loop // q{} ) eq
          q[formy$text(map{_interpreter_streams($_)}$texts->@*){my(%missing,%compiled);my$traced=0;]
          . q[formy$line(split/\n/,$text){my($kind,$path,$value)=split/\t/,$line,3;nextif!defined$kind;]
          . q[my$apply=$APPLY{$kind};if(!$apply){push$record{errors}->@*,"unknown record kind $kind";next;}]
          . q[if(!defined$path||!length$path){push$record{errors}->@*,"missing field for record kind $kind";next;}]
          . q[if($kindeq'blind'&&$path=~/\A[0-9]+\z/){if(!defined$targets->[$path]){]
          . q[push$record{errors}->@*,"unknown target index $path";next;}$path=$targets->[$path];}]
          . q[my$stage=$value//q{};if($kindeq'seen'&&$stageeq'unresolved'){$missing{$path}=1;next;}]
          . q[if($kindeq'seen'&&$stageeq'unresolved-at-exit'){$record{unresolved}{$path}=1if$missing{$path};next;}]
          . q[nextif$kindeq'blind'&&$stageeq'loaded-at-exit'&&$compiled{$path};]
          . q[$compiled{$path}=1if$kindeq'seen'&&!length$stage;$apply->(\%record,\$traced,$path,$stage);}}]
          && ( $return // q{} ) eq 'return\%record;',
        servedKeepsHits => $head->($served) eq 'sub_served($record,$path)'
          && compact( $served->block ) eq q[{my$served=$record->{served};]
          . q[$served->{$path}={traced=>1,hits=>{}}if!exists$served->{$path};return$served->{$path};}],
        hitAddsItsLine => $handler->('hit') eq q[sub($record,$traced,$path,$value){]
          . q[if($value!~/\A[1-9][0-9]*\z/){push$record->{errors}->@*,"$path: invalid hit line";return;}]
          . q[_served($record,$path)->{hits}{$value}=1;return;}] && count_fragment( compact($record), 'APPLY' ) == 2,
        onlyHitWritesHits => $handler->('seen') eq q[sub($record,$trace,$path,$value){my$file=_served($record,$path);]
          . q[$file->{traced}=0if!${$trace};if(!length$value){$record->{compiled}{$path}=1;}]
          . q[elsif($valueeq'failed'){$record->{load_failed}{$path}=1;}]
          . q[elsif($valuene'opened'){push$record->{errors}->@*,"$path: unknown load stage $value";}return;}]
          && $handler->('blind') eq q[sub($record,$trace,$path,$value){_served($record,$path)->{traced}=0;]
          . q[$record->{compiled}{$path}=1;return;}]
          && ( $rest =~ s/_served\(//gr ) !~ /served|hits/,
    );
    return join "\n", 'namespace CoverageRecordRules', ( map { _boolean_rule( $_, $rule{$_} ) } sort keys %rule ),
      'end CoverageRecordRules', q{};
}

# The digest of the reviewed text of each subroutine that the job progress model relies on, by the input that declares it.
# A rule reads some statements of a subroutine, and another statement of that subroutine could change what they do.
# After an edit, read the rules of the subroutine again and record the digest that `xt/proof-rules.t` reports.
# The model assumes that `coalesce` gives one result for each task of a job, and no rule reads that subroutine.
my %JOB_REVIEWED = (
    runner => {
        _after_code                     => '319c82b8feaaf6ac85158878939029b8eed182359b29998b8f54094d210881b1',
        _after_syntax                   => '8dd95d0cb6ce98902c420bf07275d40735fffa3660a3d04374ecbecb6c111389',
        _after_task                     => 'c67ea25b166df179ef9d3a97a340cd3c285772c90f8971aeebbe3149df7cac08',
        _after_test                     => '5ec862d3b728528c4323e45089a6a3327e5031da1b1b411fadb73d3754958881',
        _check_load                     => '681505fb21eb45e6b733a543a60fceb976ca3ed9c2f77da11009975efb8559dd',
        _compile_task                   => '71ae0cc2485228b77af2494c25b4626f98db61ec3b300761f159e45fad0996cd',
        _compiler_inputs                => '448501f902aca5e560adbdb82a261d88e2668be6d2182f78154efc09af4fddec',
        _confirmation_transition        => 'b0418c1c4023f1a8d774b809a9c0fbd9dbd34db67495cf5b707538ad64ed3820',
        _control_copy                   => 'e5249a5923a7bf214353e771bbef0641a33b3fa80c56721b1fe178b42267f51c',
        _discard_detector               => '27f980a957d865871aaf6ccf5d106c4f079e4110060d111e3b4258dde74f1571',
        _encode_read_operands           => '70118416fdf30f77eaee8295e468e5de2dd840aca878cb4dbf9eb7d7aed304b7',
        _execute_jobs                   => '50e00bf1e88a95ce2be24fc71729ebc090c3c1fa7d430b9416d963d366b6d94f',
        _fresh_job                      => 'ad490cc8d58accea726debd5cdbfd3acc5954ab47cfff8f87d2abd1b885f8bcb',
        _loaded_read_operands           => 'ed1cfd93609f268ffd5eb5d7c472aae1e6fd175af0c02b83ac381cd03f3d1f33',
        _measurement_jobs               => '552ac45f555e2e7094795eed5491acce156ff2d5f39a2ce443e63981a9258bf8',
        _new_copy                       => '772fb81bd7602ec8696f9a4799fd488755a5f6ff17c44129550ee6374b0b84a9',
        _next_code                      => '259fb6e77b19a58d5765ee171954d45967b3e1f8ebf97cd3e28891549eac474e',
        _next_test                      => '7d52d7d1bfbe998fb8eb737e69dba1b6f3f7da23ea8129966a0b160e4615a5d9',
        _observation_release_transition => 'aacfda8a3a5a030029383c09160651ae6141717d9904f0ccebadf467fc38d76b',
        _publish_finished               => 'a6f916327c1126fa4f9c51f50eb58896899b50e83b8983362dcda60cd4d82486',
        _record_observation             => '48934dc359f6932d1867af918c67a89661198f908851cd1adf628954ad292fac',
        _remember_compiler_inputs       => '2d58b6c94a1fdad4cec45a18dbad1d1e7cb681c70a5e7297c4cdd2b00bb60e17',
        _save_observation               => '53d33f3e2cba55d4803e22ae2982040728df01849ab5dbe30c1b33062f236d6d',
        _scheduled_result               => 'cddb59b8e701cd26865a06ccdcf02fac9eb69e2172dfd1d038808bc3b7d832d2',
        _start_job                      => '613d53ce4c29a0de858f5f6174cb7151ef9867f1fe689f5fee43aa092d795fbc',
        _take_ready                     => 'd9ce69e2d5688536515afb502427475e165642ff01b5d6d95746ddbbda32e13f',
        _test_task                      => '191a2bd10f233fe3d7de67b407ddc6b1cac608cf9cd814be766c4b6824d5ed10',
        _unmodified                     => '18400be8f80fc81987f2ebe5afcf7c04262435039a74ffec8f688d0ae2801940',
        _verified_reference             => '251706881598bfee201895e1b40a2178874b8e4524bd9122a3ef85c238ac9666',
        _verify_read                    => '1ac71917ea92596a2a71ddaad0847414dc2ecc9a6b474bd552cf30d1bdeddc88',
    },
    pool => {
        _flush       => '0961367ef0714e62e88c471cda1ef6bd805bf0da657316858b8939c00411f20e',
        _idle_action => '196e6f64f12c20c2f74e98dc28f1957c637160e31ba6597ac5fd91b4f2c30994',
        _result      => '69d33f78f9243a1edc19abf54c6bc11099a7a25c63b2f6c6b0048e614cc89ca7',
        _start       => 'adcaaef40dc6eb79f6d82dbb5a0a6d90cd380813a7eecdb286e9696378865d7b',
        run          => 'f15b7e8cf68bacb9586a7e6239c3ce3652f75ff32b6b0e4ecef88fd3dd9160b6',
    },
    store  => { checkpoints => '8d48e2e1f6498e5442549f402ef57b17f709deace3ffac888f15eb2457c36929' },
    once   => { coalesce    => '0325d5a3b7a3e74281e641344141f96d66b5afd70053e0d387d3da68ff33b127' },
    syntax => {
        _known_phase_statement => 'b29116ec0530a85966bad732f281f1ccd0470c32d1be5139e9633d3b471f9952',
        compile_reads          => 'f0905aa3418b6846e56030600aac319f6a6eb67a488404c041ff702898fc3f71',
    },
    attribution => { compilation => '46d5a9834a2ed142b03b72d5a89ac9531884b998fc6b3a8279084106a74b4800' },
);

# PPI keeps the lines of a here-document beside its token, so the text of that token takes them from there.
sub _token_text ($token) {
    return ( $token->content, $token->isa('PPI::Token::HereDoc') ? $token->heredoc : () );
}

# The significant tokens of a whole declaration, each apart from the next, so two sequences of tokens never share a text.
# Each module turns signatures on, so PPI reads the signature of a declaration as tokens too.
sub _declaration ( $document, $name ) {
    return join "\0", map { _token_text($_) } grep { $_->significant } subroutine( $document, $name )->tokens;
}

# The digest of each subroutine that the job progress model relies on, as the sources declare it.
sub job_subroutine_digests (%source) {
    my %found;
    for my $input ( sort keys %JOB_REVIEWED ) {
        my $document = defined $source{$input} && _document( $source{$input} ) || die "cannot parse the $input";
        $found{$input}{$_} = Digest::SHA::sha256_hex( _declaration( $document, $_ ) )
          for keys $JOB_REVIEWED{$input}->%*;
    }
    return \%found;
}

# The digests that the review of the job progress rules recorded.
sub job_reviewed_digests () {
    return { map { $_ => { $JOB_REVIEWED{$_}->%* } } keys %JOB_REVIEWED };
}

sub _job_text_is_reviewed (%source) {
    my $found = job_subroutine_digests(%source);
    for my $input ( keys %JOB_REVIEWED ) {
        return 0 if grep { $found->{$input}{$_} ne $JOB_REVIEWED{$input}{$_} } keys $JOB_REVIEWED{$input}->%*;
    }
    return 1;
}

# The body of each reviewed subroutine of one input, so a rule reads no subroutine without a recorded digest.
sub _job_bodies ( $document, $input ) {
    return { map { $_ => body( $document, $_ ) } keys $JOB_REVIEWED{$input}->%* };
}

# Each task that a job issues comes from one of these calls, and each named subroutine holds that many of them.
# The baseline and control runs of `_unmodified` start one task for each test of a fixed list.
# Each step that handles the result of a task is called from the named subroutines alone.
my %JOB_EDGES = (
    '_next_test(' => { _start_job => 1, _scheduled_result => 2, _after_task => 2, _after_test => 1, _verify_read => 1 },
    '_next_code(' => { _start_job => 1, _after_task       => 1 },
    '_compile_task('     => { _next_code => 2, _check_load => 2, _after_syntax => 1, _remember_compiler_inputs => 1 },
    '_verify_read('      => { _check_load         => 1, _after_syntax     => 1 },
    '_test_task('        => { _next_test          => 1, _unmodified       => 1 },
    '_launch('           => { _test_task          => 1, _compile_task     => 1 },
    '_discard_detector(' => { _record_observation => 1, _scheduled_result => 1 },
    '_fresh_job('        => { _discard_detector   => 1, _measurement_jobs => 1 },
    '_start_job('                => { _execute_jobs     => 1 },
    '_scheduled_result('         => { _execute_jobs     => 1 },
    '_after_task('               => { _scheduled_result => 2 },
    '_after_test('               => { _after_task       => 1 },
    '_after_syntax('             => { _after_task       => 1 },
    '_after_code('               => { _after_task       => 1 },
    '_check_load('               => { _after_test       => 1 },
    '_record_observation('       => { _after_task       => 1 },
    '_confirmation_transition('  => { _after_task       => 1 },
    '_remember_compiler_inputs(' => { _after_task       => 1 },
);

# The arguments that each step of a job names, in the order of its callers.
my %JOB_HEAD = (
    _start_job                      => 'sub_start_job($run,$job,$baseline)',
    _scheduled_result               => 'sub_scheduled_result($run,$baseline,$schedule,$task,$result)',
    _after_task                     => 'sub_after_task($run,$baseline,$task,$result)',
    _after_test                     => 'sub_after_test($run,$baseline,$task,$result)',
    _after_syntax                   => 'sub_after_syntax($run,$baseline,$task,$result)',
    _after_code                     => 'sub_after_code($run,$task,$result)',
    _check_load                     => 'sub_check_load($run,$baseline,$job)',
    _verify_read                    => 'sub_verify_read($run,$baseline,$job)',
    _next_test                      => 'sub_next_test($run,$job,$baseline)',
    _next_code                      => 'sub_next_code($run,$job)',
    _record_observation             => 'sub_record_observation($run,$job)',
    _observation_release_transition => 'sub_observation_release_transition($job)',
    _confirmation_transition        => 'sub_confirmation_transition($explicit,$first,$trial)',
    _discard_detector               => 'sub_discard_detector($run,$job)',
    _fresh_job                      => 'sub_fresh_job($mutant,$tests,$duration=0)',
    _remember_compiler_inputs       => 'sub_remember_compiler_inputs($run,$job,$task,$result)',
    _compile_task                   => 'sub_compile_task($run,$job,$kind,$file,$switch)',
    _test_task                      => 'sub_test_task($run,%arg)',
);

# A rule of the job progress model holds when each of its checks holds.
my %JOB_CHECK = (
    in_order => \&in_order,
    contains => sub ( $text, $fragment ) { index( $text, $fragment ) >= 0 },
    starts   => sub ( $text, $fragment ) { index( $text, $fragment ) == 0 },
    ends     => sub ( $text, $fragment ) { substr( $text, -length $fragment ) eq $fragment },
    lacks    => sub ( $text, $fragment ) { index( $text, $fragment ) < 0 },
    count    => sub ( $text, $fragment, $times ) { count_fragment( $text, $fragment ) == $times },
    equals   => sub ( $text, $expected ) { $text eq $expected },
);

sub _job_rule_holds (@checks) {
    return !grep { my ( $kind, @argument ) = @$_; !$JOB_CHECK{$kind}->(@argument) } @checks;
}

sub _job_edges_are_known ( $all, $body ) {
    for my $call ( sort keys %JOB_EDGES ) {
        my $calls = $JOB_EDGES{$call};

        # The whole module also holds the declaration of each called subroutine.
        return 0 if count_fragment( $all, $call ) != 1 + List::Util::sum( values %$calls );
        for my $name ( sort keys %$calls ) {
            return 0 if count_fragment( $body->{$name}, $call ) != $calls->{$name};
        }
    }

    # A repeat that `_next_test` declines ends its step, and no other return of the read check precedes its mark.
    my $guarded = q[my$repeat=_next_test($run,$job,$baseline)orreturn;];
    return
         index( $body->{_scheduled_result}, $guarded ) >= 0
      && index( $body->{_verify_read}, $guarded ) >= 0
      && count_fragment( $body->{_verify_read}, 'return' ) == 4;
}

# The rule of each test repeat reads its condition, the mark that spends it, and every writer of the mark.
# Each rule also reads the definitions that carry the mark from the task that ends to the task that starts.
sub _job_test_rules ( $all, $body ) {
    return (
        isolatedRepeatRunsOnce => [
            [
                in_order => $body->{_scheduled_result},
                q[if($payload->{isolated}){],
                q[elsif($payload->{overlapped}&&!$result->{passed}&&!$result->{overflowed}){my$job=$payload->{job};],
                q[my$repeat=_next_test($run,$job,$baseline)orreturn;$repeat->{payload}{isolated}=1;],
                q[return$repeat;}]
            ],
            [ count => $all, q[{isolated}=], 1 ],

            # `_take_ready` holds every other mention of the mark, and its own rule reads that subroutine whole.
            [ count => $all, q[{isolated}], 2 + count_fragment( $body->{_take_ready}, q[{isolated}] ) ],
        ],
        controlRepeatRunsOnce => [
            [
                in_order => $body->{_after_test},
                q[my$test=$payload->{test};my$proof=$run->{controls}{$test}||=_verified_reference($run,$baseline,$test);],
                q[elsif(defined$proof->{root}&&(!defined$job->{starting_tree}||$job->{starting_tree}ne$proof->{root})){]
                  . q[_release($run,$job);returnifdefined$job->{restore_error};$run->{stats}{verifications}++;]
                  . q[$job->{starting_tree}=$proof->{root};delete$job->{spec};return_next_test($run,$job,$baseline);}]
            ],
            [
                in_order => $body->{_next_test},
                q[my$test=defined$job->{detector}?$job->{detector}:$job->{tests}[$job->{index}];],
                q[my$proof=$run->{controls}{$test};my$reference=$proof&&$proof->{root}?$proof->{root}:$run->{root};],
                q[$job->{starting_tree}=$reference;]
            ],
            [ count => $all, q[{controls}{],      2 ],
            [ count => $all, q[{starting_tree}=], 2 ],
            [ count => $all, q[{starting_tree}],  5 ],

            # A verified root is the path of a control copy, which holds a slash, so perl reads it as true.
            [ count => $body->{_verified_reference}, q[root=>], 2 ],
            [
                in_order => $body->{_verified_reference},
                q[my$clean=$run->{pristine}||=_control_copy($run,$run->{project});],
                q[return{root=>$clean}if$passed;],
                q[my$ordered=_control_copy($run,$clean);],
                q[return{root=>$ordered}if$ok;]
            ],
            [
                ends => $body->{_control_copy},
                q[return_new_copy($run,"$run->{work}/controls/".++$run->{control_sequence},$from,\@skip,$link);}]
            ],
            [ starts => $body->{_new_copy}, q[{my$to="$directory/".Test::Mutation::Tree::name($run->{project});] ],
            [ ends   => $body->{_new_copy}, q[return$to;}] ],
            [ count  => $body->{_new_copy}, q[$to=], 1 ],
        ],
        readCheckRunsOnce => [
            [
                in_order => $body->{_after_test},
                q[if($payload->{confirm_read}){$job->{outcome}{read_check}=_ending($result);return;}],
                q[my$proof=$run->{controls}{$test}],
                q[return_check_load($run,$baseline,$job);}]
            ],
            [ starts => $body->{_verify_read}, q[{delete$job->{check_read};] ],
            [
                contains => $body->{_verify_read},
                q[$repeat->{payload}{confirm_read}=1;$run->{stats}{verifications}++;return$repeat;}]
            ],
            [
                contains => $body->{_scheduled_result},
                q[$repeat->{payload}{confirm_read}=1if$payload->{confirm_read};]
            ],
            [ count => $all, q[{check_read}=],  1 ],
            [ count => $all, q[{check_read}],   5 ],
            [ count => $all, q[{confirm_read}], 4 ],
        ],
        recordAdvancesTheIndex => [

            # The step ends with these statements, so no block around the increment keeps it from a recorded observation.
            [
                ends => $body->{_record_observation},
                q[return_discard_detector($run,$job)if$transition->{kind}eq'discard';my$attempt=exists$job->{first}?1:0;]
                  . q[push$job->{observations}[$attempt]->@*,$job->{outcome};$job->{index}++;return;}]
            ],

            # The only earlier return discards a detector trial, so every recorded observation advances the index.
            [ count => $body->{_record_observation}, 'return', 2 ],
            [
                contains => $body->{_after_task},
                q[_record_observation($run,$job);return_next_test($run,$job,$baseline)]
                  . q[if!defined$job->{verdict}{status}&&$job->{index}<$job->{tests}->@*;]
            ],
            [ count => $all, q[$job->{index}], 4 ],
            [ lacks => $all, q[$job->{tests}=] ],
            [ lacks => $all, q[push$job->{tests}] ],
        ],
        confirmationRunsOnce => [
            [
                equals => $body->{_confirmation_transition},
                q[{if(defined$first){return{kind=>'complete',verdict=>Test::Mutation::Verdict::confirm($first,$trial)};}]
                  . q[if($explicit&&($trial->{status}eq'Killed'||$trial->{status}eq'Survived')){]
                  . q[return{kind=>'repeat',first=>$trial,verdict=>Test::Mutation::Verdict::start(),};}]
                  . q[return{kind=>'complete',verdict=>$trial};}]
            ],
            [
                contains => $body->{_after_task},
                q[my$trial=Test::Mutation::Verdict::conclude($job->{verdict});my$first=delete$job->{first};]
                  . q[my$transition=_confirmation_transition(_confirms_named_mutants($run->{config}),$first,$trial);]
                  . q[$job->{verdict}=$transition->{verdict};if($transition->{kind}eq'repeat'){_release($run,$job);]
                  . q[delete$job->{restore_error};delete$job->{spec};$job->{first}=$transition->{first};]
                  . q[$job->{index}=0;return_next_test($run,$job,$baseline);}}]
            ],
            [ count => $all, q[$job->{first}=],      1 ],
            [ count => $all, q[delete$job->{first}], 1 ],
            [ count => $all, q[{index}=],            1 ],
        ],
        discardDropsTheDetector => [
            [
                equals => $body->{_discard_detector},
                q[{$run->{stats}{verifications}++;$job->%*=_fresh_job($job->{mutant},$job->{tests},$job->{duration})->%*;]
                  . q[return;}]
            ],
            [ lacks => $body->{_fresh_job}, 'detector' ],
            [ count => $all, q[{detector}=], 1 ],
            [ count => $all, q[$job->%*=],   1 ],
            [
                equals => $body->{_observation_release_transition},
                q[{return{kind=>!defined$job->{detector}?'record':'release'};}]
            ],
            [
                contains => $body->{_record_observation},
                q[my$transition=_observation_release_transition($job);if($transition->{kind}eq'release'){]
                  . q[_release($run,$job);$transition=_observation_record_transition($job);}]
                  . q[return_discard_detector($run,$job)if$transition->{kind}eq'discard';]
            ],
            [
                contains => $body->{_scheduled_result},
                q[if($job->{restore_error}){returnunlessdefined$job->{detector};_discard_detector($run,$job);]
                  . q[return_next_test($run,$job,$baseline);}]
            ],

            # No other return of the step issues a task, so each repeat that it issues carries its mark.
            [ count => $body->{_scheduled_result}, 'return', 6 ],
        ],
    );
}

# The rule of each compilation reads its condition, the memo that spends it, and every writer of the memo.
# The other modules give the text of each value that a memo holds.
sub _job_compile_rules ( $all, $body, $other ) {
    return (
        syntaxChecksRunOnce => [
            [
                equals => $body->{_check_load},
                q[{returnif$job->{outcome}{anomaly};my$path=$job->{mutant}->path;]
                  . q[if(!$job->{outcome}{served}){returnunlessdefined$run->{copies}&&$job->{outcome}{result}eq'fail';]
                  . q[$job->{check_read}=1;return_verify_read($run,$baseline,$job)ifdefined$job->{syntax};}]
                  . q[else{returnif!$job->{outcome}{load_failed}||defined$job->{syntax};}]
                  . q[my$known=$run->{original_compile}{$path};]
                  . q[return_compile_task($run,$job,'syntax-original',"$run->{root}/$path",'-c')if!defined$known;]
                  . q[return_compile_task($run,$job,'syntax-mutant',$job->{file},'-c')]
                  . q[if$known->{passed}||$job->{check_read};$job->{outcome}{syntax}=$job->{syntax}='standalone';return;}]
            ],
            [
                in_order => $body->{_after_syntax},
                q[my$ok=_compiled($result);my$original=$task->{payload}{kind}eq'syntax-original';if($original){]
                  . q[return_compile_task($run,$job,'syntax-mutant',$job->{file},'-c')if$ok||$job->{check_read};],
                q[$job->{outcome}{syntax}=$job->{syntax}=Test::Mutation::Attribution::compilation(],
                q[return_verify_read($run,$baseline,$job)if$job->{check_read};return;}]
            ],

            # The check of the original is the only return before the check of the mutant settles the syntax.
            [ count => $body->{_after_syntax}, 'return',           3 ],
            [ count => $all,                   q[$job->{syntax}=], 2 ],
            [ lacks => $all,                   q[delete$job->{syntax}] ],

            # The attribution names a cause on every path, so the check of a mutant settles the syntax of its job.
            [ count => $other->{compilation}, 'return',   7 ],
            [ count => $other->{compilation}, q[return'], 7 ],
            [ ends  => $other->{compilation}, q[return'compile-phase';}] ],
        ],
        codeComparisonRunsOnce => [
            [
                starts => $body->{_next_code},
                q[{returnifdefined$job->{stale};my$mutant=$job->{mutant};my$path=$mutant->path;]
                  . q[my$original=$run->{original_compile}{$path};my$compare=$run->{config}->equivalence]
                  . q[&&!defined$job->{code}&&$mutant->comparable&&]
                  . q[$UNDETECTED{Test::Mutation::Verdict::final($job->{verdict})};]
                  . q[if(!$original){returnunless$compare||_observe_original_inputs($run,$path);]
                  . q[return_compile_task($run,$job,'code-original',"$run->{root}/$path",'-MO=Deparse');}]
                  . q[returnunless$compare;]
            ],
            [
                ends => $body->{_next_code},
                q[return_compile_task($run,$job,'code-mutant',$job->{file},'-MO=Deparse');}]
            ],
            [
                equals => $body->{_after_code},
                q[{returnif$task->{payload}{original};my$usable=_compiled($result);]
                  . q[$task->{payload}{job}{code}=$usable&&length$result->{output}?$result->{digest}:q{};return;}]
            ],
            [
                contains => $body->{_after_task},
                q[if(defined(my$path=$task->{payload}{original})){my$ok=_compiled($result);$run->{original_compile}{$path}={]
            ],
            [ count => $all, q[{original_compile}{$path}=], 1 ],
            [ lacks => $all, q[delete$run->{original_compile}] ],
            [ count => $all, q[{code}=], 1 ],
            [ lacks => $all, q[delete$job->{code}] ],

            # A result always holds a digest: the pool writes one, and the only other writer gives the empty text.
            [ contains => $other->{result}, q[digest=>$slot->{digest}->hexdigest,] ],
            [ count    => $all, q[{digest}=], 1 ],
            [ contains => $body->{_remember_compiler_inputs}, q[$result->{digest}=q{};] ],
        ],
        compilerRetryRunsOnce => [
            [ starts => $body->{_remember_compiler_inputs}, q[{my$payload=$task->{payload};] ],
            [
                contains => $body->{_remember_compiler_inputs},
                q[my$missing=grep{!$requested{$_}}keys%{$result->{module_reads}||{}};if($missing){]
                  . q[my$original=$payload->{original};]
                  . q[if(defined$original&&!length$payload->{imports}&&!$result->{module_reads}{q{?}}){]
                  . q[$run->{compiler_imports}{$original}=joinq{,},sortkeys$result->{module_reads}->%*;]
                  . q[return_compile_task($run,$job,$payload->{kind},"$run->{root}/$original",'-MO=Deparse');}]
            ],
            [
                contains => $body->{_after_task},
                q[if($task->{payload}{compile}){my$retry=_remember_compiler_inputs($run,$job,$task,$result);]
                  . q[if($retry){_discard($task->{payload}{tmp});return$retry;}}]
            ],
            [ contains => $body->{_compile_task}, q[my$imports=$run->{compiler_imports}{$path}||q{};] ],
            [ count => $all, q[{compiler_imports}{], 2 ],

            # The step returns a task through the retry alone.
            [ ends  => $body->{_remember_compiler_inputs}, q[return;}] ],
            [ count => $body->{_remember_compiler_inputs}, 'return', 2 ],

            # Every read operand of a result is an operand of a module that the compiler loaded.
            [
                contains => $body->{_compiler_inputs},
                q[my$reads=_loaded_read_operands($run,$file);$result->{module_reads}{$_}=1forsplit/,/,$reads;]
            ],
            [ count => $all, q[$result->{module_reads}], 4 ],

            # A read operand starts with the first letter of its kind, and the syntax module names each kind by a word.
            # A module whose operands stay unknown has the mark `q` or `?` in their place.
            # The recorded operands are then never the empty text or `0`, which perl reads as no imports.
            # A module that configures the interpreter adds no mark and no operand, as a core module adds none.
            [
                equals => $body->{_loaded_read_operands},
                q[{return$run->{module_reads}{$file}ifexists$run->{module_reads}{$file};]
                  . q[return$run->{module_reads}{$file}=q{}]
                  . q[if$run->{interpreter_configuration}{Test::Mutation::Tree::absolute($file)};]
                  . q[my$bytes=_available_digest(sub{Test::Mutation::Source::read_bytes($file)});]
                  . q[returnq{?}unlessdefined$bytes;]
                  . q[my$source=Test::Mutation::Source->from_bytes(path=>$file,bytes=>$bytes);]
                  . q[return$run->{module_reads}{$file}=_encode_read_operands($source,$source->text);}]
            ],
            [
                equals => $body->{_encode_read_operands},
                q[{my$reads=Test::Mutation::Syntax::PPI::compile_reads($text,1);]
                  . q[returnTest::Mutation::Syntax::PPI::shows_compile_read($text)?q{?}:q{q}unlessdefined$reads;]
                  . q[returnjoinq{,},map{substr($_->[0],0,1).unpack('H*',$source->to_bytes($_->[1]))}@$reads;}]
            ],
            [ count => $all, q[$run->{module_reads}], 4 ],
            [
                contains => $other->{known_statement},
                q[push@$reads,$path=~/\A\$ENV \{ (\w+) \}\z/?[env=>$1]:[file=>substr($path,1,-1)];]
            ],
            [ count => $other->{known_statement}, q[$reads],  1 ],
            [ count => $other->{syntax},          q[@$reads], 1 ],
            [
                in_order => $other->{compile_reads},
                q[my@reads;],            q[nextif_known_phase_statement($text,\%handles,\@reads);],
                q[if($loaded||@reads){], q[return\@reads;}]
            ],
            [ count => $other->{compile_reads}, q[reads],    4 ],
            [ count => $other->{compile_reads}, q[return[]], 1 ],
        ],
    );
}

# The rule of the frame: each result returns to the job, the kind, and the test of the call that issued its task.
sub _job_frame_rule ( $all, $body, $head ) {
    return [
        ( map { [ equals => $head->{$_}, $JOB_HEAD{$_} ] } sort keys %JOB_HEAD ),
        [
            contains => $body->{_execute_jobs},
            q[my$task=_start_job($run,$job,$baseline);if($task){push$schedule->{ready}->@*,$task}else{$finish->($job)}]
        ],
        [
            ends => $body->{_start_job},
            q[return$job->{tests}->@*?_next_test($run,$job,$baseline):_next_code($run,$job);}]
        ],
        [
            starts => $body->{_scheduled_result},
            q[{my$payload=$task->{payload};return_after_task($run,$baseline,$task,$result)if$payload->{kind}ne'test';]
        ],
        [ ends   => $body->{_scheduled_result}, q[return_after_task($run,$baseline,$task,$result);}] ],
        [ starts => $body->{_after_task},       q[{my$job=$task->{payload}{job};my$kind=$task->{payload}{kind};] ],
        [
            contains => $body->{_after_task},
            q[my$check=$kindeq'test'?_after_test($run,$baseline,$task,$result):]
              . q[$kind=~/\Asyntax-/?_after_syntax($run,$baseline,$task,$result):_after_code($run,$task,$result);]
              . q[return$checkif$check;if($kind!~/\Acode-/){_record_observation($run,$job);]
        ],
        [ ends     => $body->{_after_task},   q[}return_next_code($run,$job);}] ],
        [ starts   => $body->{_after_test},   q[{my$payload=$task->{payload};my$job=$payload->{job};] ],
        [ starts   => $body->{_after_syntax}, q[{my$job=$task->{payload}{job};] ],
        [ contains => $body->{_next_test},    q[return_test_task($run,root=>_job_root($run,$job),test=>$test,] ],

        # The step names its test once, and every other mention reads that test, so the task runs the test of its job.
        [ count => $body->{_next_test}, q[$test=], 1 ],
        [ count => $body->{_next_test}, q[$test],  8 ],
        [
            ends => $body->{_next_test},
            q[payload=>{kind=>'test',job=>$job,$anomaly?(baseline_anomaly=>$anomaly):()},);}]
        ],
        [
            ends => $body->{_test_task},
            q[payload=>{$arg{payload}->%*,test=>$arg{test},record=>$record,tmp=>$tmp,]
              . q[targets=>[map{"$arg{root}/$_"}$run->{targets}->@*]},};}]
        ],
        [
            starts => $body->{_compile_task},
            q[{my$path=$job->{mutant}->path;my$original=$kindeq'code-original'||$kindeq'syntax-original';]
        ],

        # The scheduler gives both kinds of an original one key, and the configuration alone chooses their switch.
        # A result that crosses the kinds through the key then comes from the switch of its own task.
        [
            contains => $body->{_compile_task},
            q[my$option=$switch;$option=$run->{config}->equivalence?'-MO=Deparse':'-c'if$original;]
        ],
        [ count => $body->{_compile_task}, q[$option=], 2 ],
        [ count => $body->{_compile_task}, q[$kind],    3 ],

        # The key leaves out the job, so an original compiles in the project whatever job asks for it.
        [ contains => $body->{_compile_task}, q[my$root=$original||!$job->{copy}?$run->{root}:$job->{copy}{root};] ],
        [ contains => $body->{_compile_task}, q[cwd=>$original||$job->{tests}->@*?$root:$tmp,] ],
        [ count    => $body->{_compile_task}, q[$root=], 1 ],
        [ count    => $body->{_compile_task}, q[cwd=>],  1 ],
        [
            ends => $body->{_compile_task},
            q[payload=>{kind=>$kind,job=>$job,tmp=>$tmp,compile=>1,imports=>$imports,$original?(original=>$path):()},};}]
        ],
        [ lacks => $all, q[$job->{mutant}=] ],
    ];
}

# The job progress model reads every call that issues a task of a job and the field that each repeat spends.
# It also reads how the ready queue waits for an isolated repeat and when the pool stops.
sub job_progress_lean (%source) {
    my %document = map { $_ => defined $source{$_} && _document( $source{$_} ) || die "cannot parse the $_" }
      keys %JOB_REVIEWED;
    my $runner = $document{runner};
    my $all    = compact($runner);
    my %text   = map { $_ => _job_bodies( $document{$_}, $_ ) } keys %document;
    my %body   = $text{runner}->%*;

    # PPI reads a signature as one token with its spaces, so the head of a declaration drops every space.
    my %head  = map { $_ => ( compact( subroutine( $runner, $_ ) ) =~ s/\s+//gr ) =~ s/\{.*\z//sr } keys %JOB_HEAD;
    my %other = (
        result          => $text{pool}{_result},
        syntax          => compact( $document{syntax} ),
        compile_reads   => $text{syntax}{compile_reads},
        known_statement => $text{syntax}{_known_phase_statement},
        compilation     => $text{attribution}{compilation},
    );
    my %rule = (
        _job_test_rules( $all, \%body ),
        _job_compile_rules( $all, \%body, \%other ),
        resultFollowsItsTask       => _job_frame_rule( $all, \%body, \%head ),
        isolatedRepeatSkipsTheWait => [
            [
                equals => $body{_take_ready},
                q[{my$ready=$schedule->{ready};my$active=$schedule->{active};]
                  . q[formy$at(keys$ready->@*){my$payload=$ready->[$at]{payload};if($payload->{kind}eq'test'){]
                  . q[my$test=$payload->{test};nextif$schedule->{retrying}{$test}&&!$payload->{isolated};]
                  . q[nextif($schedule->{locked}{$test}||$payload->{isolated})&&$active->{$test};]
                  . q[nextif$rules&&grep{!_may_overlap($schedule,$rules,$test,$_)}keys$active->%*;]
                  . q[my$peers=$active->{$test}||={};if(keys$peers->%*){$_->{overlapped}=1for$payload,values$peers->%*;}]
                  . q[$peers->{$payload}=$payload;}my($task)=splice$ready->@*,$at,1;return$task;}return;}]
            ],
        ],
        retryingCountsIsolatedRepeats => [
            [
                in_order => $body{_scheduled_result},
                q[if($payload->{isolated}){$schedule->{retrying}{$test}--;],
                q[elsif($payload->{overlapped}], q[$schedule->{retrying}{$test}++;]
            ],
            [ count => $all, q[{retrying}], 3 ],
            [ contains => $body{_execute_jobs}, q[retrying=>{}] ],
            [
                contains => $body{_execute_jobs},
                q[my$follow=_scheduled_result($run,$baseline,$schedule,$task,$result);]
                  . q[if($follow){push$schedule->{ready}->@*,$follow}else{$finish->($task->{payload}{job})}]
            ],
        ],
        finishedTestLeavesTheActiveSet => [
            [
                starts => $body{_scheduled_result},
                q[{my$payload=$task->{payload};return_after_task($run,$baseline,$task,$result)if$payload->{kind}ne'test';]
                  . q[my$test=$payload->{test};my$active=$schedule->{active};delete$active->{$test}{$payload};]
                  . q[delete$active->{$test}unlesskeys$active->{$test}->%*;]
            ],

            # `_take_ready` holds every other mention of the active tests, and its own rule reads that subroutine whole.
            [ count    => $body{_scheduled_result}, q[$active],  4 ],
            [ count    => $all,                     q[{active}], 2 ],
            [ contains => $body{_execute_jobs},     q[active=>{}] ],
        ],
        everyTaskReachesThePool => [
            [
                starts => $body{_execute_jobs},
                q[{my(%unfinished,@checkpoints);]
                  . q[my$schedule={ready=>[],active=>{},retrying=>{},locked=>{},compatible=>{}};]
                  . q[my$finish=sub($job){_release($run,$job);]
                  . q[my$publish=_publish_finished($run,$cache,_finish($run,$job),$entries,\%unfinished);]
                  . q[if($cache){push@checkpoints,$publish}else{$publish->(1)}return;};]
                  . q[my$measure=sub{my$once=Test::Mutation::Once::coalesce(sub{while(1){]
                  . q[my$prepared=_take_ready($schedule,$run->{rules});return$preparedif$prepared;]
                  . q[returnifkeys%unfinished>=$run->{jobs};my$job=$next_job->()orreturn;]
                  . q[$run->{stats}{trials}++ifdefined$job->{detector};]
                  . q[$cache->{checkpoint}||=Test::Mutation::Store::checkpoints($cache->{path})if$cache;]
                  . q[$unfinished{$job->{mutant}->id}=$job;my$task=_start_job($run,$job,$baseline);]
                  . q[if($task){push$schedule->{ready}->@*,$task}else{$finish->($job)}}},]
                  . q[sub($task,$result){my$follow=_scheduled_result($run,$baseline,$schedule,$task,$result);]
                  . q[if($follow){push$schedule->{ready}->@*,$follow}else{$finish->($task->{payload}{job})}return;},]
                  . q[sub($task){my$payload=$task->{payload};returnunlessdefined$payload->{original};]
                  . q[returnjoin"\0",$payload->{original},$payload->{imports};},);]
                  . q[returnTest::Mutation::Pool::run(jobs=>$run->{jobs},retry_after_done=>1,]
                  . q[checkpoints=>\@checkpoints,work=>$run->{stats},done=>$once->{done},]
                  . q[next=>sub{my$task=$once->{next}->()orreturn;]
                  . q[$run->{stats}{compiles}++if$task->{payload}{compile};return$task;},);};]
                  . q[my$attempt=Test::Mutation::Try::attempt($measure,'interruption');]
            ],
            [
                equals => $body{_publish_finished},
                q[{my$id=$entry->{mutant}->id;returnsub($may_wait){return1ifdefined$entries->{$id};]
                  . q[my$durable=!$cache||_save_observation($run,$cache,$entry,$may_wait);return0if!$durable;]
                  . q[$entries->{$id}=$entry;delete$unfinished->{$id};$run->{listener}->('mutant',$entry);return1;};}]
            ],
        ],
        poolStopsWhenIdle => [
            [
                equals => $text{pool}{_idle_action},
                q[{return'wait'if$active;return'stop'unless$pending;return$waiting?'wait':'retry';}]
            ],
            [
                contains => $text{pool}{run},
                q[my$action=_idle_action(scalarkeys$pool->{slots}->%*,scalar@$checkpoints,$waiting);lastif$actioneq'stop';]
            ],
        ],
        flushWaitsWhenNoTaskRuns => [

            # The flush lets a checkpoint wait exactly when no slot holds a task.
            # It calls the first checkpoint until one declines, so it removes a checkpoint only after that one published.
            [
                equals => $text{pool}{_flush},
                q[{return0unless@$checkpoints;my$may_wait=!keys$pool->{slots}->%*;]
                  . q[return0if!$may_wait&&defined$pool->{checkpoint_retry}&&$pool->{clock}->now<$pool->{checkpoint_retry};]
                  . q[my$completed=0;for(1..scalar@$checkpoints){lastunless$checkpoints->[0]->($may_wait);]
                  . q[shift@$checkpoints;$completed=1;}]
                  . q[$pool->{checkpoint_retry}=@$checkpoints?$pool->{clock}->now+$CHECKPOINT_RETRY:undef;return$completed;}]
            ],

            # A turn flushes, counts the checkpoints that the flush left, starts tasks, and then asks `_idle_action`.
            # No statement between the flush and that question takes a task out of its slot.
            [
                contains => $text{pool}{run},
                q[my$turns=sub{while(1){Test::Mutation::Signals::check();$exhausted=0if_flush($pool,$checkpoints);]
                  . q[my$waiting=@$checkpoints;]
                  . q[while(!@$checkpoints&&keys$pool->{slots}->%*<$arg->jobs&&(@follow_ups||!$exhausted)){]
                  . q[if(@follow_ups){_start($pool,shift@follow_ups);next;}$supplied||=$arg->next->();]
                  . q[if(!$supplied){$exhausted=1;}elsif(!@$checkpoints){_start($pool,$supplied);$supplied=undef;}}]
                  . q[my$action=_idle_action(scalarkeys$pool->{slots}->%*,scalar@$checkpoints,$waiting);]
            ],

            # The start of a task adds its slot and reads the slots in no other statement.
            [ contains => $text{pool}{_start}, q[$pool->{slots}{Scalar::Util::refaddr($slot)}=$slot;] ],
            [ count    => $text{pool}{_start}, q[$pool->{slots}], 1 ],
        ],
        checkpointPublishesWhenItMayWait => [

            # Both checkpoints decline through a false argument alone, and each other path saves the record or raises.
            [
                equals => $text{store}{checkpoints},
                q[{unless($path=~/[.]sqlite\z/){returnsub($id,$record,$may_wait=undef){]
                  . q[return0ifdefined$may_wait&&!$may_wait;save($path,{$id=>$record});returndefined$may_wait?1:undef;};}]
                  . q[my$db=database($path);my$write=_verdict_writer($db);my$clock=Test::Mutation::Clock->new;]
                  . q[my$budget=$db->sqlite_busy_timeout;my$timeout=$budget;my$deadline;]
                  . q[returnsub($id,$record,$may_wait=undef){Str->assert_valid($id);$RECORD->assert_valid($record);]
                  . q[my$blocking=$may_wait//1;my$wait=$blocking?$budget:0;]
                  . q[$wait=List::Util::max(0,int(($deadline-$clock->now)*1000))if$blocking&&defined$deadline;]
                  . q[$db->sqlite_busy_timeout($timeout=$wait)if$timeout!=$wait;]
                  . q[my$attempt=Test::Mutation::Try::attempt(sub{$write->($id,$record);return1});]
                  . q[if(exists$attempt->{error}){my$code=$db->err;$db->set_err(undef,undef);]
                  . q[if(!$blocking&&defined$code&&($code&255)==SQLITE_BUSY){my$now=$clock->now;]
                  . q[$deadline//=$now+$budget/1000;return0if$now<$deadline;}die$attempt->{error};}]
                  . q[$deadline=undef;returndefined$may_wait?$attempt->{value}:undef;};}]
            ],
            [
                contains => $body{_publish_finished},
                q[{return1ifdefined$entries->{$id};my$durable=!$cache||_save_observation($run,$cache,$entry,$may_wait);]
                  . q[return0if!$durable;]
            ],
            [ count => $body{_publish_finished}, 'return0', 1 ],

            # Every other return of the save publishes nothing and reports success.
            [ count => $body{_save_observation}, 'return',  3 ],
            [ count => $body{_save_observation}, 'return1', 2 ],
            [ ends  => $body{_save_observation}, q[return$checkpoint->($mutant->id,$record,$may_wait);}] ],
        ],
    );
    my %holds = map { $_ => _job_rule_holds( $rule{$_}->@* ) } keys %rule;
    $holds{jobEdgesAreKnown}                 = _job_edges_are_known( $all, \%body );
    $holds{subroutinesKeepTheirReviewedText} = _job_text_is_reviewed(%source);
    return join "\n", 'namespace JobProgressRules', ( map { _boolean_rule( $_, $holds{$_} ) } sort keys %holds ),
      'end JobProgressRules', q{};
}

sub lean ($source) {
    my %doc = map { $_ => _document( $source->{$_} ) || die "cannot parse $_" } keys %$source;
    check_cleanup_owner( $doc{Try} );
    for my $name ( keys %doc ) {
        next if $name eq 'Pool/Posix' || $name eq 'Pool/Linux';
        die "private supervisor operation in $name"
          if grep { $_->isa('PPI::Token::Word') && $_->content =~ /\bPool::(?:Posix::_|Linux::)/ } $doc{$name}->tokens;
        die "unverified process call in $name" if $name ne 'Signals' && process_calls( $doc{$name} );
    }
    my @shards = map { compact($_) =~ /\A\@mutants=\@mutants\[grep\{\$_%\$parts(==|!=)\$part-1\}0\.\.\$\#mutants\];\z/ }
      statements( $doc{Select}, 'resolve', '@mutants' );
    die 'expected one modulo shard filter' unless @shards == 1;

    my @guards =
      grep { compact($_) =~ /\Areturnifkeys%unfinished/ } statements( $doc{Runner}, '_execute_jobs', 'return' );
    die 'expected one unfinished work guard' unless @guards == 1;
    my ($stop) = compact( $guards[0] ) =~ /\Areturnifkeys%unfinished(>=|>|<=|<|==|!=)\$run->\{jobs\};\z/;
    my %order = ( '>=' => '≥', '<=' => '≤', '>' => '>', '<' => '<', '==' => '=', '!=' => '≠' );
    die 'unknown work admission rule'
      unless defined $stop && compact( $guards[0]->snext_sibling ) eq 'my$job=$next_job->()orreturn;';
    check_job_slots( $doc{Runner}, compact( $guards[0] ) );

    check_shard_order( $doc{Merge} );
    my $conclude = 'Test::Mutation::Verdict::conclude_inventory(\@entries)';
    my @runner   = map { compact($_) } statements( $doc{Runner}, '_mutants', 'return' );
    my @merge    = map { compact($_) } statements( $doc{Merge},  'merge',    'return' );
    die 'unknown whole-run verdict rule' unless grep { $_ eq "return$conclude;" } @runner;
    die 'unknown merged verdict rule'    unless grep { /\Qentries=>$conclude,\E/ } @merge;
    return join "\n", 'namespace Measurement',
      "def selected (position width part : Nat) : Bool := position % width $shards[0] part - 1",
      "def room (outstanding jobs : Nat) : Prop := ¬ (outstanding $order{$stop} jobs)",
      process_rules( @doc{qw(Types Pool/Posix Signals Pool/Linux)} ),
      'end Measurement', q{};
}

1;
