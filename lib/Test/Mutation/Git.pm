package Test::Mutation::Git;
use v5.36;
use Cwd             ();
use File::Spec      ();
use Scalar::Util    ();
use Types::Standard qw(ArrayRef HashRef Int Str Tuple);
use Type::Params    qw(signature_for);
use Test::Mutation::Diff;
use Test::Mutation::Environment;
use Test::Mutation::Error;
use Test::Mutation::Pool;
use Test::Mutation::Try;

our $VERSION = '0.001';

my $WHOLE_FILE = 2**31;

signature_for changed => (
    positional => [ Str, Str ],
    returns    => HashRef [ ArrayRef [ Tuple [ Int, Int ] ] ],
);

sub changed ( $root, $revision ) {
    my $commit =
      _git( $root, $revision, 'rev-parse', '--verify', '--quiet', '--end-of-options', $revision . '^{commit}' );
    chomp $commit;

    # The options fix every part of the patch that the line reader depends on, whatever the diff settings of the user.
    # An inherited GIT_DIFF_OPTS overrides -U, so git runs without it.
    my $diff = Test::Mutation::Environment::scoped(
        { GIT_DIFF_OPTS => undef },
        sub {
            return _git(
                $root, undef, 'diff',
                qw(--no-color --no-ext-diff --no-textconv --text --relative -U0 --inter-hunk-context=0),
                qw(--src-prefix=a/ --dst-prefix=b/ --find-renames --submodule=short),
                $commit, q{--}
            );
        }
    );
    my $changed = Test::Mutation::Diff::changed_lines($diff);
    for my $path ( split /\0/, _git( $root, undef, 'ls-files', '--others', '--exclude-standard', '-z' ) ) {
        $changed->{$path} = [ [ 1, $WHOLE_FILE ] ];
    }
    return $changed;
}

sub _git ( $root, $revision, @arguments ) {
    my @command = ( 'git', '--no-optional-locks', '-C', $root, @arguments );
    my $cwd     = Cwd::getcwd();
    $cwd = File::Spec->file_name_is_absolute($root) ? $root : q{.} if !defined $cwd;
    my $attempt = Test::Mutation::Try::attempt( sub { return Test::Mutation::Pool::capture( \@command, $cwd ) } );
    if ( exists $attempt->{error} ) {
        my $error = $attempt->{error};
        if ( Scalar::Util::blessed($error) && $error->isa('Test::Mutation::Error') ) {
            Test::Mutation::Error::raise( 'git-unstartable', reason => $error->message )
              if $error->id eq 'process-unstartable';
            Test::Mutation::Error::raise( 'git-failed', command => $arguments[0], reason => $error->message )
              if $error->id eq 'process-wait-failed' || $error->id eq 'process-output-read-failed';
        }
        die $error;    ## no critic (ErrorHandling::RequireCarping)
    }
    my $result = $attempt->{value};
    Test::Mutation::Error::raise(
        'git-failed',
        command => $arguments[0],
        reason  => 'it passed the deadline of a probe'
    ) if $result->{timed_out};
    Test::Mutation::Error::raise(
        'git-failed',
        command => $arguments[0],
        reason  => 'its output passed the bound of a probe'
    ) if $result->{overflowed};
    return $result->{output} unless $result->{exit} || $result->{signal};
    Test::Mutation::Error::raise( 'revision-unknown', revision => $revision )
      if defined $revision && !$result->{signal} && $result->{exit} == 1;
    my $command  = $arguments[0];
    my ($reason) = split /\n/, $result->{errors};
    Test::Mutation::Error::raise( 'git-silent', command => $command ) if !defined $reason;
    $reason =~ s/\Amutation: (?=cannot start git: )//                 if $result->{exit} == 127;
    return Test::Mutation::Error::raise( 'git-failed', command => $command, reason => $reason );
}

1;

__END__

=head1 NAME

Test::Mutation::Git - ask Git which lines changed

=head1 SYNOPSIS

    my $changed = Test::Mutation::Git::changed( $root, 'origin/main' );

=head1 FUNCTIONS

=head2 changed

Returns, for each file under C<$root>, the line ranges that differ from the revision.
The diff options fix the prefixes, rename detection, and text handling, so the diff settings of the user don't change the result.
A copied file counts as a new file.
A file that Git does not track counts as changed from its first line to its last.
An unknown revision raises a usage error that names the revision.
An operational failure raises an environment error with the first line of the Git diagnostic.

=cut
