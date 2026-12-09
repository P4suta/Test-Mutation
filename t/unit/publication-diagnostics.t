use v5.36;
use Test2::V0;
use Test::Mutation::CLI;
use Test::Mutation::Error;
use Test::Mutation::Report::Publication::Failure;

sub failure ( $id, $path ) {
    return dies { Test::Mutation::Error::raise( $id, path => $path, reason => 'injected' ) };
}

my $primary  = failure( 'file-unrenamable', 'primary' );
my $rollback = failure( 'file-unremovable', 'rollback' );
my $release  = failure( 'file-unclosable',  'reports' );

subtest 'locked operation failures retain the identity and role of each exception' => sub {
    my $class = 'Test::Mutation::Report::Publication::Failure';
    is $class->from_locked_operation( undef, undef ), undef, 'a successful operation and release have no error';
    ref_is $class->from_locked_operation( $primary, undef ),    $primary, 'a lone primary failure retains its identity';
    ref_is $class->from_locked_operation( undef,    $release ), $release, 'a lone release failure retains its identity';
    my $combined = $class->from_locked_operation( $primary, $release );
    is $combined->outcome, 'Unchanged', 'a failed read leaves the generation unchanged';
    ref_is $combined->primary, $primary, 'the primary exception determines the headline';
    ref_is $combined->release, $release, 'the release exception stays secondary';
    like dies { $class->new( outcome => 'Unchanged', primary => $primary, release_error => $release ) },
      qr/takes no argument release_error/, 'a misspelled release field cannot silently discard the secondary failure';
};

my $indeterminate = Test::Mutation::CLI->can('_publication_failure')
  ->( { outcome => 'Indeterminate', primary => $primary, rollback => $rollback }, { error => $release } );
is Test::Mutation::CLI->can('_failure')->( $indeterminate, 'run' ),
  {
    status => 5,
    text   => join( q{},
        "mutation: cannot rename primary: injected\n",
        "mutation: report publication left the public generation indeterminate\n",
        "mutation: rollback also failed: cannot remove rollback: injected\n",
        "mutation: report lock release also failed: cannot close reports: injected\n" )
  },
  'an indeterminate publication keeps its primary headline and both secondary failures';

my $unchanged = Test::Mutation::CLI->can('_publication_failure')
  ->( { outcome => 'Unchanged', primary => $primary }, { error => $release } );
is Test::Mutation::CLI->can('_failure')->( $unchanged, 'run' ),
  {
    status => 5,
    text   => join( q{},
        "mutation: cannot rename primary: injected\n",
        "mutation: report publication left the preceding generation unchanged\n",
        "mutation: report lock release also failed: cannot close reports: injected\n" )
  },
  'an unchanged publication reports its known state without inventing a rollback failure';

my $committed = Test::Mutation::CLI->can('_publication_failure')->( { outcome => 'Committed' }, { error => $release } );
is Test::Mutation::CLI->can('_failure')->( $committed, 'run' ),
  {
    status => 5,
    text   => join( q{},
        "mutation: cannot close reports: injected\n",
        "mutation: report publication committed the new generation\n" )
  },
  'a release failure after commit retains the known committed state';

done_testing;
