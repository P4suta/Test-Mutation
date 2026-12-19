use v5.36;
use Test2::V0;
use File::Temp ();
use JSON::PP   ();
use lib 't/e2e/lib';
use Fixture qw(copy_of write_file);
use Fcntl   qw(:flock);
use Test::Mutation::Record;
use Test::Mutation::Runner;
use Test::Mutation::Settings;
use Test::Mutation::Store;
use lib 't/lib';
use PhysicalPath;
use StoredVerdicts;
use Test::Mutation::Store::Key;
use Test::Mutation::Status;

# Parallel test processes draw the same temporary names from the date seed of Test2, so removed directories stay in a private root.
local @ENV{qw(TMPDIR TMP TEMP)} = ( PhysicalPath::temporary() ) x 3;

my $dir = File::Temp::tempdir( CLEANUP => 1 );

{
    my $parent = File::Temp::tempdir( CLEANUP => 1 );
    my $empty  = "$parent/empty";
    mkdir $empty or die "mkdir $empty: $!";
    write_file( "$parent/neighbor", "outside the project\n" );
    is(
        Test::Mutation::Store::Key::tree( $empty, ['../..'] ),
        Test::Mutation::Store::Key::digest(),
        'an empty project has no file or directory inputs'
    ) or do { done_testing; exit 1 };
}

sub record (%fields) {
    return {
        inputs    => 'k',
        status    => 'Killed',
        reason    => undef,
        detail    => 't/a.t failed',
        by        => 't/a.t',
        tests_run => 1,
        duration  => 0.5,
        code      => undef,
        %fields
    };
}

sub begin_verification ( $path, $ids ) {
    my $snapshot = Test::Mutation::Store::verification_snapshot( $path, $ids );
    return Test::Mutation::Store::begin_verification( $path, $ids, $snapshot->{generation} );
}

{
    my $path            = "$dir/first/measurement.sqlite";
    my $completed       = record( path => 'lib/Calc.pm', source => 'measured' );
    my $checkpoint      = Test::Mutation::Store::checkpoints($path);
    my $acknowledgement = $checkpoint->( 'first', $completed, 0 );
    is(
        [ $acknowledgement, StoredVerdicts::load($path) ],
        [ 1,                { first => $completed } ],
        'a nonblocking checkpoint acknowledges the verdict visible to the next reader'
    ) or do { done_testing; exit 1 };
}

sub write_text ( $name, $text ) {
    open my $handle, '>', "$dir/$name" or die "open: $!";
    print {$handle} $text or die "print: $!";
    close $handle         or die "close: $!";
    return "$dir/$name";
}

subtest 'a key depends on every part and on the order of the parts' => sub {
    my $key = Test::Mutation::Store::Key::digest( 'a', 'b' );
    like $key, qr/\A[0-9a-f]{64}\z/, 'a key is a digest';
    is Test::Mutation::Store::Key::digest( 'a', 'b' ), $key, 'equal parts give an equal key';
    isnt Test::Mutation::Store::Key::digest( 'a', 'c' ), $key, 'a changed part changes the key';
    isnt Test::Mutation::Store::Key::digest( 'b', 'a' ), $key, 'the order matters';
    isnt Test::Mutation::Store::Key::digest('ab'), Test::Mutation::Store::Key::digest( 'a', 'b' ),
      'parts do not run together';
    like Test::Mutation::Store::Key::digest("\x{3042}"), qr/\A[0-9a-f]{64}\z/, 'a part outside ASCII is accepted';
};

subtest 'records survive a round trip' => sub {
    my $path    = "$dir/nested/cache.json";
    my %records = (
        aaaaaaaaaaaa => record(),
        bbbbbbbbbbbb => record( status => 'Survived', detail => undef, by => undef, code => 'c' x 64 ),
        cccccccccccc => record(
            status => 'Ignored',
            reason => 'same-code-as-original',
            detail => 'compiles to the same code as the original',
            by     => undef
        ),
        dddddddddddd => record( status => 'CompileError', reason => 'compile-phase' ),
    );
    is Test::Mutation::Store::save( $path, \%records ), 4,         'save returns the number of stored records';
    is StoredVerdicts::load($path),                     \%records, 'the loaded records equal the saved records';
    my $selected = 'bbbbbbbbbbbb';
    is StoredVerdicts::load( $path, [ 'ffffffffffff', $selected ] ), { $selected => $records{$selected} },
      'a JSON lookup returns the requested verdict and omits missing and unrequested identifiers';
    is StoredVerdicts::load( $path, [] ), {}, 'an empty selection returns no JSON verdicts';

    open my $handle, '<', $path or die "open: $!";
    my $text = do { local $/ = undef; readline $handle };
    close $handle or die "close: $!";
    unlike $text, qr/"[^"]*(?:key|token|secret|password|credential|auth)[^"]*":/i,
      'no field has a name that a secret scanner reads as a credential';
};

subtest 'the cache keeps the statuses that the catalog marks as stable' => sub {
    my $path = "$dir/partial.json";
    my @rows = Test::Mutation::Status::rows()->@*;
    Test::Mutation::Store::save( $path,
        { map { $_->name => record( status => $_->name, reason => $_->reasons->[0] ) } @rows } );
    is [ sort keys StoredVerdicts::load($path)->%* ], [qw(CompileError Ignored Killed NoCoverage Survived)],
      'a result that depends on the machine or on an unfinished run is left out';
    is [ sort map { $_->name } grep { $_->cached } @rows ], [qw(CompileError Ignored Killed NoCoverage Survived)],
      'and the catalog names the same statuses';
};

subtest 'an unusable file is an empty cache' => sub {
    is StoredVerdicts::load("$dir/missing.json"),                         {}, 'a missing file';
    is StoredVerdicts::load( write_text( 'broken.json', '{ not json' ) ), {}, 'a file that is not JSON';
    my $format = Test::Mutation::Store::format_version();
    my $valid  = '{"inputs":"k","status":"Killed","reason":null,"detail":null,"by":null,"tests_run":1,"duration":1,'
      . '"code":null}';
    my $reasonless = $valid =~ s/"Killed"/"Timeout"/r;
    my $old        = '{"inputs":"k","status":"Killed","reason":null,"by":null,"tests_run":1,"duration":1,"code":null}';
    is StoredVerdicts::load( write_text( 'version.json', qq({"version":2,"mutants":{"aaaaaaaaaaaa":$old}}) ) ),
      {}, 'a file of the earlier format, whose reasons are sentences';
    is StoredVerdicts::load( write_text( 'list.json', qq({"version":$format,"mutants":[]}) ) ), {},
      'a file whose records are a list';
    is StoredVerdicts::load( write_text( 'array.json', '[1]' ) ), {}, 'a file that holds a list';
    my $records = qq({"version":$format,"mutants":{"aaaaaaaaaaaa":{"inputs":"k"},"bbbbbbbbbbbb":$valid,)
      . qq("cccccccccccc":$reasonless}});
    is [ keys StoredVerdicts::load( write_text( 'record.json', $records ) )->%* ], ['bbbbbbbbbbbb'],
      'a malformed record and a record without the reason of its status are left out';
};

subtest 'partial baseline writes retain independent observations and measured verdicts' => sub {
    my $facts = {
        inputs    => 'one',
        includes  => ['lib'],
        duration  => 0.25,
        files     => { 'lib/One.pm' => { traced => 1, hits => { 2 => 1 } } },
        breakable => { 'lib/One.pm' => { 2      => 1 } }
    };
    my $other  = { %$facts, inputs => 'two', files => {}, breakable => {} };
    my $build  = [ 'perl', 'Makefile.PL' ];
    my $first  = { 't/one.t' => $facts, 't/two.t' => $other };
    my $update = { 't/one.t' => undef, 't/three.t' => $facts };
    my $kept   = { 't/two.t' => $other, 't/three.t' => $facts };
    for my $format (qw(json sqlite)) {
        subtest $format => sub {
            my $path  = "$dir/originals.$format";
            my $prior = record();
            Test::Mutation::Store::save( $path, { prior => $prior }, undef, {}, { build => $build, tests => $first } );
            is $prior, record(), 'saving a verdict preserves absent source fields in the caller';
            is Test::Mutation::Store::originals($path), { build => $build, tests => $first },
              'build arguments, duration and traced lines survive a round trip';
            Test::Mutation::Store::save( $path, {}, undef, {}, { build => [], tests => $update } );
            is Test::Mutation::Store::originals($path), { build => [], tests => $kept },
              'a partial write replaces the build, adds a new test and forgets the invalid observation';
            Test::Mutation::Store::save( $path, {}, undef, {}, { build => $build, tests => {}, reset => 1 } );
            is Test::Mutation::Store::originals($path), { build => $build, tests => {} },
              'a reset clears every original even when no replacement tests are supplied';
            is StoredVerdicts::load($path), { prior => record() }, 'baseline updates preserve verdicts';
        };
    }
    my $broken = JSON::PP->new->encode(
        {
            version => Test::Mutation::Store::format_version(),
            build   => 'invalid',
            tests   => { valid => $facts, malformed => { %$facts, duration => [] } },
        }
    );
    is Test::Mutation::Store::originals( write_text( 'broken-originals.json', $broken ) ),
      { build => [], tests => { valid => $facts } }, 'malformed observations or build arguments cannot be reused';
    isa_ok dies { Test::Mutation::Store::originals( "$dir/originals.json", 'extra' ) }, ['Error::TypeTiny'],
      'the original lookup checks its path arguments';
};

subtest 'an interrupted verification repeats its exact pending sample' => sub {
    my $path  = "$dir/verification/measurement.sqlite";
    my @ids   = map { sprintf '%012x', $_ } 1 .. 151;
    my $first = begin_verification( $path, \@ids );
    is scalar $first->{ids}->@*, 4, 'the pending sample keeps the verification size';
    is begin_verification( $path, [ reverse @ids ] ), $first,
      'the same inventory repeats the pending token, generation, and identifiers';

    my @changed = ( @ids[ 1 .. $#ids ], 'ffffffffffff' );
    my $next    = begin_verification( $path, \@changed );
    isnt $next->{token},    $first->{token},      'a changed inventory replaces the pending sample';
    is $next->{generation}, $first->{generation}, 'inventory selection does not change cache content identity';
    my %available = map { $_ => 1 } @changed;
    ok !grep( { !$available{$_} } $next->{ids}->@* ), 'the replacement contains only current identifiers';
    ok !Test::Mutation::Store::finish_verification( $path, $first ), 'a stale completion cannot clear the replacement';
    is begin_verification( $path, \@changed ), $next, 'the replacement remains pending after stale completion';

    for my $field (qw(sequence token)) {
        my $mixed = { %$next, $field => $first->{$field} };
        ok !Test::Mutation::Store::finish_verification( $path, $mixed ),
          "completion requires the pending $field even when the other fields match";
    }

    ok Test::Mutation::Store::finish_verification( $path,  $next ), 'the current sample completes once';
    ok !Test::Mutation::Store::finish_verification( $path, $next ), 'completion is idempotent';
    my $later = begin_verification( $path, \@changed );
    isnt $later->{token}, $next->{token}, 'the next completed cycle advances to another token';
};

subtest 'verification outcomes apply only to their observed cache generation' => sub {
    my $late_path = "$dir/late-rejection/measurement.sqlite";
    my $record    = record( path => 'lib/Changed.pm', source => 'observed' );
    Test::Mutation::Store::save( $late_path, { aaaaaaaaaaaa => $record } );
    my $accepted = begin_verification( $late_path, ['aaaaaaaaaaaa'] );
    ok Test::Mutation::Store::finish_verification( $late_path, $accepted ), 'an agreement completes its sample';
    my $pending = begin_verification( $late_path, ['aaaaaaaaaaaa'] );
    ok Test::Mutation::Store::finish_verification( $late_path, $accepted, 0 ),
      'a late rejection invalidates the cache generation that it observed';
    is StoredVerdicts::load($late_path), {}, 'a late rejection removes a known-bad cached verdict';
    isnt begin_verification( $late_path, ['aaaaaaaaaaaa'] ), $pending,
      'a late rejection clears a pending sample of the invalidated generation';

    my $changed_path = "$dir/changed-generation/measurement.sqlite";
    Test::Mutation::Store::save( $changed_path, { aaaaaaaaaaaa => $record } );
    my $stale   = begin_verification( $changed_path, ['aaaaaaaaaaaa'] );
    my $updated = { aaaaaaaaaaaa => { %$record, inputs => 'updated' } };
    Test::Mutation::Store::save( $changed_path, $updated );
    my $snapshot = Test::Mutation::Store::verification_snapshot( $changed_path, ['aaaaaaaaaaaa'] );
    my $mixed    = { %$stale, generation => $snapshot->{generation} };
    ok !Test::Mutation::Store::finish_verification( $changed_path, $mixed ),
      'the current cache generation cannot complete a sample pending for earlier content';
    my $current = begin_verification( $changed_path, ['aaaaaaaaaaaa'] );
    isnt $current->{generation}, $stale->{generation}, 'a cache update changes its content generation';
    ok !Test::Mutation::Store::finish_verification( $changed_path, $stale, 0 ),
      'a rejection cannot invalidate another cache generation';
    is StoredVerdicts::load($changed_path), $updated, 'a stale rejection preserves replacement verdicts';
    is begin_verification( $changed_path, ['aaaaaaaaaaaa'] ), $current,
      'a stale rejection preserves the replacement pending sample';
};

subtest 'verification begins only for the atomically loaded cache generation' => sub {
    my $path    = "$dir/verification-snapshot/measurement.sqlite";
    my $id      = 'aaaaaaaaaaaa';
    my $earlier = record( path => 'lib/Changed.pm', source => 'earlier' );
    my $current = { %$earlier, inputs => 'current', source => 'current' };
    Test::Mutation::Store::save( $path, { $id => $earlier } );

    my $stale = Test::Mutation::Store::verification_snapshot( $path, [$id] );
    is $stale->{records}, { $id => $earlier }, 'the snapshot returns the records read for its generation';
    Test::Mutation::Store::save( $path, { $id => $current } );
    my $latest = Test::Mutation::Store::verification_snapshot( $path, [$id] );
    isnt $latest->{generation}, $stale->{generation}, 'a later write changes the loaded generation';

    my $pending = Test::Mutation::Store::begin_verification( $path, [$id], $latest->{generation} );
    is Test::Mutation::Store::begin_verification( $path, [$id], $stale->{generation} ), undef,
      'records from an older snapshot cannot start verification for current content';
    is Test::Mutation::Store::begin_verification( $path, [$id], $latest->{generation} ), $pending,
      'rejecting a stale snapshot leaves the current pending sample unchanged';
};

subtest 'rejecting a sample invalidates verdicts and pending state atomically' => sub {
    my $path     = "$dir/rejected-verification/measurement.sqlite";
    my $record   = record( path => 'lib/Changed.pm', source => 'current' );
    my $records  = { aaaaaaaaaaaa => $record };
    my $original = {
        inputs    => 'baseline',
        includes  => [],
        duration  => 0.25,
        files     => {},
        breakable => {}
    };
    my $originals = { build => [ 'perl', 'Makefile.PL' ], tests => { 't/a.t' => $original } };
    Test::Mutation::Store::save( $path, $records, undef, {}, $originals );
    my $pending = begin_verification( $path, [ keys %$records ] );
    my $db      = Test::Mutation::Store::database($path);
    $db->do(
        q{CREATE TRIGGER reject_verification_finish BEFORE INSERT ON setting WHEN NEW.id = 'cache-verification' AND instr(NEW.data, 'pending') = 0 BEGIN SELECT RAISE(ABORT,'rejected finish'); END}
    );
    like dies { Test::Mutation::Store::finish_verification( $path, $pending, 0 ) }, qr/rejected finish/,
      'a failed invalidation reports its database error';
    is StoredVerdicts::load($path),             $records,         'rollback keeps every verdict';
    is Test::Mutation::Store::originals($path), $originals,       'rollback keeps the baseline observations and build';
    is begin_verification( $path, [ keys %$records ] ), $pending, 'rollback keeps the exact pending sample';
    $db->do('DROP TRIGGER reject_verification_finish');
    ok Test::Mutation::Store::finish_verification( $path, $pending, 0 ),
      'a completed rejection commits one invalidation';
    is StoredVerdicts::load($path), {}, 'the completed rejection removes every verdict';
    is Test::Mutation::Store::originals($path), { build => [], tests => {} },
      'the completed rejection removes every reusable baseline observation';
};

subtest 'completed samples cover a stable inventory within one rotation' => sub {
    my $path  = "$dir/verification-rotation/measurement.sqlite";
    my $empty = begin_verification( $path, [] );
    is $empty->{ids},                   [],     'verification of an empty inventory returns an empty sample';
    is begin_verification( $path, [] ), $empty, 'a retry recovers the same pending empty sample';
    ok Test::Mutation::Store::finish_verification( $path, $empty ), 'the empty verification can complete';
    my @ids    = map { sprintf '%012x', $_ } 1 .. 151;
    my $cycles = 38;
    for ( 1 .. 7 ) {
        my $sample = begin_verification( $path, \@ids );
        Test::Mutation::Store::finish_verification( $path, $sample );
    }
    for my $round ( 1, 2 ) {
        my %seen;
        for ( 1 .. $cycles ) {
            my $sample = begin_verification( $path, \@ids );
            $seen{$_} = 1 for $sample->{ids}->@*;
            Test::Mutation::Store::finish_verification( $path, $sample );
        }
        is [ sort keys %seen ], \@ids, "bounded rotation $round verifies every reusable verdict";
    }
    my $sequence = 4_611_686_018_427_387_904;
    my $offset   = ( ( ( $sequence - 1 ) % @ids ) * 4 ) % @ids;
    my @expected = map { $ids[ ( $offset + $_ ) % @ids ] } 0 .. 3;
    is Test::Mutation::Store::_rotating_sample( \@ids, $sequence ), \@expected,    ## no critic (Subroutines::ProtectPrivateSubs)
      'a persisted sequence cannot overflow the rotation offset';
};

subtest 'writing an inventory checks each known source while holding the writer lock' => sub {
    my $file    = "$dir/inventory.json";
    my $current = record( path => 'lib/Changed.pm',   source => 'current' );
    my $distant = record( path => 'lib/Elsewhere.pm', source => 'other' );
    my $legacy  = record();
    my %records = (
        current => $current,
        other   => $distant,
        legacy  => $legacy,
        stale   => record( path => 'lib/Changed.pm', source => 'earlier' ),
        removed => $legacy,
    );
    Test::Mutation::Store::save( $file, \%records );
    my $available = sub {
        open my $another, '>>', "$file.lock" or die "open: $!";
        my $obtained = flock $another, LOCK_EX | LOCK_NB;
        close $another or die "close: $!";
        return $obtained ? 1 : 0;
    };
    my @during_write;
    my $merge = Test::Mutation::Store->can('_merge_records');
    no warnings 'redefine';
    local *Test::Mutation::Store::_merge_records = sub (@arguments) {    ## no critic (Variables::ProtectPrivateVars)
        push @during_write, $available->();
        return $merge->(@arguments);
    };
    is Test::Mutation::Store::save( $file, {}, [qw(current other legacy stale)], { 'lib/Changed.pm' => 'current' } ),
      3, 'a removed mutant and a verdict with outdated source bytes leave the inventory';
    is StoredVerdicts::load($file), { current => $current, other => $distant, legacy => $legacy },
      'a matching source, an unexamined source and a record without source metadata survive';
    is \@during_write, [0], 'a competing handle cannot acquire the same lock while the inventory is updated';
    ok $available->(), 'the next writer can acquire the lock after publication';
};

subtest 'the cache format is reproducible' => sub {
    my $file = "$dir/format.json";
    Test::Mutation::Store::save( $file, {} );
    open my $input, '<:raw', $file or die "open: $!";
    my $json = do { local $/ = undef; readline $input };
    close $input or die "close: $!";
    my ($version) = $json =~ /"version":([1-9][0-9]*)/;
    ok defined $version, 'the written format has a positive schema version';
    is Test::Mutation::Store::format_version(), $version, 'the cache fingerprint uses the version written to disk';
    isa_ok dies { Test::Mutation::Store::format_version('extra') }, ['Error::TypeTiny'],
      'the format takes no arguments';
};

# These checks use the cache between the runner's original-test and measurement stages.
## no critic (Subroutines::ProtectPrivateSubs)
subtest 'a site keeps its fingerprint while the edits stay on other lines' => sub {
    my $project      = File::Temp::tempdir( CLEANUP => 1 );
    my $line         = 'sub inc { return $_[0] + 1 } 1;';
    my $fingerprints = sub ($source) {
        write_file( "$project/lib/Last.pm", $source );
        my $analysis = Test::Mutation::Runner::analyze( Test::Mutation::Settings::of_call( { root => $project } ) );
        my $run      = { sources => $analysis->{sources} };
        return [ map { Test::Mutation::Runner::_site_fingerprint( $run, $_ ) } $analysis->{mutants}->@* ];
    };
    my $before = $fingerprints->("package Last;\n$line");
    ok $before->@* >= 2, 'the last line holds several sites';
    is $fingerprints->("package Last;\n# moved\n$line"), $before,
      'a line before the sites keeps every fingerprint, even on a last line without a newline';
    is $fingerprints->("package Last;\n$line\n# after\n"), $before, 'a line after the sites keeps every fingerprint';
    is $fingerprints->("package Last;\n\t  $line"), $before, 'an indented line keeps the fingerprints of its sites';
    my $body = "package Last;\nsub inc {\n    my \$n = shift;\n    return \$n + 1;\n}\n1;\n";
    is $fingerprints->( $body =~ s/^/    /mgr ), $fingerprints->($body),
      'an indented body keeps the fingerprint of every site that spans its lines';
    is $fingerprints->("$body# after\n"), $fingerprints->($body),
      'a line after a body keeps the fingerprint of a site that starts at the end of a line';
    isnt $fingerprints->("package Last;\n$line # changed"), $before,
      'a change on the line of a site changes its fingerprint';
};

subtest 'each saved verdict requires the observations that justify its status' => sub {
    my $project = copy_of('calc');
    write_file( "$project/lib/Fixed.pm",
        "package Fixed;\nsub sum { return \$_[0] + 1 }    ## no mutate (arithmetic): the increment is fixed\n1;\n" );
    my $config   = Test::Mutation::Settings::of_call( { root => $project } );
    my $analysis = Test::Mutation::Runner::analyze($config);
    my ( $hit, $uncovered, $unknown, $unrelated, $unrecorded ) =
      grep { $_->path eq 'lib/Calc.pm' } $analysis->{mutants}->@*;
    my ($excluded) = grep { $_->suppressed } $analysis->{mutants}->@*;
    my $run =
      { root => $project, project => $project, config => $config, perl => $^X, sources => $analysis->{sources} };
    my $baseline = {
        tests => {
            't/00-volatile.t' => { reusable => 0 },
            map { $_ => { reusable => 1, files => { 'lib/Calc.pm' => {} } } } qw(t/add.t t/sign.t)
        }
    };
    $run->{test_paths} = [ sort keys $baseline->{tests}->%* ];
    my $cache = Test::Mutation::Runner::_open_cache( $run, $baseline );
    is [ sort keys $cache->{facts}->%* ], [qw(t/add.t t/sign.t)],
      'an unusable observation before the passing tests does not hide their input digests';
    my @through_detector = qw(t/add.t t/sign.t);
    my $key              = sub ( $status, $detector, @tests ) {
        return Test::Mutation::Runner::_verdict_key( $cache, $hit, \@tests, $status, $detector );
    };
    my $detected = $key->( 'Killed', 't/sign.t', @through_detector );
    like $detected, qr/\A[0-9a-f]{64}\z/, 'a later detector has a reusable verdict key';
    is $key->( 'Killed', 't/sign.t', @through_detector, 't/later.t' ), $detected,
      'a test after the first failure contributes no inputs to the cached verdict';
    is $key->( 'Killed', 't/sign.t', 't/earlier.t', @through_detector ), undef,
      'a test before the first failure must have known inputs';
    isnt $key->( 'Survived', undef, @through_detector ), $detected,
      'a passing suite and a failure on its last test have different verdict keys';
    like $key->( 'NoCoverage', undef ), qr/\A[0-9a-f]{64}\z/,
      'a run without covering tests stores its NoCoverage verdict';
    is $key->( 'NoCoverage', undef, 't/add.t' ), undef,
      'tests that never loaded the mutant leave a verdict that a run without them would not repeat';

    my $trial = sub ( $status, $detector, @tests ) {
        return Test::Mutation::Runner::_trial_key( $run, $cache, $hit, \@tests, $status, $detector );
    };
    my $tried = $trial->( 'Killed', 't/sign.t', @through_detector );
    like $tried, qr/\A[0-9a-f]{64}\z/, 'a detector after the first covering test keys its trial verdict';
    isnt $tried, $detected, 'a trial verdict and a verdict of the normal order have different keys';
    is $trial->( 'Survived', 't/sign.t', @through_detector ), undef, 'only a detected mutant keeps a trial key';
    is $trial->( 'Killed', 't/00-volatile.t', 't/add.t', 't/00-volatile.t' ), undef,
      'a detector without known inputs keys no trial verdict';
    is $trial->( 'Killed', 't/add.t', @through_detector ), undef, 'the first covering test is no trial';
    {
        local $run->{config} = Test::Mutation::Settings::of_call( { root => $project, detector_trials => 0 } );
        is $trial->( 'Killed', 't/sign.t', @through_detector ), undef, 'a run without trials reads no trial key';
    }

    my %facts   = $cache->{facts}->%*;
    my $changed = sub ( $seen, @tests ) { Test::Mutation::Runner::_changed_test( $cache, $seen, \@tests ) };
    is $changed->( \%facts, 't/00-volatile.t', @through_detector ), undef,
      'a survivor whose tests kept their inputs tries no test';
    is $changed->( { 't/add.t' => $facts{'t/add.t'} }, 't/00-volatile.t', @through_detector ), 't/sign.t',
      'a test that the survivor never ran comes first, and a test without known inputs never does';
    is $changed->( { %facts, 't/add.t' => 'other inputs' }, @through_detector ), 't/add.t',
      'a test whose inputs changed comes first';

    my $site    = Test::Mutation::Runner::_site_fingerprint( $run, $hit );
    my $suggest = sub ( $sites, @own ) {
        local $cache->{records} = { map { ( $hit->id => $_ ) } @own };
        return Test::Mutation::Runner::_suggested_detector( $run, $cache, $hit, \@through_detector, $sites );
    };
    my $killed   = sub ($test) { return { status => 'Killed', by => $test } };
    my $survivor = { status => 'Survived', test_facts => {} };
    is $suggest->( { $site => [ $killed->('t/add.t') ] }, $killed->('t/sign.t') ), 't/sign.t',
      'the stored verdict of the mutant outranks the verdicts of its site';
    is $suggest->( { $site => [ $killed->('t/sign.t'), $killed->('t/sign.t') ] } ), 't/sign.t',
      'two moved sites with one detector name it';
    is $suggest->( { $site => [ $killed->('t/sign.t'), $killed->('t/add.t') ] } ), undef,
      'two moved sites with two detectors name none';
    is $suggest->( { $site => [$survivor] } ),               't/add.t', 'a moved survivor names its first new test';
    is $suggest->( { $site => [ $survivor, $survivor ] } ),  undef,     'two moved survivors name no test';
    is $suggest->( {}, { status => 'Timeout' } ),            undef,     'a verdict without test facts names no test';
    is $suggest->( { other => [ $killed->('t/sign.t') ] } ), undef,     'the verdicts of another site name no test';
    my @entries;

    for my $case (
        [ $excluded,   'Ignored',    'suppressed', undef,             [] ],
        [ $unknown,    'Killed',     undef,        't/00-volatile.t', ['t/00-volatile.t'] ],
        [ $unrelated,  'Killed',     undef,        't/sign.t',        ['t/add.t'] ],
        [ $unrecorded, 'Killed',     undef,        't/add.t',         ['t/add.t'] ],
        [ $hit,        'Killed',     undef,        't/add.t',         ['t/add.t'] ],
        [ $uncovered,  'NoCoverage', 'not-loaded', undef,             [] ],
      )
    {
        my ( $mutant, $status, $reason, $by, $tests ) = @$case;
        push @entries,
          {
            mutant     => $mutant,
            status     => $status,
            reason     => $reason,
            by         => $by,
            covered_by => $tests,
            tests_run  => scalar @$tests,
            duration   => 1,
            detail     => undef,
          };
    }
    my @external = map { write_text( "cached-compiler-$_.txt", "$_\n" ) } qw(first second);
    my %compiler = map { $_ => Test::Mutation::Store::Key::file($_) } @external;
    my $code     = Test::Mutation::Store::Key::digest('deparsed mutant');
    $run->{compiler_of_mutant}                  = { $hit->id => \%compiler, $uncovered->id => {} };
    $run->{code_of_mutant}                      = { $hit->id => $code };
    $run->{unbound_compiler}{ $unrecorded->id } = 1;
    my @settled = map { Test::Mutation::Runner::_save_observation( $run, $cache, $_ ) } @entries;
    is \@settled, [ (1) x @entries ], 'stored verdicts and ineligible verdicts both acknowledge the checkpoint';
    $cache->{records} = StoredVerdicts::load( $cache->{path} );
    is [ sort keys $cache->{records}->%* ], [ sort map { $_->id } $hit, $uncovered ],
      'only verdicts with verified inputs and eligible detectors enter the cache';
    my $snapshot_ids = sub ( $narrowed, $mutants ) {
        local $run->{narrowed} = $narrowed;
        my $snapshot = Test::Mutation::Runner::_open_cache( $run, $baseline, $mutants );
        return [ sort keys $snapshot->{records}->%* ];
    };
    my @stored = sort $hit->id, $uncovered->id;
    is $snapshot_ids->( 0, [$hit] ), \@stored,     'a whole run sees records outside its current inventory';
    is $snapshot_ids->( 1, [$hit] ), [ $hit->id ], 'a narrowed run reads only the selected cache record';
    is $snapshot_ids->( 1, [] ),     [],           'an empty selection reads no cache records';
    is $snapshot_ids->( 1, undef ),  \@stored,     'a caller without an identifier list gets the complete snapshot';
    my $prior_key = $cache->{records}{ $hit->id }{inputs};
    $cache->{records}{ $hit->id }{inputs} = 'older input';
    my $reuse = sub ( $context, $mutant, $tests ) {
        return Test::Mutation::Runner::_reused_entry( $run, $context, $mutant, $tests );
    };
    is $reuse->( $cache, $hit, ['t/add.t'] ), undef, 'a recorded detection with changed inputs must be measured again';
    $cache->{records}{ $hit->id }{inputs} = $prior_key;
    my $proof = delete $cache->{records}{ $hit->id }{compiler_inputs};
    is $reuse->( $cache, $hit, ['t/add.t'] ), undef,
      'a legacy detection with unverified module imports needs new tests';
    $cache->{records}{ $hit->id }{compiler_inputs} = $proof;
    my %existing = ( $project => Test::Mutation::Store::Key::digest('previous compiler input') );
    $run->{compiler_inputs} = {%existing};
    $run->{code_of_mutant}  = {};

    for my $path (@external) {
        local $cache->{records}{ $hit->id }{compiler_inputs} = { %compiler, $path => 'changed' };
        is $reuse->( $cache, $hit, ['t/add.t'] ), undef, 'a changed compiler input invalidates the verdict';
        is $run->{compiler_inputs}, \%existing, 'a rejected verdict contributes no compiler inputs to the report';
    }
    is $reuse->( $cache, $hit, ['t/add.t'] )->{by},       't/add.t', 'the verified detecting test is retained';
    is $run->{compiler_inputs}, { %existing, %compiler }, 'a reused verdict retains every verified compiler input';
    is $run->{code_of_mutant}{ $hit->id }, $code, 'the cached comparison restores the deparsed code identity';
    is $run->{reused},                     1,     'only the accepted verdict counts as reused';
    my $binding = Test::Mutation::Mutant->new( $hit->%*, introduced_call => [ 'Calc::adjust', $hit->start ] );
    is $reuse->( $cache, $binding, ['t/add.t'] ), undef,
      'a candidate that probes a different function needs fresh tests';
    my $scope = Test::Mutation::Mutant->new( $hit->%*, scope => [ $hit->scope->[0], $hit->scope->[1] + 1 ] );
    is $reuse->( $cache, $scope, ['t/add.t'] ), undef, 'a different covering statement needs fresh observations';
    my $description = Test::Mutation::Mutant->new( $hit->%*, description => 'Reworded replacement description' );
    is $reuse->( $cache, $description, ['t/add.t'] )->{by}, 't/add.t',
      'rewording the description preserves the detection';
    is $reuse->( $cache, $uncovered, [] )->{status}, 'NoCoverage', 'unchanged inputs can reuse an uncovered result';
    is $reuse->( $cache, $uncovered, ['t/add.t'] ),  undef, 'a newly covering test invalidates an uncovered result';
    is $reuse->( { %$cache, shared => 'another environment' }, $uncovered, [] ), undef,
      'an uncovered result still depends on the original project and interpreter';
    {
        my $mutation = Test::Mutation::Store::Key::digest(
            $uncovered->id, $uncovered->replacement, $cache->{targets}{ $uncovered->path },
            $uncovered->scope->@*,
            $uncovered->comparable || 0,
            @{ $uncovered->introduced_call || [] }
        );
        local $cache->{records}{ $uncovered->id }{inputs} =
          Test::Mutation::Store::Key::digest( $cache->{shared}, $mutation, 'none' );
        is $reuse->( $cache, $uncovered, [] ), undef,
          'an uncovered result under the earlier key, which covering tests could have saved, is measured again';
    }
    my $saved = $reuse->( $cache, $uncovered, [] );
    $saved->{mutant} = Test::Mutation::Mutant->new( $uncovered->%*, comparable => 0 );
    ok !exists $saved->{observations}, 'an older verdict can omit its observation history';
    $saved->{observations} = [];
    Test::Mutation::Runner::_save_observation( $run, $cache, $saved );
    $cache->{records} = StoredVerdicts::load( $cache->{path} );
    my @values       = map { Test::Mutation::Mutant->new( $uncovered->%*, comparable => $_ ) } ( q{}, undef );
    my @observations = map { $reuse->( $cache, $_, [] ) } @values;
    is [ map { $_ && $_->{status} } @observations ],
      [qw(NoCoverage NoCoverage)], 'empty and undefined false values reuse a verdict recorded with numeric zero';
    is $observations[0]{observations}, [], 'an explicitly empty observation history survives a cache round trip';
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_; return };
    is $reuse->( $cache, $unrecorded, [] ), undef, 'an unknown mutant needs a fresh measurement';
    is \@warnings,                          [],    'a normal cache miss has no diagnostic';
};
## use critic

subtest 'rechecking cached verdicts publishes only verified results and retains the detecting test' => sub {
    my $project = File::Temp::tempdir( CLEANUP => 1 );
    write_file( "$project/lib/Sample.pm", <<'PERL' );
package Sample;
sub answer { return $_[0] + 2 }
sub fixed { return $_[0] + 1 }    ## no mutate (arithmetic): the increment is fixed
1;
PERL
    my $settings = Test::Mutation::Settings::of_call( { root => $project } );
    my $analysis = Test::Mutation::Runner::analyze($settings);
    my @selected = $analysis->{mutants}->@*;
    my ( $detected, $other ) = grep { !$_->suppressed } @selected;
    my ($excluded) = grep { $_->suppressed } @selected;
    my ( $detected_id, $other_id ) = map { $_->id } $detected, $other;
    my $cache_path = "$project/verdicts.json";
    my $covered    = { duration  => 1, files => { $detected->path => { traced => 0, hits => {} } } };
    my $baseline   = { breakable => {}, tests => { 't/also.t' => $covered, 't/detect.t' => $covered } };
    my $sample_run =
      { config => $settings, sources => $analysis->{sources}, sample_killers => { $detected_id => 't/detect.t' } };
    my %entries;
    ## no critic (Subroutines::ProtectPrivateSubs)
    my $next_job = Test::Mutation::Runner::_measurement_jobs( $sample_run, [ $detected, $other, $excluded ],
        $baseline, { records => {}, path => $cache_path }, \%entries );
    ## use critic
    is [ keys %entries ], [ $excluded->id ], 'cache misses occupy no result slots before the first job is requested';
    my @jobs;
    while ( my $job = $next_job->() ) { push @jobs, $job }
    is [ map { [ $_->{mutant}->id, $_->{tests} ] } @jobs ],
      [ [ $detected_id, ['t/detect.t'] ], [ $other_id, [qw(t/also.t t/detect.t)] ] ],
      'the sample uses the recorded detector and keeps all covering tests for an undetected mutant';
    is $entries{ $excluded->id }{reason}, 'suppressed', 'a suppressed change stays outside the measurement queue';

    my %pending;
    my $hinted = { config => $settings, detector_hints => { $other_id => 't/detect.t' }, stats => {} };
    ## no critic (Subroutines::ProtectPrivateSubs)
    Test::Mutation::Runner::_pending_jobs(
        Test::Mutation::Runner::_measurement_jobs( $hinted, [$other], $baseline, undef, \%pending ), \%pending );
    ## use critic
    is $pending{$other_id}{status}, 'Pending', 'an interrupted run leaves the mutant with a detector pending';
    is $hinted->{stats}, {}, 'a detector that never ran counts no trial';

    for my $case ( [ 0, 0, 0 ], [ 1, 1, 2 ], [ 1, 0, 0 ] ) {
        my ( $enabled, $sampling, $reused ) = @$case;
        my $config = Test::Mutation::Settings::of_call( { root => $project, cache => $enabled } );
        my $run    = { config => $config, jobs => 1, stats => {}, reused => $reused };
        my $opened = 0;
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars, Subroutines::ProtectPrivateSubs)
        local *Test::Mutation::Runner::_open_cache = sub {
            ++$opened;
            return { path => $cache_path, targets => {}, records => {} };
        };
        local *Test::Mutation::Runner::_check_reused = sub { die "no cached verdict to verify\n" };
        my $fresh = Test::Mutation::Runner::_mutants( $run, [$excluded], $baseline, $sampling );
        ## use critic
        is $opened, $enabled && !$sampling ? 1 : 0, "cache=$enabled and sample=$sampling open the expected cache";
        is [ map { $_->{reason} } @$fresh ], ['suppressed'], 'a suppressed change keeps its reason';
    }

    # Only a whole run holds the inventory that decides which of two mutants with the same code stays.
    for my $case (
        [ 'a whole run',           {},                 0, 'Ignored' ],
        [ 'a part of a run',       { shard => '1/1' }, 0, 'Survived' ],
        [ 'a verification sample', {},                 1, 'Survived' ],
      )
    {
        my ( $label, $selection, $sampling, $repeated ) = @$case;
        my $config = Test::Mutation::Settings::of_call( { root => $project, cache => 0, %$selection } );
        my %code   = map { $_ => 'ab' x 32 } $detected_id, $other_id;
        my $run    = { config => $config, jobs => 1, stats => {}, code_of_mutant => \%code };
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars, Subroutines::ProtectPrivateSubs)
        local *Test::Mutation::Runner::_execute_jobs = sub ( $run, $baseline, $next_job, $entries, $cache ) {
            for my $mutant ( $detected, $other ) {
                $entries->{ $mutant->id } = {
                    mutant     => $mutant,
                    status     => 'Survived',
                    reason     => undef,
                    detail     => undef,
                    by         => undef,
                    covered_by => ['t/detect.t'],
                    tests_run  => 1,
                    duration   => 0,
                };
            }
            return;
        };
        my $measured = Test::Mutation::Runner::_mutants( $run, [ $detected, $other ], $baseline, $sampling );
        ## use critic
        is [ map { $_->{status} } @$measured ], [ 'Survived', $repeated ],
          "$label reports the second of two mutants with the same code as $repeated";
    }

    {
        my %cached = (
            $detected_id => { mutant => $detected, status => 'Killed', reason => undef, by => 't/detect.t' },
            $other_id    => { mutant => $other, status => 'Ignored',   reason => 'same-code-as-original', by => undef },
        );
        my @events;
        my @begun;
        my $run = {
            reused         => 2,
            code_of_mutant => { $other_id     => 'code' },
            stats          => { verifications => 0 },
            listener       => sub ( $event, $data ) { push @events, [ $event, $data ]; return }
        };
        no warnings 'redefine';
        local *Test::Mutation::Store::begin_verification = sub ( $path, $ids, $generation ) {
            push @begun, [ $path, [ sort @$ids ], $generation ];
            return;
        };
        local *Test::Mutation::Runner::_mutants = sub { die "a stale snapshot cannot start sample measurement\n" };    ## no critic (Variables::ProtectPrivateVars)
        local *Test::Mutation::Store::finish_verification = sub { die "a stale snapshot has no evidence to finish\n" };
        my $result = Test::Mutation::Runner::_check_reused(                                                            ## no critic (Subroutines::ProtectPrivateSubs)
            $run,
            { path => $cache_path, generation => 'snapshot-generation' },
            {},
            \%cached
        );
        is $result, undef, 'a stale snapshot returns no sample observations';
        is \@begun, [ [ $cache_path, [ sort $detected_id, $other_id ], 'snapshot-generation' ] ],
          'verification start receives the generation of the loaded records';
        is $run->{stats}{verifications}, 0,  'a rejected start measures no sample verdict';
        is \@events,                     [], 'a rejected start publishes no verification event or cached verdict';
        ok $run->{cache_retry}, 'a rejected start requests a cache-free retry';
        is $run->{reused}, 0, 'a rejected start accounts for no cached verdict';
        is $run->{code_of_mutant}, {}, 'a rejected start retains no cached deparsed code';
    }

    for my $case (
        [ 'agreement',                           {}, 0, 0, 1, 0 ],
        [ 'a stale agreement',                   {}, 0, 0, 0, 0 ],
        [ 'an incomplete sample',                {}, 0, 0, 1, 1 ],
        [ 'an unknown observation',              {}, 0, 0, 1, 0, 'unknown' ],
        [ 'duplicate observations',              {}, 0, 0, 1, 0, 'duplicate' ],
        [ 'an incomplete mismatch',              { reason => 'same-code-as-mutant' }, 0, 1, 1, 2 ],
        [ 'a mismatch beside a duplicate',       { reason => 'same-code-as-mutant' }, 0, 1, 1, 0, 'duplicate' ],
        [ 'a mismatch beside an unknown mutant', { reason => 'same-code-as-mutant' }, 0, 1, 1, 0, 'unknown' ],
        [ 'another reason',                      { reason => 'same-code-as-mutant' }, 0, 1, 1, 0 ],
        [ 'a different verdict',                 { status => 'Survived', reason => undef }, 0, 1, 1, 0 ],
        [ 'an interrupted sample',               { status => 'Survived', reason => undef }, 1, 0, 1, 0 ],
      )
    {
        my ( $label, $changes, $interrupted, $mismatch, $completion, $partial, $malformed ) = @$case;
        my $retry  = !$interrupted && ( ( $partial || $malformed ) && !$mismatch || !$mismatch && !$completion );
        my %cached = (
            $detected_id  => { mutant => $detected, status => 'Killed', reason => undef, by => 't/detect.t' },
            $other_id     => { mutant => $other, status => 'Ignored', reason => 'same-code-as-original', by => undef },
            $excluded->id => { mutant => $excluded, status => 'Ignored', reason => 'suppressed' },
            'unknown'     => undef,
        );
        my @events;
        my $run = {
            reused         => 2,
            code_of_mutant => { $other_id     => 'code' },
            stats          => { verifications => 4 },
            listener       => sub ( $event, $data ) { push @events, [ $event, $data ]; return }
        };
        my $saved = { 'aaaaaaaaaaaa' => record() };
        Test::Mutation::Store::save( $cache_path, $saved );
        my @fresh = ( $cached{$detected_id}, { $cached{$other_id}->%*, %$changes } );
        pop @fresh                     if $partial == 1;
        shift @fresh                   if $partial == 2;
        push @fresh, { $fresh[0]->%* } if $malformed && $malformed eq 'duplicate';
        push @fresh, $cached{ $excluded->id } if $malformed && $malformed eq 'unknown';
        my @completed;
        my $verification = {
            sequence   => 7,
            token      => 'replay-token',
            generation => 'cache-generation',
            ids        => [ $other_id, $detected_id ]
        };
        no warnings 'redefine';
        local *Test::Mutation::Store::begin_verification = sub ( $path, $ids, $generation ) {
            is $path,          $cache_path,                      "$label records the sample beside the cached verdicts";
            is [ sort @$ids ], [ sort $detected_id, $other_id ], "$label begins with every reusable verdict";
            is $generation,    'cache-generation', "$label binds the sample to its loaded cache generation";
            return $verification;
        };
        local *Test::Mutation::Store::finish_verification = sub ( $path, $evidence, $consistent = 1 ) {
            my ( $token, $generation ) = ref $evidence ? $evidence->@{qw(token generation)} : ( $evidence, undef );
            push @completed, [ $path, $token, $generation, $consistent ];
            Test::Mutation::Store::save( $path, {}, [], {}, { build => [], tests => {}, reset => 1 } )
              unless $consistent;
            return $completion;
        };
        local *Test::Mutation::Runner::_mutants = sub ( $context, $sample, $baseline, $sample_only ) {    ## no critic (Variables::ProtectPrivateVars)
            is [ sort map { $_->id } @$sample ], [ sort $detected_id, $other_id ],
              "$label samples only available verdicts";
            is $context->{sample_killers}, { $detected_id => 't/detect.t' },
              'only a detection reruns its recorded test';
            ok $sample_only, 'checking a sample requests fresh observations';
            $context->{listener}->( 'mutant', $fresh[0] );
            $context->{interrupted} = $interrupted;
            return \@fresh;
        };
        my $result = Test::Mutation::Runner::_check_reused(                                               ## no critic (Subroutines::ProtectPrivateSubs)
            $run,
            { path => $cache_path, generation => 'cache-generation' },
            {},
            \%cached
        );
        is $result, $interrupted ? \@fresh : undef,  "$label returns the observations available after interruption";
        is $run->{stats}{verifications}, 4 + @fresh, 'each fresh observation adds one verification';
        is [ sort keys $run->{warnings}->%* ], $mismatch ? [ match qr/\Q$other_id\E/ ] : [],
          "$label reports the discrepant verdict";
        is !!$run->{cache_mismatch}, !!$mismatch, "$label determines whether the entire cache must be discarded";
        is !!$run->{cache_retry},    !!$retry,    "$label determines whether every verdict needs fresh measurement";
        is $run->{reused},           $mismatch || $retry ? 0 : 2, "$label accounts for the reused verdicts";
        is $run->{code_of_mutant}, $mismatch || $retry ? {} : { $other_id => 'code' },
          "$label retains only verified deparsed code";
        is StoredVerdicts::load($cache_path), $mismatch ? {} : $saved, "$label determines what is left on disk";
        is \@completed, $interrupted || ( $partial || $malformed ) && !$mismatch
          ? []
          : [ [ $cache_path, 'replay-token', 'cache-generation', $mismatch ? 0 : 1 ] ],
          "$label records only accepted agreement or rejection";
        my @expected = (
            [ 'cache_verification_started', { token => 'replay-token', mutants => [ $other_id, $detected_id ] } ],
            $interrupted || $mismatch || $retry
            ? ()
            : map { [ 'mutant', $cached{$_} ] } sort $detected_id, $other_id
        );
        is \@events, \@expected, 'only the accepted cached results reach the listener';
    }

    {
        my $config         = Test::Mutation::Settings::of_call( { root => $project, cache => 1 } );
        my $stale_copy     = File::Temp::tempdir( CLEANUP => 1 );
        my $stale_control  = File::Temp::tempdir( CLEANUP => 1 );
        my $stale_pristine = File::Temp::tempdir( CLEANUP => 1 );
        write_file( "$stale_copy/fixture",     'before the refreshed baseline' );
        write_file( "$stale_control/fixture",  'before the refreshed baseline' );
        write_file( "$stale_pristine/fixture", 'before the refreshed baseline' );
        my $run = {
            config           => $config,
            root             => 'refreshed-root',
            jobs             => 1,
            stats            => {},
            reused           => 1,
            code_of_mutant   => { $detected_id => 'cached code' },
            reused_originals => { 't/detect.t' => $covered },
            test_paths       => ['t/detect.t'],
            listener         => sub { return },
            guard            => {},
            controls         => {
                't/detect.t' => { root => $stale_control },
                't/also.t'   => { same => 1 },
            },
            pristine  => $stale_pristine,
            sensitive => {},
            free      => {
                original => [ { root => $stale_copy, reference => 'original', state => {} } ]
            },
        };
        my $refreshed = {
            $baseline->%*,
            failures  => [],
            refreshed => 1,
            tests     => { $baseline->{tests}->%*, 't/detect.t' => { $covered->%*, anomalies => {} } },
        };
        my $fresh = {
            mutant     => $detected,
            status     => 'Killed',
            reason     => undef,
            by         => 't/detect.t',
            covered_by => ['t/detect.t'],
            tests_run  => 1,
            duration   => 1,
            detail     => 't/detect.t failed',
        };
        my @queue_sources;
        my @baseline_plans;
        my @in_place_preparations;
        my @cache_baselines;
        my @control_states;
        my @control_proofs;
        my $control_record =
          Test::Mutation::Record::parse( ["begin\t1\nseen\t0\nend\t1\n"], [ 'refreshed-root/' . $detected->path ] );
        no warnings 'redefine';
        ## no critic (Variables::ProtectPrivateVars, Subroutines::ProtectPrivateSubs)
        local *Test::Mutation::Runner::_open_cache = sub ( $context, $base, $selected = undef ) {
            push @cache_baselines, $base;
            return { path => $cache_path, targets => {}, records => {}, baseline => $base };
        };
        local *Test::Mutation::Runner::_measurement_jobs = sub ( $context, $mutants, $base, $cache, $entries ) {
            push @queue_sources, [ defined $cache ? 'cache' : 'fresh', $base->{refreshed} ? 'refreshed' : 'reused' ];
            $entries->{$detected_id} = { %$fresh, status => 'Survived', by => undef } if $cache;
            return sub { return };
        };
        local *Test::Mutation::Runner::_check_reused = sub ( $context, $cache, $base, $entries ) {
            $context->{cache_retry}    = 1;
            $context->{reused}         = 0;
            $context->{code_of_mutant} = {};
            return;
        };
        local *Test::Mutation::Runner::_complete_baseline = sub ( $context, $plan ) {
            push @baseline_plans, $plan;
            return $refreshed;
        };
        local *Test::Mutation::Runner::_begin_in_place = sub ( $context, $base ) {
            ok !exists $context->{free},     'the refreshed baseline starts without the retired copy pool';
            ok !exists $context->{controls}, 'the refreshed baseline starts without retired control proofs';
            push @in_place_preparations, $base;
            return;
        };
        local *Test::Mutation::Runner::_write_mutant       = sub { return ( 'mutant.pm', 'fresh.spec' ) };
        local *Test::Mutation::Runner::_test_task          = sub { return {} };
        local *Test::Mutation::Runner::_collect            = sub { return $control_record };
        local *Test::Mutation::Runner::_verified_reference = sub ( $context, $base, $test ) {
            push @control_proofs, [ $base, $test ];
            return { same => 1 };
        };
        local *Test::Mutation::Runner::_execute_jobs = sub ( $context, $base, $next, $entries, $cache ) {
            is [ keys %$entries ], [],         'a stale completion removes every cached result before execution';
            is $base,              $refreshed, 'fresh measurement uses the refreshed baseline';
            is $cache->{baseline}, $refreshed, 'fresh verdicts use cache facts from the refreshed baseline';
            push @control_states, [ sort keys $context->{controls}->%* ];
            my $job = { mutant => $detected, tests => ['t/detect.t'], index => 0, duration => 0 };
            Test::Mutation::Runner::_next_test( $context, $job, $base );
            is $job->{starting_tree}, 'refreshed-root', 'the fresh job starts from the refreshed baseline root';
            {
                local $context->{guard} = undef;
                Test::Mutation::Runner::_after_test(
                    $context, $base,
                    { payload => { job => $job, test => 't/detect.t' } },
                    { passed  => 0, duration => 1 }
                );
            }
            $entries->{$detected_id} = $fresh;
            return;
        };
        local *Test::Mutation::Store::save = sub { return 1 };
        my $result = Test::Mutation::Runner::_mutants( $run, [$detected], $baseline );
        ## use critic
        is \@baseline_plans, [ { tests => {}, missing => ['t/detect.t'] } ],
          'a stale completion remeasures every reused original';
        is $run->{rechecked_baseline}, $refreshed, 'the retry retains the refreshed baseline for later reporting';
        ok !-d $stale_copy,      'the retry removes copies made from the pre-refresh tree';
        ok !-d $stale_control,   'the retry removes a retained control root made from the pre-refresh tree';
        ok !-d $stale_pristine,  'the retry removes the pre-refresh source shared by control proofs';
        ok !exists $run->{free}, 'the retry leaves no pre-refresh copy pool available for a fresh job';
        is \@control_states, [ [] ], 'the fresh queue starts without a proof from the pre-refresh baseline';
        is \@control_proofs, [ [ $refreshed, 't/detect.t' ] ], 'a failed fresh test rebuilds its control proof';
        is $run->{controls}, { 't/detect.t' => { same => 1 } }, 'only the proof rebuilt after refresh remains';
        ok !exists $run->{pristine}, 'the next proof must prepare a new pristine reference';
        is \@in_place_preparations, [$refreshed],
          'the retry restores changes from the refreshed in-place baseline before fresh mutants';
        is \@cache_baselines, [ $baseline, $refreshed ], 'the retry rebuilds cache facts after refreshing the baseline';
        is \@queue_sources, [ [ 'cache', 'reused' ], [ 'fresh', 'refreshed' ] ],
          'a stale completion constructs a cache-free queue from fresh observations';
        is $result->[0]{status}, 'Killed', 'the fresh verdict replaces the stale cached verdict';
    }
};

done_testing;
