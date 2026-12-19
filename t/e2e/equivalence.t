use v5.36;
use Test2::V0;
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Fixture qw(copy_of run_fixture statuses write_file);

my $root = copy_of('equivalent');

subtest 'a mutant that compiles to the code of the original is ignored' => sub {
    my ($result) = run_fixture($root);
    is statuses($result),
      {
        'lib/Fold.pm:6 removed the body of size'                => 'Killed',
        'lib/Fold.pm:6 removed the return value'                => 'Killed',
        'lib/Fold.pm:6 replaced > with <='                      => 'Killed',
        'lib/Fold.pm:6 replaced > with >='                      => 'Ignored',
        'lib/Fold.pm:6 swapped the branches of the conditional' => 'Killed',
        'lib/Fold.pm:8 removed the body of label'               => 'Killed',
        'lib/Fold.pm:10 removed the return value'               => 'Survived',
        'lib/Fold.pm:10 replaced if with unless'                => 'Survived',
        'lib/Fold.pm:11 removed !'                              => 'Ignored',
        'lib/Fold.pm:12 removed the return value'               => 'Killed',
      },
      'statuses';
    my %reason = map { $_->{mutant}->description => [ $_->@{qw(reason detail)} ] } $result->entries->@*;
    is $reason{'replaced > with >='}, [ 'same-code-as-original', 'compiles to the same code as the original' ],
      'the reason names the original';
    my ($kept) = grep { $_->{mutant}->description eq 'replaced if with unless' } $result->entries->@*;
    is $reason{'removed !'}, [ 'same-code-as-mutant', 'compiles to the same code as mutant ' . $kept->{mutant}->id ],
      'a later mutant with the code of an earlier survivor names it';
    is $result->tally->{score}, 6 / 8 * 100, 'ignored mutants leave the score';
    my ($cached) = run_fixture($root);
    ok $cached->reused > 0, 'the second measurement reuses stored verdicts';

    for my $measurement ( $result, $cached ) {
        my ($detected) = grep { $_->{status} eq 'Killed' } $measurement->entries->@*;
        is [ map { [ $_->@{qw(test result served)} ] } @{ $detected->{observations}[0] || [] } ],
          [ [ 't/fold.t', 'fail', 1 ] ], 'measured and reused verdicts identify the observed test failure';
    }
    is [ map { [ $_->{mutant}->id, $_->@{qw(status reason detail)} ] } $cached->entries->@* ],
      [ map { [ $_->{mutant}->id, $_->@{qw(status reason detail)} ] } $result->entries->@* ],
      'cached compiler results identify the same original and duplicate mutants as a fresh run';
};

subtest 'a file that does not compile on its own keeps its survivors and warns' => sub {
    my $project = PhysicalPath::temporary();
    write_file( "$project/lib/Bound.pm",
        "package Bound;\nuse strict;\nuse warnings;\nBEGIN { die \"no application\\n\" if !\$main::APPLICATION }\nsub size { return 10 > 5 ? 'big' : 'small' }\n1;\n"
    );
    write_file( "$project/t/bound.t",
        "use Test::More tests => 1;\nBEGIN { \$main::APPLICATION = 1 }\nuse Bound;\nis Bound::size(), 'big', 'a size';\n"
    );
    my ($result) = run_fixture( $project, enable => ['comparison-boundary'] );
    is statuses($result)->{'lib/Bound.pm:5 replaced > with >='}, 'Survived', 'the mutant survives';
    is $result->warnings,
      [
        'compiler inputs are unknown, so the affected sources get no stored verdict and no code comparison, '
          . 'and no merge accepts the report',
        'lib/Bound.pm does not pass a standalone syntax check, so its load failures count as compile errors'
      ],
      'one warning names the lost comparison, and one names the file';
    is $result->unknown_compiler_inputs, ['lib/Bound.pm'],
      'the result lists the file among the unknown compiler inputs';
};

subtest 'a mutant that only a setting of a test brings to life stays a survivor' => sub {
    my $project = PhysicalPath::temporary();
    my $setting = "use constant STRICT => \$ENV{TEST_STRICT_SETTING} ? 1 : 0;\n";
    write_file( "$project/lib/Setting.pm", "package Setting;\n${setting}1;\n" );
    write_file( "$project/lib/Own.pm",     <<"PERL" );
package Own;
${setting}sub accepts { return STRICT && \$_[0] > 5 ? 0 : 1 }
1;
PERL
    write_file( "$project/lib/Loaded.pm", <<'PERL' );
package Loaded;
use Setting ();
sub accepts { return Setting::STRICT && $_[0] > 5 ? 0 : 1 }
1;
PERL
    my $check = "use Own;\nuse Loaded;\nuse Test::More tests => 2;\n";
    for my $strict ( 0, 1 ) {
        my $expected = 1 - $strict;
        write_file( "$project/t/strict-$strict.t",
            "BEGIN { \$ENV{TEST_STRICT_SETTING} = $strict }\n${check}is \$_->can('accepts')->(9), $expected for qw(Own Loaded);\n"
        );
    }
    my ($result) = run_fixture( $project, enable => ['comparison-boundary'] );
    my $statuses = statuses($result);
    is $result->unknown_compiler_inputs, undef, 'the run names every compiler input';
    is [ map { $statuses->{"lib/$_.pm:3 replaced > with >="} } qw(Own Loaded) ], [ ('Survived') x 2 ],
      'the strict test runs the changed comparison, and no test looks at its boundary';
};

subtest 'a mutant that no test reaches is compared too' => sub {
    my $project = PhysicalPath::temporary();

    # The generator leaves out a negation on the line of its keyword, as in plain.
    # A negation below its keyword stays a mutant, and the comparison of code ignores it.
    write_file(
        "$project/lib/Idle.pm",
        join "\n",
        'package Idle;',
        'use strict;',
        'use warnings;',
        q{sub size { return 10 > 5 ? 'big' : 'small' }},
        'sub hour { return 60 * 60 }',
        'sub used { return $_[0] }',
        'sub label {',
        q{    return 'none' if},
        q{      !$_[0];},
        q{    return 'some';},
        '}',
        'sub other {',
        q{    return 'zero' if},
        q{      !$_[1];},
        q{    return 'more';},
        '}',
        'sub plain {',
        q{    return 'nil' if !$_[2];},
        q{    return 'any';},
        '}',
        '1;',
        q{},
    );
    write_file( "$project/t/idle.t", "use Test::More tests => 1;\nuse Idle;\nis Idle::used(7), 7, 'used';\n" );
    my ($result) = run_fixture( $project, enable => ['comparison-boundary'] );
    is statuses($result),
      {
        'lib/Idle.pm:4 removed the body of size'                => 'NoCoverage',
        'lib/Idle.pm:4 removed the return value'                => 'NoCoverage',
        'lib/Idle.pm:4 replaced > with <='                      => 'NoCoverage',
        'lib/Idle.pm:4 replaced > with >='                      => 'Ignored',
        'lib/Idle.pm:4 swapped the branches of the conditional' => 'Ignored',
        'lib/Idle.pm:5 removed the body of hour'                => 'NoCoverage',
        'lib/Idle.pm:5 removed the return value'                => 'NoCoverage',
        'lib/Idle.pm:5 replaced * with /'                       => 'NoCoverage',
        'lib/Idle.pm:6 removed the body of used'                => 'Killed',
        'lib/Idle.pm:6 removed the return value'                => 'Killed',
        'lib/Idle.pm:7 removed the body of label'               => 'NoCoverage',
        'lib/Idle.pm:8 removed the return value'                => 'NoCoverage',
        'lib/Idle.pm:8 replaced if with unless'                 => 'NoCoverage',
        'lib/Idle.pm:9 removed !'                               => 'Ignored',
        'lib/Idle.pm:10 removed the return value'               => 'NoCoverage',
        'lib/Idle.pm:12 removed the body of other'              => 'NoCoverage',
        'lib/Idle.pm:13 removed the return value'               => 'NoCoverage',
        'lib/Idle.pm:13 replaced if with unless'                => 'NoCoverage',
        'lib/Idle.pm:14 removed !'                              => 'Ignored',
        'lib/Idle.pm:15 removed the return value'               => 'NoCoverage',
        'lib/Idle.pm:17 removed the body of plain'              => 'NoCoverage',
        'lib/Idle.pm:18 removed the return value'               => 'NoCoverage',
        'lib/Idle.pm:18 replaced if with unless'                => 'NoCoverage',
        'lib/Idle.pm:19 removed the return value'               => 'NoCoverage',
      },
      'a change without effect leaves the score, and a real change stays uncovered';
    my %entry = map { join( q{ }, $_->{mutant}->from->[0], $_->{mutant}->description ) => $_ } $result->entries->@*;
    for my $line ( 8, 13 ) {
        my $below = $line + 1;
        is $entry{"$below removed !"}{detail},
          'compiles to the same code as mutant ' . $entry{"$line replaced if with unless"}{mutant}->id,
          "the repeated change below line $line names the mutant that stays";
    }
    is $result->tally->{score}, 2 / 20 * 100, 'the four ignored mutants leave the score';
};

subtest 'the comparison can be turned off' => sub {
    my ($result) = run_fixture( $root, equivalence => 0 );
    my %statuses = statuses($result)->%*;
    is [ sort grep { $statuses{$_} eq 'Ignored' } keys %statuses ], [], 'no mutant is ignored';
    is scalar( grep { $_ eq 'Survived' } values %statuses ),        4,  'the four undetected mutants survive';
};

subtest 'the Unicode name hints preserve constant folding and literal addresses' => sub {
    my $project = PhysicalPath::temporary();
    write_file( "$project/lib/Named.pm", <<'MODULE' );
package Named;
use charnames qw(:full);
sub size { return 10 > 5 ? 'big' : 'small' }
sub label { return $_[0] ? 'CODE(0x11)' : 'CODE(0x22)' }
1;
MODULE
    write_file( "$project/t/names.t",
        "use Test::More tests => 1;\nuse Named;\nNamed::label(1);\nis Named::size(), 'big', 'size';\n" );
    my ($result) = run_fixture( $project, jobs => 3, enable => ['comparison-boundary'] );
    my $entries = statuses($result);
    is $entries->{'lib/Named.pm:3 replaced > with >='}, 'Ignored', 'the folded expression has the original code';
    is $entries->{'lib/Named.pm:4 swapped the branches of the conditional'}, 'Survived',
      'two different ordinary strings still produce different code';
};

done_testing;
