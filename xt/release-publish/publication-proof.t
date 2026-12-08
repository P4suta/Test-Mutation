use v5.36;
use Test2::V0;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp ();
use lib 't/lib';
use Gate;

my @source = qw(
  .github/workflows/publish-cpan.yml
  xt/release-publish/draft.rs
  xt/release-publish/pause.rs
);

sub read_file ($path) {
    open my $handle, '<:raw', $path or die "read $path: $!";
    local $/ = undef;
    return readline $handle;
}

sub write_file ( $path, $contents ) {
    open my $handle, '>:raw', $path or die "write $path: $!";
    print {$handle} $contents or die "write $path: $!";
    close $handle             or die "close $path: $!";
    return;
}

sub source_copy () {
    my $root = File::Temp::tempdir( CLEANUP => 1 );
    for my $path (@source) {
        my ($directory) = $path =~ m{\A(.+)/[^/]+\z};
        make_path("$root/$directory");
        copy( $path, "$root/$path" ) or die "copy $path: $!";
    }
    return $root;
}

sub replace_one ( $root, $path, $before, $after ) {
    my $contents = read_file("$root/$path");
    my $count    = $contents =~ s/\Q$before\E/$after/;
    is $count, 1, "the fixture changes one $path contract";
    write_file( "$root/$path", $contents );
    return;
}

sub generate ($root) {
    my $output = File::Temp::tempdir( CLEANUP => 1 );
    my $status = system( $^X, 'xt/bin/publication-proof-rules', $output, $root );
    return ( $status >> 8, "$output/PublicationRules.lean" );
}

subtest 'production publication rules generate one source-bound Lean module' => sub {
    my ( $status, $rules ) = generate( source_copy() );
    is $status, 0, 'the production sources satisfy the proof extractor';
    ok -f $rules, 'the extractor writes the publication rules';
    my $source = -f $rules ? read_file($rules) : q{};
    like $source, qr/def rejectedCode : Nat := 4/,                'the provider rejection code reaches Lean';
    like $source, qr/def ambiguousCode : Nat := 5/,               'the ambiguous provider code reaches Lean';
    like $source, qr/def notSubmittedCode : Nat := 6/,            'the no-request code reaches Lean';
    like $source, qr/def cleanupCodes : List Nat := \[1, 4, 6\]/, 'the workflow cleanup cases reach Lean';
    like $source, qr/def durableRetryStates : Bool := true/,      'the typed durable retry states reach Lean';
};

subtest 'source drift is rejected before proof checking' => sub {
    my @case = (
        [
            'draft state',
            'xt/release-publish/draft.rs',
            'PublicationState::Rejected | PublicationState::NotSubmitted => "recover"',
            'PublicationState::Rejected | PublicationState::NotSubmitted => "reconcile"'
        ],
        [
            'stage claimed action',
            'xt/release-publish/draft.rs',
            'PublicationState::Claimed => "submit",',
            'PublicationState::Claimed => "reconcile",'
        ],
        [
            'stage attempted and public actions',
            'xt/release-publish/draft.rs',
            "PublicationState::Attempted\n                | PublicationState::PublishedClaimed\n                | PublicationState::PublishedAttempted => \"reconcile\",",
            "PublicationState::Attempted\n                | PublicationState::PublishedClaimed\n                | PublicationState::PublishedAttempted => \"submit\","
        ],
        [
            'claim claimed action',
            'xt/release-publish/draft.rs',
            'PublicationState::Claimed => println!("action=submit"),',
            'PublicationState::Claimed => println!("action=reconcile"),'
        ],
        [
            'claim attempted and public actions',
            'xt/release-publish/draft.rs',
            "PublicationState::Attempted\n            | PublicationState::PublishedClaimed\n            | PublicationState::PublishedAttempted => println!(\"action=reconcile\"),\n            PublicationState::Empty => {",
            "PublicationState::Attempted\n            | PublicationState::PublishedClaimed\n            | PublicationState::PublishedAttempted => println!(\"action=submit\"),\n            PublicationState::Empty => {"
        ],
        [
            'begin claimed action',
            'xt/release-publish/draft.rs',
            "self.check_submission(&release, &digest)?;\n                println!(\"action=submit\");",
            "self.check_submission(&release, &digest)?;\n                println!(\"action=reconcile\");"
        ],
        [
            'begin attempted and public actions',
            'xt/release-publish/draft.rs',
            "PublicationState::Attempted\n            | PublicationState::PublishedClaimed\n            | PublicationState::PublishedAttempted => println!(\"action=reconcile\"),\n            PublicationState::Empty\n            | PublicationState::Staged",
            "PublicationState::Attempted\n            | PublicationState::PublishedClaimed\n            | PublicationState::PublishedAttempted => println!(\"action=submit\"),\n            PublicationState::Empty\n            | PublicationState::Staged"
        ],
        [
            'invalid candidate outcome',
            'xt/release-publish/pause.rs',
            'Err(error) if command == "publish" => Err(Failure::NotSubmitted(error))',
            'Err(error) if command == "publish" => Err(Failure::Invalid(error))'
        ],
        [
            'workflow cleanup codes',
            '.github/workflows/publish-cpan.yml',
            '1|6) outcome=not-submitted ;;',
            '6) outcome=not-submitted ;;'
        ],
        [
            'durable cleanup command',
            '.github/workflows/publish-cpan.yml',
            'draft retry-rejected "$outcome"',
            'draft retry-rejected'
        ],
    );
    for my $case (@case) {
        my $root = source_copy();
        replace_one( $root, @$case[ 1 .. 3 ] );
        my ($status) = generate($root);
        isnt $status, 0, "$case->[0] drift is rejected";
    }
    Gate::checked( 'publication proof drift fixtures', scalar @case, at_least => 10 );
};

subtest 'the maintained proof gate checks publication transitions' => sub {
    my $runner = read_file('xt/bin/check-measurement-proofs');
    like $runner, qr/Publication[.]lean/,          'the proof runner copies the publication model';
    like $runner, qr/PublicationContracts[.]lean/, 'the proof runner copies the publication contracts';
    like $runner, qr/publication-proof-rules/,     'the proof runner extracts production publication rules';
    my $checker = read_file('xt/proofs/check.pl');
    like $checker, qr/checked\('Publication'\)/, 'the kernel checks the publication model';
    like $checker, qr/verify_axioms\( 'PublicationContracts', 'Publication'/,
      'the proof gate inspects publication theorem axioms';
};

done_testing;
