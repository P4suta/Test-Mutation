use v5.36;
use Test2::V0;
use PPIx::Regexp;
use Test::Mutation::Syntax::PatternFlags;

# The flags among m and s that no element of a pattern reads, as a sorted list.
sub unread ($code) {
    my $regex = PPIx::Regexp->new( $code, index_locations => 0 ) or die "cannot parse $code";
    die "cannot parse $code" if $regex->failures;
    return [ sort keys Test::Mutation::Syntax::PatternFlags::unread($regex)->%* ];
}

is unread(q{}), [], 'a regular expression without a pattern part leaves no flag unread';

subtest 'a line anchor reads m and any character reads s' => sub {
    is unread('/abc/ms'),          [qw(m s)], 'a pattern of literals reads neither flag';
    is unread('/^abc/ms'),         ['s'],     'the start of a line reads m';
    is unread('/abc$/m'),          ['s'],     'the end of a line reads m';
    is unread('/a.c/s'),           ['m'],     'any character reads s';
    is unread('/^a.c$/ms'),        [],        'a pattern with both reads both';
    is unread('/(?<=^)a(?=.)/ms'), [],        'an element inside a lookaround reads its flag';
};

subtest 'every other class and assertion that the rule knows reads neither flag' => sub {
    for my $element (qw(\N \d \D \s \S \w \W \h \H \v \V \R \X \A \z \Z \b \B)) {
        is unread("/a${element}b/ms"), [qw(m s)], "the element $element reads neither flag";
    }
};

subtest 'elements that arrange or quote other elements read neither flag' => sub {
    for my $pattern (
        '/[.^\\$]/',     '/[^a-z.]/',     '/[[:alpha:]]x/', '/(?:a|b)+?/', '/(?<name>a)*/', '/(?>a++)/',
        '/(?|(a)|(b))/', '/(?!a)(?<!b)/', '/a{2,3}/',       '/\Q.^\E/',    '/(?i:a)(?i)b/', "/a # . ^ \$\n/x",
      )
    {
        is unread("${pattern}ms"), [qw(m s)], "the pattern $pattern reads neither flag";
    }
};

subtest 'the rule reads the pattern of a substitution and not its replacement' => sub {
    is unread('s/a/.^$/ms'),       [qw(m s)], 'the replacement holds no element of the pattern';
    is unread('s{^a}{b}ms'),       ['s'],     'the pattern of a substitution with brackets reads its anchor';
    is unread('s/a/$x . "."/esm'), [qw(m s)], 'code in the replacement holds no element of the pattern';
};

subtest 'a pattern outside what the rule knows reads both flags' => sub {
    for my $pattern (
        '/a$b/',      '/a(?{ 1 })/',        '/a\G/', '/(a)\1/', '/\p{L}/', '/(?(1)a|b)/',
        '/a(*FAIL)/', '/(?[ [a] & [b] ])/', '/\Uab\E/'
      )
    {
        is unread("${pattern}ms"), [], "the pattern $pattern holds an element that the rule doesn't know";
    }
};

subtest 'a group or a modifier that sets or resets m or s reads both flags' => sub {
    for my $pattern ( '/(?s:a)/', '/(?m)a/', '/(?-s:a)/', '/(?^:a)/', '/(?^i)a/' ) {
        is unread("${pattern}ms"), [], "the pattern $pattern changes the flags inside it";
    }
};

subtest 'an escaped delimiter other than a slash reads both flags' => sub {
    is unread('m.a\.b.s'),   [],        'perl drops the backslash before a dot that delimits the pattern';
    is unread('m!a\!b!ms'),  [],        'an escaped exclamation mark that delimits the pattern';
    is unread('m{a\{b}ms'),  [],        'an escaped opening bracket that delimits the pattern';
    is unread('m{a\}b}ms'),  [],        'an escaped closing bracket that delimits the pattern';
    is unread('m{a\.b}ms'),  [qw(m s)], 'an escaped dot inside brackets stays a literal dot';
    is unread('/a\/b/ms'),   [qw(m s)], 'an escaped slash stays a literal slash';
    is unread('m!a\\\\!ms'), [qw(m s)], 'an escaped backslash before the closing delimiter escapes no delimiter';
};

done_testing;
