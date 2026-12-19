package StoredVerdicts;
use v5.36;
use Test::Mutation::Store;

## no critic (Subroutines::ProtectPrivateSubs)

# The verdicts of a cache file by mutant identifier, read with the readers of the store and without creating the file.
# A list of identifiers restricts the answer to the requested mutants.
# A SQLite path without a database reads the JSON cache of an earlier release beside it, whose verdicts name their source.
# A JSON path reads every valid verdict of the file.
# A missing file, a file of another format, and a malformed record count as absent.
sub load ( $path, $ids = undef ) {
    my $records;
    if ( $path =~ /[.]sqlite\z/ ) {
        my $db = Test::Mutation::Store::read_database($path);
        return Test::Mutation::Store::_stored( $db, 'verdict', $ids ) if $db;
        $records = Test::Mutation::Store::_identified(
            Test::Mutation::Store::_read( Test::Mutation::Store::_legacy_path($path) ) );
    }
    else { $records = Test::Mutation::Store::_verdicts( Test::Mutation::Store::_read($path) ) }
    return $records unless defined $ids;
    return { map { $_ => $records->{$_} } grep { exists $records->{$_} } @$ids };
}

1;
