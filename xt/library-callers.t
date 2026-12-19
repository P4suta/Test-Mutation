use v5.36;
use Test2::V0;
use lib 't/lib', 'xt/lib';
use Gate;
use Library;
use LibraryCallers;

# Every sub of the library has a caller in lib or bin, or the table below names it with a reason.
# A sub that tests alone call runs in no measurement, so its mutants show the strength of those tests and nothing of the tool.
# The check reads names: a call through a computed name gives a finding, and the entry of the sub then names its caller.
# One caller suffices, so a sub whose single caller has no caller of its own stays outside the findings.

# An entry is an interface for a caller outside the library, or a table that a check compares with another authority.
my %ENTRY = (
    'Test::Mutation::CLI::main_with_measurement_observer' =>
      'xt/bin/confirm-self-measurement measures the tool through it',
    'Test::Mutation::CompilerInputs::compile' =>
      'the O module of Perl calls compile in the copy that the runner writes as a compiler backend',
    'Test::Mutation::Environment::rows'    => 'xt/lib/Manual.pm writes the manual of the command from it',
    'Test::Mutation::Message::rows'        => 'xt/lib/Manual.pm writes the manual of the command from it',
    'Test::Mutation::Pool::Windows::count' =>
      'the clock of a caller receives the Windows selector as an IO::Select, whose own count cannot read it',
    'Test::Mutation::Report::Html::render'        => 'the synopsis gives it to a caller who wants the page as one text',
    'Test::Mutation::Report::Html::viewer_digest' => 't/unit/report-html.t compares the bundled viewer with it',
    'Test::Mutation::Report::Html::viewer_version' => 't/unit/report-html.t compares the bundled viewer with it',
    'Test::Mutation::Report::Json::render'   => 'the synopsis gives it to a caller who wants the report as one text',
    'Test::Mutation::Result::conclusive'     => 'a caller of Test::Mutation::run asks the result through it',
    'Test::Mutation::Runner::phases'         => 'a listener of Test::Mutation::Runner::run reads its phases from it',
    'Test::Mutation::Settings::interactions' =>
      't/contract/lib/Space.pm compares the declared interactions with the behavior of the settings',
    'Test::Mutation::Shim::mark_compiled'           => 'the text that the shim puts before a measured source calls it',
    'Test::Mutation::Shim::native_record_directory' =>
      'the text that Test::Mutation::Witness puts into a measured source calls it',
    'Test::Mutation::Shim::seen' => 'the text that Test::Mutation::Witness puts into a measured source calls it',
    'Test::Mutation::Shim::trace_source' =>
      'the text that Test::Mutation::Witness puts into a measured source calls it',
    'Test::Mutation::Syntax::Precedence::levels' => 't/assumptions/word-classes.t compares the table with Perl',
    'Test::Mutation::Syntax::Precedence::terms'  => 't/assumptions/word-classes.t compares the table with Perl',
    'Test::Mutation::Tap::held_bytes'            => 'xt/proof-rules.t binds the bound of the Lean model to it',
);

sub uncalled_in (@sources) {
    return LibraryCallers::uncalled( map { LibraryCallers::surface($_) } @sources );
}

subtest 'the check rejects a sub that no code names, and an entry accepts it' => sub {
    my $source = <<'PERL';
package Example;
use Type::Params qw(signature_for);
signature_for lost => ( positional => [] );
sub used  { return 1 }
sub lost  { return 2 }
sub entry { return used() }
1;

=head2 lost

The documentation calls Example::lost and lost().

=cut
PERL
    my $uncalled = uncalled_in($source);
    is $uncalled, [ 'Example::entry', 'Example::lost' ],
      'the definition, its signature, and its documentation name no caller';
    is LibraryCallers::findings( $uncalled, { 'Example::entry' => 'the command calls it' } ),
      ['Example::lost has no caller in the library'], 'the finding names the sub without an entry';
};

subtest 'each way of naming a sub counts as a caller' => sub {
    my $library = <<'PERL';
package Example;
sub by_package   { return 1 }
sub by_method    { return 1 }
sub by_reference { return 1 }
sub by_lookup    { return 1 }
sub by_import    { return 1 }
sub by_export    { return 1 }
sub by_text      { return 1 }
sub by_glob      { return 1 }
sub in_default ( $value = _default() ) { return $value }
sub _default { return 1 }
our @EXPORT_OK = qw(by_export);
my $reference = \&by_reference;
local *by_glob = sub { return 2 };
1;
PERL
    my $caller = <<'PERL';
package Caller;
use Example qw(by_import);
my @results = ( Example::by_package(), Example->by_method, Example->can('by_lookup'), Example::in_default() );
my $program = <<'TEXT';
print Example::by_text();
TEXT
1;
PERL
    is uncalled_in( $library, $caller ), [],
      'a call, a method, a reference, a lookup, an import, an export, and a text';
};

subtest 'a name in another role is no caller' => sub {
    my $library = <<'PERL';
package Example;
sub key_before_a_fat_comma { return 1 }
sub key_of_a_subscript     { return 1 }
sub quoted_word            { return 1 }
sub call_of_another_package { return 1 }
sub variable               { return 1 }
my %table = ( key_before_a_fat_comma => 1 );
my $value = $table{key_of_a_subscript};
my $word  = 'quoted_word';
my $variable = 1;
# A comment names Example::key_of_a_subscript().
1;
PERL
    my $caller = "package Caller;\nmy \$result = call_of_another_package();\nmy \$other = Other::quoted_word();\n1;\n";
    is uncalled_in( $library, $caller ),
      [ map { "Example::$_" }
          qw(call_of_another_package key_before_a_fat_comma key_of_a_subscript quoted_word variable) ],
      'a key, a plain text, a variable, a comment, and a bare call in another package name no caller';
};

subtest 'a package statement names the rest of its block alone' => sub {
    my $source = <<'PERL';
package Outer;
sub outer_caller { return inner() }
{
    package Inner;
    sub inner { return 1 }
    sub inner_caller { return inner() + outer_caller() }
}
sub after_the_block { return Inner::inner_caller() }
my $result = after_the_block();
package Block { sub in_block { return 1 } }
1;
PERL
    is uncalled_in($source), [ 'Block::in_block', 'Outer::outer_caller' ],
      'a bare word reaches the subs of its own package, inside a block and after it';
};

subtest 'the subs that Perl and Moo call need no caller' => sub {
    my $source = "package Example;\nsub DESTROY { return }\nsub BUILD { return }\nsub import { return }\n"
      . "sub _build_cache { return {} }\nBEGIN { }\n1;\n";
    is uncalled_in($source), [], 'a destructor, a constructor hook, an import, and the builder of a lazy attribute';
};

subtest 'an entry that the reading does not confirm is a finding' => sub {
    my $uncalled = ['Example::lost'];
    is LibraryCallers::findings( $uncalled, { 'Example::lost' => 'a reason', 'Example::called' => 'a reason' } ),
      ['the entry Example::called names a sub that has a caller or that no module defines'],
      'a sub that gained a caller or left the library leaves its table';
    is LibraryCallers::findings( $uncalled, { 'Example::lost' => q{} } ), ['the entry Example::lost gives no reason'],
      'an entry states its reason';
};

my @files = ( 'bin/mutation', Library::modules()->@* );
my @surfaces;
for my $file (@files) {
    open my $handle, '<:encoding(UTF-8)', $file or die "read $file: $!";
    push @surfaces, LibraryCallers::surface( do { local $/ = undef; readline $handle } );
    close $handle or die "close $file: $!";
}
Gate::findings( 'library callers', LibraryCallers::findings( LibraryCallers::uncalled(@surfaces), \%ENTRY ) );

my $subs = 0;
$subs += scalar $_->{defined}->@* for @surfaces;
Gate::checked( 'sources', scalar @files, at_least => 80 );
Gate::checked( 'subs',    $subs,         at_least => 900 );

done_testing;
