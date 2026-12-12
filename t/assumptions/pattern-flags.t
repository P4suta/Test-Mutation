use v5.36;
use Test2::V0;
use File::Temp ();
use PPIx::Regexp;
use lib 't/shim/lib';
use ShimHarness qw(run_bare write_file);
use Test::Mutation::Source;
use Test::Mutation::Syntax::PPI;

# The regex-flag mutator yields no mutant that removes a trailing m or s that no element of its pattern reads.
# That rule is sound when perl compiles the pattern to the same program with and without the flag.
# The compiler of perl prints its program under re Debug, and the line of external flags names the flags themselves.

my $dir = File::Temp::tempdir( CLEANUP => 1 );

# A piece of a pattern for each token that the rule knows, and a few that it doesn't.
my @PIECES = (
    qw(a 5 \d \D \s \S \w \W \h \H \v \V \R \X \N . ^ $ \A \z \Z \b \B [[:alpha:]] [^a-z.] [.^\$] x* x+? x++),
    'x{2,3}', '(?:ab|c)', '(?<n>x)', '(?=y)', '(?!y)', '(?<=y)', '(?<!y)', '(?>z+)', '(?|(a)|(b))', '\Q.^\E', '(?i:k)',
    '(?i)',
    '(?s:.)', '(?m)', '(?^:x)', '(?-s:.)', '\G', '(a)\1', '\p{L}', 'a#b', '\n',
);

# The forms of a match or a substitution that hold a pattern, by their delimiters.
my @FORMS = ( [ '/', '/' ], [ '{', '}' ], [ '!', '!' ], [ '.', '.' ], );

# Every piece in each form as a match, a substitution, and a qr object, and every pair of pieces as a match.
my @tokens;
for my $pattern (@PIECES) {
    for my $form (@FORMS) {
        my ( $opening, $closing ) = @$form;
        my $inside      = $opening eq $closing ? $pattern =~ s/\Q$opening\E/\\$opening/gr : $pattern;
        my $replacement = $opening eq $closing ? "x$closing"                              : "${opening}x$closing";
        push @tokens, "m$opening$inside${closing}ms", "s$opening$inside$closing${replacement}ms",
          "qr$opening$inside${closing}ms";
    }
}
for my $leading (@PIECES) {
    push @tokens, map { "m/$leading$_/ms" } @PIECES;
}

# The analysis reads one statement on each line, so the line of a flag names its token.
my $code   = join q{}, map { "\$x =~ $_;\n" } @tokens;
my $source = Test::Mutation::Source->new( path => 'lib/X.pm', text => $code, encoding => 'UTF-8' );
my %unread;
for my $site ( Test::Mutation::Syntax::PPI::analyze($source)->{sites}->@* ) {
    next if $site->kind ne 'regex' || $site->role ne 'flag' || !$site->facts->{unread};
    $unread{ $tokens[ $site->scope->[0] - 1 ] }{ $site->text } = 1;
}
is [ grep { /\Aqr/ } keys %unread ], [], 'a qr object leaves none of its flags unread';

# The program of a pattern with and without the flag, beside each other flag that it keeps.
my @cases;
for my $token ( sort keys %unread ) {
    my $regex   = PPIx::Regexp->new( $token, index_locations => 0 ) or die "cannot parse $token";
    my $pattern = 'qr' . $regex->regular_expression->content;
    for my $flag ( sort keys $unread{$token}->%* ) {
        my $other = $flag eq 'm' ? 's' : 'm';
        push @cases,
          map { { token => $token, flag => $flag, with => "$pattern$flag$_", without => "$pattern$_" } } q{}, $other;
    }
}
my %counted = ( m => 0, s => 0 );
$counted{ $_->{flag} }++ for @cases;
my $many = $counted{m} > 1_000 && $counted{s} > 1_000;
ok $many, 'the generated patterns leave many flags of each kind unread'
  or diag "the patterns leave $counted{m} cases of m and $counted{s} cases of s unread";

# A control that the rule reads shows that the comparison sees a flag in the program.
my @controls = (
    { with => 'qr/^a/m',     without => 'qr/^a/' },
    { with => 'qr/a$/m',     without => 'qr/a$/' },
    { with => 'qr/a.b/s',    without => 'qr/a.b/' },
    { with => 'qr.a\.b.s',   without => 'qr.a\.b.' },
    { with => 'qr/(?<=^)/m', without => 'qr/(?<=^)/' },
);

# A child perl prints the program of each pattern under re Debug, and compares the programs without the external flags.
# Perl may free an earlier pattern while it compiles a later one, so the note of a freed pattern stays out of the comparison.
my $script = <<'END';
use v5.36;
my ($list, $log) = @ARGV;
open my $cases, '<', $list or die "open $list: $!";
my @patterns = map { chomp; split /\t/ } <$cases>;
open my $saved, '>&', \*STDERR or die "save the error stream: $!";
open STDERR, '>', $log or die "redirect the error stream: $!";
for my $pattern (@patterns) {
    print STDERR "\n==PROGRAM\n";
    eval "use re qw(Debug COMPILE); $pattern; 1" or print STDERR "error: $@\n";
}
open STDERR, '>&', $saved or die "restore the error stream: $!";
open my $read, '<', $log or die "open $log: $!";
my ( undef, @programs ) = split /^==PROGRAM\n/m, do { local $/; <$read> };
die 'expected ' . @patterns . ' programs and read ' . @programs . "\n" if @programs != @patterns;
for (@programs) {
    s/^(r->extflags:.*)$/$1 =~ s{\b(?:MULTILINE|SINGLELINE) }{}gr/me;
    s/^Freeing REx: .*\n//mg;
    s/\n+\z//;
}
say $programs[ 2 * $_ ] eq $programs[ 2 * $_ + 1 ] ? 'same' : 'changed' for 0 .. @programs / 2 - 1;
END
write_file( "$dir/compare.pl", $script );

sub compared (@pairs) {
    write_file( "$dir/cases", join q{}, map { "$_->{with}\t$_->{without}\n" } @pairs );
    my $run = run_bare( root => $dir, args => [ "$dir/compare.pl", "$dir/cases", "$dir/log" ] );
    die "the comparison failed: $run->{stderr}" if $run->{status};
    return split /\n/, $run->{stdout};
}

is [ compared(@controls) ], [ ('changed') x @controls ], 'each flag that the rule reads changes the program';

my @verdicts = compared(@cases);
is scalar @verdicts, scalar @cases, 'the child compares every unread flag';
my @changed = grep { $verdicts[$_] ne 'same' } 0 .. $#cases;
is [ map { "$cases[$_]{flag} in $cases[$_]{token}" } @changed ], [],
  'perl compiles every pattern to the same program without a flag that the rule finds unread';

# The matches of a pattern without an unread flag start and end where the matches with it do.
my @subjects = ( q{}, "\n", 'a', "a\n", "\nab", "ab\ncd\n", "x.y\n\nz", "AbC 12\r\n_\x{e9}\x{2028}", "k\nk" x 3 );

# The start and the end of every match of a pattern in every subject, and of each of its captures.
sub places ($pattern) {
    my $compiled = eval $pattern or die "cannot compile $pattern: $@";    ## no critic (BuiltinFunctions::ProhibitStringyEval)
    my @places;
    for my $subject (@subjects) {
        while ( $subject =~ /$compiled/g ) {
            push @places, join q{ }, map { defined $-[$_] ? $-[$_] . q{-} . $+[$_] : q{-} } keys @+;
        }
        push @places, q{|};
    }
    return join q{,}, @places;
}
my @moved = grep { places( $_->{with} ) ne places( $_->{without} ) } @cases;
is [ map { "$_->{flag} in $_->{token}" } @moved ], [],
  'every match and every capture keeps its place without a flag that the rule finds unread';

done_testing;
