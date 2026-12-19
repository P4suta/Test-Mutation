use v5.36;
use Test2::V0;
use Digest::SHA ();
use Errno       ();
use File::Temp  ();
use Config;
use Fcntl qw(LOCK_EX LOCK_SH O_CREAT O_NONBLOCK O_RDWR);
use POSIX ();
use Test::Mutation::Windows::Path;

## no critic (Variables::ProhibitPackageVars)
our (
    $close_at,          $close_calls,           $deny_rollback_source, $deny_source,
    $deny_target,       $deny_installed_remove, $lock_released,        $rename_denials,
    $short_stage_write, $unlink_at,             $unlink_calls,         $receipt_close_failure,
    $receipt_write,     $receipt_read_error,    $mark_close_failure,   $mark_open_error,
);
## use critic

sub path_spelling ($path) {
    return $^O eq 'MSWin32' ? Test::Mutation::Windows::Path::forward_slashes($path) : $path;
}

sub same_path ( $left, $right ) {
    return path_spelling($left) eq path_spelling($right);
}

BEGIN {    ## no critic (Subroutines::ProhibitExcessComplexity)
    no warnings 'once';
    *CORE::GLOBAL::close = sub : prototype(;*) (@handle) {
        my $closed = @handle ? CORE::close( $handle[0] ) : CORE::close();
        my $caller = ( caller 1 )[3] || 'main';
        if (   $receipt_close_failure && $caller eq 'Test::Mutation::Report::Publication::stage_receipt'
            || $mark_close_failure && $caller eq 'Test::Mutation::Report::Publication::_mark' )
        {
            $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        }
        return $closed unless defined $close_at && $caller =~ /::Publication::_prepare\z/;
        return $closed unless ++$close_calls == $close_at;
        $! = Errno::EIO();        ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
    *CORE::GLOBAL::rename = sub : prototype($$) ( $source, $target ) {
        my $denied = (
            !$rename_denials && ( ( defined $deny_source && same_path( $source, $deny_source ) )
                || ( defined $deny_target && same_path( $target, $deny_target ) ) )
          )
          || ( ( $rename_denials || 0 ) == 1
            && defined $deny_rollback_source
            && same_path( $source, $deny_rollback_source ) );
        return CORE::rename( $source, $target ) unless $denied;
        $rename_denials++;
        $! = Errno::EACCES();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
    *CORE::GLOBAL::syswrite = sub : prototype(*$;$$) (@arguments) {
        if ( $receipt_write && caller eq 'Test::Mutation::Report::Publication' ) {
            return $receipt_write->();
        }
        if ( $short_stage_write && caller eq 'Test::Mutation::CLI' ) {
            $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 1;
        }
        return CORE::syswrite( $arguments[0], $arguments[1] ) if @arguments == 2;
        return CORE::syswrite( $arguments[0], $arguments[1], $arguments[2] ) if @arguments == 3;
        return CORE::syswrite( $arguments[0], $arguments[1], $arguments[2], $arguments[3] );
    };
    *CORE::GLOBAL::sysread = sub : prototype(*\$$;$) ( $file, $buffer, $length, @offset ) {
        if ( $receipt_read_error && caller eq 'Test::Mutation::Report::Publication' ) {
            $! = $receipt_read_error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return;
        }
        return @offset
          ? CORE::sysread( $file, $$buffer, $length, $offset[0] )
          : CORE::sysread( $file, $$buffer, $length );
    };
    *CORE::GLOBAL::unlink = sub : prototype(@) (@paths) {
        if ( @paths == 1 && defined $deny_installed_remove && same_path( $paths[0], $deny_installed_remove ) ) {
            $! = Errno::EACCES();        ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        }
        my $caller = ( caller 1 )[3] || 'main';
        my $backup = @paths == 1 && path_spelling( $paths[0] ) =~ m{/[.]mutation-backup-};
        if ( defined $unlink_at && $backup && $caller =~ /::Publication::/ && ++$unlink_calls == $unlink_at ) {
            $! = Errno::EACCES();        ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        }
        return CORE::unlink(@paths);
    };
    *CORE::GLOBAL::sysopen = sub : prototype(*$$;$) {
        my ( undef, $path, $flags ) = @_;
        my $caller = ( caller 1 )[3] || 'main';
        if ( $mark_open_error && $flags & O_CREAT && $caller eq 'Test::Mutation::Report::Publication::_marker' ) {
            $! = $mark_open_error;       ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 0;
        }
        return @_ > 3 ? CORE::sysopen( $_[0], $path, $flags, $_[3] ) : CORE::sysopen( $_[0], $path, $flags );
    };
}

use lib 't/lib', 't/contract/lib', 't/e2e/lib';
use Capability;
use Fixture qw(write_file);
use Samples;
use Wrapped;
use Test::Mutation::CLI;
use Test::Mutation::Report::Publication;
use Receipts;
use Test::Mutation::Settings;
use Test::Mutation::Source;
use Test::Mutation::Store::Key;
use Test::Mutation::Tree;

my $root      = File::Temp::tempdir( CLEANUP => 1 );
my $directory = "$root/reports";
my $config    = Test::Mutation::Settings::of_call( { root => $root, report_dir => 'reports' } );
my $result    = Samples::result( statuses => ['Killed'] );
my @paths     = ( ( map { "$directory/mutation.$_" } qw(json html) ), "$directory/.test-mutation-outputs" );

sub seed () {
    my @previous = ( "previous json\n", "previous html\n" );
    write_file( $paths[$_], $previous[$_] ) for 0 .. $#previous;
    Receipts::record(
        $root,
        $directory,
        {
            'mutation.json' => Digest::SHA::sha256_hex( $previous[0] ),
            'mutation.html' => Digest::SHA::sha256_hex( $previous[1] )
        }
    );
    return [ map { Test::Mutation::Source::read_bytes($_) } @paths ];
}

sub publish () {
    return [ Test::Mutation::CLI->can('_file_reports')->( $result, $config, [qw(json html)] ) ];
}

sub stable () {
    return [ map { -e $_ || -l $_ ? Test::Mutation::Source::read_bytes($_) : undef } @paths ];
}

sub staged () {
    my @staged;
    my %digests;
    for my $index ( 0, 1 ) {
        my $name   = $paths[$index] =~ s{\A\Q$directory/\E}{}r;
        my $output = Test::Mutation::CLI->can('_stage_report')->( $paths[$index], $name );
        my $text   = "next $name\n";
        $output->{write}->($text);
        $digests{$name} = Digest::SHA::sha256_hex($text);
        push @staged,
          {
            path         => $output->{path},
            logical_path => $output->{logical_path},
            name         => $output->{name},
            file         => $output->{file}
          };
    }
    my $receipt = Test::Mutation::Report::Publication::stage_receipt( $root, $directory, \%digests );
    push @staged, $receipt if $receipt;
    return \@staged;
}

sub acquire ($mode) {
    my $attempt = Test::Mutation::Report::Publication::directory_lock( $directory, $mode, $directory );
    die $attempt->{error}       if $attempt->{outcome} eq 'Failed';
    die "report lock is busy\n" if $attempt->{outcome} eq 'Busy';
    return $attempt;
}

sub transaction ( $mode = LOCK_EX ) {
    my $locked  = acquire($mode);
    my $outcome = Test::Mutation::Report::Publication::publish( capability($locked), staged() );
    release_lock($locked);
    return ( $locked, $outcome );
}

sub staged_in ($target_directory) {
    my $path   = "$target_directory/mutation.json";
    my $output = Test::Mutation::CLI->can('_stage_report')->( $path, $path );
    $output->{write}->("foreign generation\n");
    return [
        {
            path         => $output->{path},
            logical_path => $output->{logical_path},
            name         => $output->{name},
            file         => $output->{file}
        }
    ];
}

sub capability ($locked) {
    return $locked->{lock};
}

sub release_lock ($locked) {
    return Test::Mutation::Report::Publication::release_lock( capability($locked), $directory );
}

my $incomplete = "$directory/.test-mutation-incomplete";

sub complete () {
    my $locked   = acquire(LOCK_SH);
    my $complete = Test::Mutation::Report::Publication::complete( capability($locked), $directory, $directory );
    release_lock($locked);
    return $complete;
}

sub merged () {
    return Test::Mutation::CLI->can('_read_report')->( 'reports/mutation.json', $root );
}

sub previous () {
    return Test::Mutation::CLI->can('_previous_report')->( $directory, sub ($report) { return $report } );
}

sub published () {
    return grep { m{\Areports(?:/|\z)} } Test::Mutation::Store::Key::published_outputs( $root, [], [] )->@*;
}

subtest 'a staging failure releases the lock and retains a release failure' => sub {
    seed();
    my $primary = dies {
        Test::Mutation::Error::raise( 'file-unwritable', path => 'staging', reason => 'injected primary' );
    };
    my $release = dies {
        Test::Mutation::Error::raise( 'file-unclosable', path => 'reports', reason => 'injected release' );
    };
    my $released = 0;
    my $held     = q{};
    no warnings 'redefine';
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Report::Publication::blocking_directory_lock = sub (@) { return \$held };
    local *Test::Mutation::CLI::_stage_report                           = sub (@) { die $primary };                ## no critic (Subroutines::ProtectPrivateSubs)
    local *Test::Mutation::Report::Publication::release_lock            = sub (@) { ++$released; die $release };
    ## use critic
    my $failure = dies { publish() };
    isa_ok $failure, ['Test::Mutation::Report::Publication::Failure'];
    is $failure->outcome, 'Unchanged', 'a pre-publication failure certifies the preceding generation';
    is $failure->primary, $primary,    'the staging failure remains primary';
    is $failure->release, $release,    'the release failure remains secondary context';
    is $released,         1,           'the acquired lock receives one release attempt';
};

subtest 'losing the publication result leaves the public generation indeterminate' => sub {
    seed();
    my $publish = Wrapped::inner( \*Test::Mutation::Report::Publication::publish );
    my $primary = "the publisher lost its result\n";
    my $committed;
    no warnings 'redefine';
    local *Test::Mutation::Report::Publication::publish = sub ( $lock, $staged ) {
        $committed = $publish->( $lock, $staged );
        die $primary;
    };
    my $failure = dies { publish() };
    is $committed, { outcome => 'Committed' }, 'the publisher installed the files before losing its result';
    isa_ok $failure, ['Test::Mutation::Report::Publication::Failure'];
    is $failure->outcome, 'Indeterminate', 'the caller cannot certify the preceding generation';
    is $failure->primary, $primary,        'the lost publication result remains the primary failure';
};

subtest 'an exclusive lock owns a committed publication outcome' => sub {
    seed();
    my ( $locked, $outcome ) = transaction();
    isa_ok $locked->{lock}, ['Test::Mutation::Report::Publication::Lock'],
      'the publication receives opaque exclusive lock evidence';
    is $outcome, { outcome => 'Committed' }, 'a complete transaction reports its committed state';
};

subtest 'an exclusive capability owns one directory identity' => sub {
    my $foreign = File::Temp::tempdir( CLEANUP => 1 );
    my $locked  = acquire(LOCK_EX);
    ok ref $locked->{lock}, 'an acquired lock exposes only an opaque capability';
    my $outcome = Test::Mutation::Report::Publication::publish( capability($locked), staged_in($foreign) );
    release_lock($locked);
    is $outcome->{outcome}, 'Unchanged', 'a lock for another directory cannot authorize publication';
    my $primary = $outcome->{primary} || q{};
    like $primary, qr/report lock does not own/, 'the refusal identifies the ownership mismatch';
    ok !-e "$foreign/mutation.json", 'the foreign public path remains unchanged';
};

subtest 'an exclusive capability owns an external target through its logical report path' => sub {
    seed();
    my $foreign = File::Temp::tempdir( CLEANUP => 1 );
    my $target  = write_file( "$foreign/published.json", "preceding generation\n" );
    my $logical = "$directory/linked.json";
    my $linked  = eval { symlink $target, $logical } ? 1 : 0;
    return unless Capability::has( 'file-symlinks', $linked, 'the account cannot create a file symbolic link' );

    my $output = Test::Mutation::CLI->can('_stage_report')->( $logical, 'reports/linked.json' );
    $output->{write}->("next generation\n");
    my $locked = acquire(LOCK_EX);
    my ( $outcome, $error );
    eval {
        $outcome = Test::Mutation::Report::Publication::publish(
            capability($locked),
            [
                {
                    path         => $output->{path},
                    logical_path => $logical,
                    name         => $output->{name},
                    file         => $output->{file}
                }
            ]
        );
        1;
    } or $error = $@;
    release_lock($locked);

    is $error,                               undef, 'the logical report path supplies the publication authority';
    is $outcome, { outcome => 'Committed' }, 'the linked target receives a committed publication';
    is path_spelling( readlink($logical) ),  path_spelling($target), 'publication preserves the logical report link';
    is Test::Mutation::Source::read_bytes($target), "next generation\n",
      'publication replaces the target selected by the logical path';
};

subtest 'a logical report path cannot authorize a different resolved destination' => sub {
    seed();
    my $foreign = File::Temp::tempdir( CLEANUP => 1 );
    my $target  = write_file( "$foreign/published.json", "preceding generation\n" );
    my $forged  = write_file( "$foreign/forged.json",    "foreign generation\n" );
    my $logical = "$directory/forged-link.json";
    my $linked  = eval { symlink $target, $logical } ? 1 : 0;
    return unless Capability::has( 'file-symlinks', $linked, 'the account cannot create a file symbolic link' );

    my $output = Test::Mutation::CLI->can('_stage_report')->( $logical, 'reports/forged-link.json' );
    $output->{write}->("forged replacement\n");
    my $locked  = acquire(LOCK_EX);
    my $outcome = Test::Mutation::Report::Publication::publish(
        capability($locked),
        [
            {
                path         => $forged,
                logical_path => $logical,
                name         => $output->{name},
                file         => $output->{file}
            }
        ]
    );
    release_lock($locked);

    is $outcome->{outcome}, 'Unchanged', 'a mismatched destination changes no public path';
    like $outcome->{primary}, qr/report lock does not own/, 'the refusal identifies the ownership mismatch';
    is Test::Mutation::Source::read_bytes($target), "preceding generation\n",
      'the destination selected by the logical path remains unchanged';
    is Test::Mutation::Source::read_bytes($forged), "foreign generation\n", 'the forged destination remains unchanged';
};

subtest 'a retargeted logical report path invalidates its staged destination' => sub {
    seed();
    my $foreign        = File::Temp::tempdir( CLEANUP => 1 );
    my $initial_target = write_file( "$foreign/first.json",  "first generation\n" );
    my $changed_target = write_file( "$foreign/second.json", "second generation\n" );
    my $logical        = "$directory/retargeted-link.json";
    my $linked         = eval { symlink $initial_target, $logical } ? 1 : 0;
    return unless Capability::has( 'file-symlinks', $linked, 'the account cannot create a file symbolic link' );

    my $locked = acquire(LOCK_EX);
    my $output = Test::Mutation::CLI->can('_stage_report')->( $logical, 'reports/retargeted-link.json' );
    $output->{write}->("replacement generation\n");
    unlink $logical or die "unlink staged report link: $!";
    symlink $changed_target, $logical or die "retarget staged report link: $!";
    my $outcome = Test::Mutation::Report::Publication::publish(
        capability($locked),
        [
            {
                path         => $output->{path},
                logical_path => $logical,
                name         => $output->{name},
                file         => $output->{file}
            }
        ]
    );
    release_lock($locked);

    is $outcome->{outcome}, 'Unchanged', 'a retargeted link changes no public path';
    like $outcome->{primary}, qr/report lock does not own/, 'the refusal identifies the changed binding';
    is path_spelling( readlink($logical) ), path_spelling($changed_target),
      'publication preserves the replacement link';
    is Test::Mutation::Source::read_bytes($initial_target), "first generation\n",
      'the destination selected during staging remains unchanged';
    is Test::Mutation::Source::read_bytes($changed_target), "second generation\n",
      'the destination selected after staging remains unchanged';
};

subtest 'a released capability cannot authorize publication' => sub {
    my $before = seed();
    my $locked = acquire(LOCK_EX);
    release_lock($locked);
    my $outcome = Test::Mutation::Report::Publication::publish( capability($locked), staged() );
    is $outcome->{outcome}, 'Unchanged', 'a released lock cannot authorize publication';
    my $primary = $outcome->{primary} || q{};
    like $primary, qr/report lock is no longer held/, 'the refusal identifies the expired capability';
    is stable(), $before, 'an expired capability changes no public path';
};

subtest 'a shared lock cannot authorize publication' => sub {
    my $before  = seed();
    my $locked  = acquire(LOCK_SH);
    my $outcome = Test::Mutation::Report::Publication::publish( capability($locked), staged() );
    release_lock($locked);
    is $outcome->{outcome}, 'Unchanged', 'shared ownership cannot authorize publication';
    like $outcome->{primary}, qr/report lock is not exclusive/, 'the refusal identifies insufficient ownership';
    is stable(), $before, 'shared lock evidence changes no public path';
};

subtest 'a recovered primary failure has an unchanged outcome' => sub {
    my $before = seed();
    local $deny_target    = $paths[1];
    local $rename_denials = 0;
    my ( undef, $outcome ) = transaction();
    is $outcome->{outcome}, 'Unchanged', 'a completed rollback reports the preceding generation';
    like $outcome->{primary}, qr/cannot rename mutation[.]html/, 'the transaction retains its primary failure';
    is [ sort keys %$outcome ], [qw(outcome primary)], 'an unchanged outcome owns no recovery failure';
    is stable(),                $before,               'the typed outcome agrees with the restored files';
};

subtest 'a backup placeholder removal failure preserves its private path' => sub {
    my $before = seed();
    local $unlink_at    = 1;
    local $unlink_calls = 0;
    my ( undef, $outcome ) = transaction();
    is $outcome->{outcome},     'Unchanged',        'a failed preparation leaves the preceding generation unchanged';
    is $outcome->{primary}->id, 'file-unremovable', 'placeholder cleanup reports its remove operation';
    like $outcome->{primary}, qr{cannot remove \Q$directory/.mutation-backup-\E},
      'placeholder cleanup preserves the private path that resisted removal';
    is stable(), $before, 'a failed placeholder removal changes no public path';
};

subtest 'a failed rollback has an indeterminate outcome' => sub {
    seed();
    {
        my $rollback = dies {
            Test::Mutation::Error::raise( 'file-unremovable', path => 'rollback', reason => 'injected failure' );
        };
        local $deny_target    = $paths[1];
        local $rename_denials = 0;
        no warnings 'redefine';
        local *Test::Mutation::Report::Publication::_rollback = sub (@) { die $rollback };    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
        my ( undef, $outcome ) = transaction();
        is $outcome->{outcome}, 'Indeterminate', 'an unrecovered transaction reports an unknown public generation';
        like $outcome->{primary},  qr/cannot rename mutation[.]html/, 'the primary install failure remains distinct';
        like $outcome->{rollback}, qr/cannot remove rollback/,        'the rollback failure remains distinct';
    }
    ok !complete(), 'a locked reader finds the unfinished publication';
    is dies { merged() }, object {
        call id      => 'report-publication-incomplete';
        call message => match qr/\Areport publication in reports did not finish/;
    }, 'a merge refuses the reports of the unfinished publication';
    ok !published(), 'the cache key treats the reports as ordinary files';

    publish();
    ok complete(),         'the next committed publication finishes the directory';
    ok !-e $incomplete,    'the committed publication removes the marker';
    ok lives { merged() }, 'a merge reads the committed report';
    ok defined previous(), 'the list reads the committed report';
};

subtest 'a committed publication leaves no marker' => sub {
    seed();
    my ( undef, $outcome ) = transaction();
    is $outcome, { outcome => 'Committed' }, 'the publication commits';
    ok complete(),                         'a locked reader finds one generation';
    ok !-e $incomplete && !-l $incomplete, 'no marker remains';
    ok published(),                        'the cache key recognizes the committed reports';
};

subtest 'a publisher that stops between two renames leaves its directory incomplete' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'a Windows pseudo-process ends its parent when it exits' )
      or return;
    seed();
    my $publisher = fork // die "fork publisher: $!";
    if ( !$publisher ) {
        my $rename = Test::Mutation::Report::Publication->can('_rename');
        no warnings 'redefine';
        local *Test::Mutation::Report::Publication::_rename = sub ( $source, $target, $name ) {    ## no critic (Variables::ProtectPrivateVars)
            $rename->( $source, $target, $name );
            POSIX::_exit(0) if same_path( $target, $paths[0] );
            return;
        };
        my $published = eval { publish(); 1 };
        POSIX::_exit( $published ? 2 : 1 );
    }
    waitpid $publisher, 0;
    is $?, 0, 'the publisher stopped right after it installed the JSON report';
    ok !complete(), 'a locked reader finds the unfinished publication';
    like dies { merged() }, qr/did not finish/, 'a merge refuses the reports';
    ok !defined previous(), 'the list shows no earlier result from the directory';

    publish();
    ok complete(), 'the next committed publication finishes the directory';
};

subtest 'a completed rollback removes only the marker that its transaction created' => sub {
    my $before = seed();
    {
        local $deny_target    = $paths[1];
        local $rename_denials = 0;
        my ( undef, $outcome ) = transaction();
        is $outcome->{outcome}, 'Unchanged', 'the rollback restores the preceding generation';
    }
    is stable(), $before, 'every report keeps its preceding bytes';
    ok complete(), 'the rollback removes the marker that the transaction created';

    write_file( $incomplete, q{} );
    {
        local $deny_target    = $paths[1];
        local $rename_denials = 0;
        my ( undef, $outcome ) = transaction();
        is $outcome->{outcome}, 'Unchanged', 'the second rollback also restores the preceding generation';
    }
    ok !complete(), 'the rollback keeps the marker of the earlier unfinished publication';
    publish();
    ok complete(), 'a committed publication removes the earlier marker';
};

subtest 'a commit keeps an earlier marker while a report that it leaves may come from the unfinished publication' =>
  sub {
    seed();
    write_file( $incomplete, q{} );
    Test::Mutation::CLI->can('_file_reports')->( $result, $config, ['json'] );
    ok !complete(), 'a JSON commit beside the HTML report of the unfinished publication keeps the marker';
    like dies { merged() }, qr/did not finish/, 'a merge still refuses the directory';

    unlink $paths[1] or die "remove the HTML report: $!";
    Test::Mutation::CLI->can('_file_reports')->( $result, $config, ['json'] );
    ok complete(),         'a commit that replaces every remaining report removes the marker';
    ok lives { merged() }, 'a merge reads the committed report';
  };

subtest 'a commit replaces its own formats and keeps the reports of an earlier commit' => sub {
    seed();
    Test::Mutation::CLI->can('_file_reports')->( $result, $config, ['json'] );
    ok complete(), 'a JSON commit removes the marker that it created';
    is Test::Mutation::Source::read_bytes( $paths[1] ), "previous html\n",
      'the HTML report of the earlier commit stays';
};

subtest 'a report that resolves to the marker stops the publication' => sub {
    for my $marker ( q{.test-mutation-incomplete}, q{.Test-Mutation-Incomplete} ) {
        for my $earlier ( 0, 1 ) {
            seed();
            unlink $paths[0] or die "remove the JSON report: $!";
            my $linked = eval { symlink $marker, $paths[0] } ? 1 : 0;
            return unless Capability::has( 'file-symlinks', $linked, 'the account cannot create a file symbolic link' );
            write_file( $incomplete, q{} ) if $earlier;

            # Windows resolves a link only to an existing target, so a link to an absent marker stops as a link without a target.
            my $resolved = defined Test::Mutation::Tree::physical( $paths[0] );
            my $failure  = dies { publish() };
            my $primary  = $failure ? $failure->primary : undef;
            is $primary, object {
                call id => $resolved ? 'report-destination-reserved' : 'file-unwritable';
            }, "a link to $marker stops the publication" . ( $earlier ? ' beside an earlier marker' : q{} );
            is Test::Mutation::Source::read_bytes( $paths[1] ), "previous html\n", 'the HTML report stays';
            is !!( -e $incomplete ), !!$earlier, 'the publication leaves the marker as it found it';
            unlink $paths[0] or die "remove the link: $!";
            unlink $incomplete if $earlier;
        }
    }
};

# The file system refuses to create the marker, through sysopen or through the native opener on Windows.
sub refused_marker ($run) {
    local $mark_open_error = Errno::EACCES();
    return $run->() unless $^O eq 'MSWin32';
    my $open = Test::Mutation::Report::Windows->can('_open_marker');
    no warnings 'redefine';
    ## no critic (Variables::ProtectPrivateVars, Variables::RequireLocalizedPunctuationVars)
    local *Test::Mutation::Report::Windows::_open_marker = sub ( $path, $write, $create ) {
        return $open->( $path, $write, $create ) unless $create;
        $^E = 5;
        return;
    };
    ## use critic
    return $run->();
}

subtest 'a marker that cannot be created leaves the reports unchanged' => sub {
    my $before = seed();
    my ( undef, $outcome ) = refused_marker( \&transaction );
    is $outcome->{outcome}, 'Unchanged',                             'the transaction stops before its first rename';
    is $outcome->{primary}, object { call id => 'file-unwritable' }, 'the marker failure is the primary failure';
    like $outcome->{primary}, qr/cannot write .*[.]test-mutation-incomplete/, 'the failure names the marker';
    is stable(), $before, 'every report keeps its preceding bytes';
};

subtest 'a marker that fails to close leaves the reports unchanged and the directory unfinished' => sub {
    my $before = seed();
    my $outcome;
    {
        local $mark_close_failure = 1;
        ( undef, $outcome ) = transaction();
    }
    is $outcome->{outcome}, 'Unchanged', 'the transaction stops before its first rename';
    like $outcome->{primary}, qr/cannot close .*[.]test-mutation-incomplete/,
      'the close failure is the primary failure';
    is stable(), $before, 'every report keeps its preceding bytes';
    ok !complete(), 'a locked reader still treats the directory as unfinished';
    publish();
    ok complete(), 'the next publication removes the marker';
};

subtest 'a reader needs a live lock on its own directory' => sub {
    seed();
    my $foreign = File::Temp::tempdir( CLEANUP => 1 );
    my $locked  = acquire(LOCK_SH);
    is dies { Test::Mutation::Report::Publication::complete( capability($locked), $foreign, $foreign ) },
      object { call id => 'report-lock-mismatch' }, 'a lock on another directory cannot read its completion';
    release_lock($locked);
    is dies { Test::Mutation::Report::Publication::complete( capability($locked), $directory, $directory ) },
      object { call id => 'report-lock-released' }, 'a released lock cannot read the completion';
};

subtest 'a marker that remains after a commit is a cleanup failure' => sub {
    seed();
    {
        local $deny_installed_remove = $incomplete;
        my ( undef, $outcome ) = transaction();
        is $outcome->{outcome},     'Committed',        'the installed reports remain a committed generation';
        is $outcome->{cleanup}->id, 'file-unremovable', 'the marker removal reports its remove operation';
    }
    ok !complete(), 'a locked reader still refuses the directory';
    publish();
    ok complete(), 'the next publication removes the marker';
};

subtest 'a marker that remains after a completed rollback leaves the outcome indeterminate' => sub {
    seed();
    {
        local $deny_target           = $paths[1];
        local $rename_denials        = 0;
        local $deny_installed_remove = $incomplete;
        my ( undef, $outcome ) = transaction();
        is $outcome->{outcome}, 'Indeterminate', 'readers keep refusing, so the outcome stays unknown';
        like $outcome->{rollback}, qr/cannot remove .*[.]test-mutation-incomplete/,
          'the marker failure is the rollback failure';
    }
    ok !complete(), 'a locked reader refuses the directory';
    publish();
    ok complete(), 'the next publication removes the marker';
};

subtest 'a marker that a reader cannot examine counts as unfinished' => sub {
    seed();
    publish();
    ok defined previous(), 'the list reads a committed report';
    symlink 'absent', $incomplete or mkdir $incomplete or die "place an unusual marker: $!";
    ok !complete(),         'an unusual entry at the marker path keeps the directory unfinished';
    ok !defined previous(), 'the list skips the directory';
    -l $incomplete ? unlink $incomplete : rmdir $incomplete or die "remove the unusual marker: $!";
};

subtest 'a post-commit cleanup failure retains the committed outcome' => sub {
    seed();
    local $unlink_at    = 4;
    local $unlink_calls = 0;
    my ( undef, $outcome ) = transaction();
    is $outcome->{outcome},     'Committed',        'installed reports remain a committed generation';
    is $outcome->{cleanup}->id, 'file-unremovable', 'backup cleanup reports its remove operation';
    like $outcome->{cleanup}, qr{cannot remove \Q$directory/.mutation-backup-\E},
      'backup cleanup preserves the private path that resisted removal';
    is [ sort keys %$outcome ], [qw(cleanup outcome)], 'a cleanup failure cannot masquerade as a primary failure';
};

{
    ## no critic (Modules::RequireFilenameMatchesPackage)
    package Local::PublicationLock;
    ## use critic
    sub TIEHANDLE ( $class, @ ) { return bless {}, $class }

    sub CLOSE ($self) {
        $main::lock_released = 1;    ## no critic (Variables::ProhibitPackageVars)
        return 1;
    }
}

subtest 'the CLI releases the lock before reporting the primary failure' => sub {
    my $primary = dies { Test::Mutation::Error::raise( 'file-unrenamable', path => 'primary', reason => 'injected' ) };
    my $rollback =
      dies { Test::Mutation::Error::raise( 'file-unremovable', path => 'rollback', reason => 'injected' ) };
    tie *transaction_lock, 'Local::PublicationLock';
    local $lock_released = 0;
    no warnings 'redefine';
    local *Test::Mutation::Report::Publication::blocking_directory_lock = sub (@) { return \*transaction_lock };
    local *Test::Mutation::Report::Publication::release_lock            = sub ( $lock, @ ) { return close $lock };
    local *Test::Mutation::Report::Publication::publish =
      sub (@) { return { outcome => 'Indeterminate', primary => $primary, rollback => $rollback } };
    like dies { publish() }, qr/cannot rename primary/, 'the command reports the primary transaction failure';
    is $lock_released, 1, 'the command releases exclusive ownership before reporting the failure';
};

subtest 'every staged format closes before any stable path changes' => sub {
    my $before = seed();
    local $close_at    = 2;
    local $close_calls = 0;
    like dies { publish() }, qr/cannot close reports\/mutation[.]html/, 'the second failed close reaches the caller';
    is stable(), $before, 'a failed close preserves every preceding report';
};

subtest 'an install failure restores every report generation' => sub {
    my $before = seed();
    local $deny_target    = $paths[1];
    local $rename_denials = 0;
    like dies { publish() }, qr/cannot rename reports\/mutation[.]html/, 'the failed install names its public path';
    is stable(), $before, 'the earlier install rolls back to the preceding generation';
};

subtest 'a backup failure restores the reports already moved aside' => sub {
    my $before = seed();
    local $deny_source    = $paths[1];
    local $rename_denials = 0;
    like dies { publish() }, qr/cannot rename reports\/mutation[.]html/, 'the failed backup names its public path';
    is stable(), $before, 'the earlier backup returns to its public path';
};

subtest 'a recoverable rollback failure retains the original transaction error' => sub {
    my $before = seed();
    local $deny_target          = $paths[1];
    local $deny_rollback_source = $paths[0];
    local $rename_denials       = 0;
    my $rename = Test::Mutation::Report::Publication->can('_rename');
    no warnings 'redefine';
    local *Test::Mutation::Report::Publication::_rename = sub ( $source, $target, $name ) {    ## no critic (Variables::ProtectPrivateVars)
        Test::Mutation::Error::raise( 'file-unrenamable', path => $name, reason => 'destination still exists' )
          if path_spelling($source) =~ m{/[.]mutation-backup-} && -e $target;
        return $rename->( $source, $target, $name );
    };
    like dies { publish() }, qr/cannot rename reports\/mutation[.]html/,
      'the failed install remains the transaction error';
    is stable(),        $before, 'the preceding generation replaces an installed report that could not move aside';
    is $rename_denials, 2,       'the injected install and rollback failures both occurred';
};

subtest 'a rollback removes an installed format with no preceding file' => sub {
    seed();
    unlink $paths[0] or die "remove preceding JSON report: $!";
    unlink $paths[2] or die "remove preceding publication receipt: $!";
    Receipts::record( $root, $directory,
        { 'mutation.html' => Digest::SHA::sha256_hex( Test::Mutation::Source::read_bytes( $paths[1] ) ) } );
    my $before = stable();
    local $deny_target          = $paths[1];
    local $deny_rollback_source = $paths[0];
    local $rename_denials       = 0;
    like dies { publish() }, qr/cannot rename reports\/mutation[.]html/,
      'the failed install remains the transaction error';
    is stable(), $before, 'rollback removes a newly introduced report that could not move back to its stage';
};

subtest 'the publication receipt closes before any stable path changes' => sub {
    my $before = seed();
    local $close_at    = 3;
    local $close_calls = 0;
    like dies { publish() }, qr/cannot close .*?[.]test-mutation-outputs/,
      'the failed receipt close reaches the caller';
    is stable(), $before, 'a failed receipt close preserves the preceding report generation';
};

subtest 'a backup close failure prevents the first public rename' => sub {
    my $before = seed();
    local $close_at    = 4;
    local $close_calls = 0;
    my ( undef, $outcome ) = transaction();
    is $outcome, hash {
        field outcome => 'Unchanged';
        field primary => object { call id => 'file-unclosable'; call message => match qr/mutation[.]json/ };
        end;
    }, 'the first backup close follows the three staged closes';
    is stable(), $before, 'the staged generation was never installed';
};

subtest 'a failed backup restore preserves the only copy of the previous report' => sub {
    my $before = seed();
    local $deny_target    = $paths[1];
    local $rename_denials = 0;
    my $backup;
    my $rename = Test::Mutation::Report::Publication->can('_rename');
    no warnings 'redefine';
    local *Test::Mutation::Report::Publication::_rename = sub ( $source, $target, $name ) {    ## no critic (Variables::ProtectPrivateVars)
        if ( path_spelling($source) =~ m{/[.]mutation-backup-} && same_path( $target, $paths[0] ) ) {
            $backup = $source;
            Test::Mutation::Error::raise( 'file-unrenamable', path => $name, reason => 'backup restore failed' );
        }
        return $rename->( $source, $target, $name );
    };
    my ( undef, $outcome ) = transaction();
    is $outcome, hash {
        field outcome  => 'Indeterminate';
        field primary  => object { call message => match qr/cannot rename mutation[.]html/ };
        field rollback => object { call id => 'file-unrenamable'; call message => match qr/backup restore failed/ };
        end;
    }, 'the primary install error and restore error both reach the caller';
    ok( defined $backup && -f $backup, 'the failed restore leaves its backup file' ) or return;
    is Test::Mutation::Source::read_bytes($backup), $before->[0], 'the previous JSON bytes remain recoverable';
};

subtest 'a failed removal during rollback leaves a newly installed report indeterminate' => sub {
    seed();
    unlink $paths[0] or die "remove preceding JSON: $!";
    local $deny_target           = $paths[1];
    local $deny_rollback_source  = $paths[0];
    local $deny_installed_remove = $paths[0];
    local $rename_denials        = 0;
    my ( undef, $outcome ) = transaction();
    is $outcome, hash {
        field outcome  => 'Indeterminate';
        field primary  => object { call id => 'file-unrenamable'; call message => match qr/mutation[.]html/ };
        field rollback => object { call id => 'file-unremovable'; call message => match qr/mutation[.]json/ };
        end;
    }, 'the failed removal identifies the report that rollback could not recover';
    ok -f $paths[0], 'the report still exists when its removal fails';
};

subtest 'a partial staged write preserves the preceding generation' => sub {
    my $before = seed();
    local $short_stage_write = 1;
    like dies { publish() }, qr/cannot write reports\/mutation[.](?:json|html)/, 'the partial write reaches the caller';
    is stable(), $before, 'no stable path changes after a partial write';
};

subtest 'a failed receipt read close or incomplete write preserves the preceding generation' => sub {
    my $before = seed();
    {
        local $receipt_close_failure = 1;
        is dies { publish() }, object {
            call outcome => 'Unchanged';
            call primary => object { call id => 'file-unclosable'; call message => match qr/[.]test-mutation-outputs/ };
        }, 'staging reports an error closing the preceding receipt';
        is stable(), $before, 'the reports and receipt keep their previous bytes';
    }
    for my $written ( undef, 1 ) {
        local $receipt_write = sub { $! = Errno::EIO(); return $written };    ## no critic (Variables::RequireLocalizedPunctuationVars)
        is dies { publish() }, object {
            call outcome => 'Unchanged';
            call primary => object { call id => 'file-unwritable'; call message => match qr/[.]test-mutation-outputs/ };
        }, 'the caller receives an error unless every receipt byte was written';
        is stable(), $before, 'an incomplete receipt cannot commit either report';
    }
};

subtest 'receipt reads and direct writes report incomplete I/O' => sub {
    seed();
    {
        local $receipt_read_error = Errno::EIO();
        my $outputs;
        is warnings { $outputs = Test::Mutation::Report::Publication::outputs( $directory, 'reports' ) }, [],
          'an unreadable receipt is discarded before its bytes are parsed';
        is $outputs, {}, 'a failed read identifies no published outputs';
    }
    for my $written ( undef, 1 ) {
        local $receipt_write = sub { $! = Errno::EIO(); return $written };    ## no critic (Variables::RequireLocalizedPunctuationVars)
        is dies { Test::Mutation::Report::Publication::stage_receipt( $root, $directory, {} ) },
          object { call id => 'file-unwritable'; call message => match qr/[.]test-mutation-outputs/ },
          'staging reports a failed or short receipt write';
    }
};

subtest 'a receipt install failure restores every report and the receipt' => sub {
    my $before = seed();
    local $deny_target    = Test::Mutation::Tree::physical($directory) . '/.test-mutation-outputs';
    local $rename_denials = 0;
    like dies { publish() }, qr/cannot rename .*?[.]test-mutation-outputs/,
      'the failed receipt install reaches the caller';
    is stable(), $before, 'the receipt and every report roll back together';
};

subtest 'a receipt that changes after staging keeps the newer entry' => sub {
    my $receipt = "$directory/.test-mutation-outputs";
    my $stage   = Test::Mutation::Report::Publication->can('stage_receipt');
    for my $case (
        [ 'a replaced receipt',                           1, "editor data\n" ],
        [ 'a receipt created after an absent one',        0, "editor data\n" ],
        [ 'an empty receipt created after an absent one', 0, q{} ]
      )
    {
        my ( $name, $present, $text ) = @$case;
        my $before = seed();
        unlink $receipt or die "remove receipt: $!" unless $present;
        no warnings 'redefine';
        local *Test::Mutation::Report::Publication::stage_receipt = sub (@arguments) {
            my $staged = $stage->(@arguments);
            unlink $receipt if $present;
            write_file( $receipt, $text );
            return $staged;
        };

        like dies { publish() }, qr/changed after/, "$name stops publication";
        is Test::Mutation::Source::read_bytes($receipt), $text,                  "$name keeps the newer entry";
        is [ stable()->@[ 0, 1 ] ],                      [ $before->@[ 0, 1 ] ], "$name leaves every report unchanged";
    }

    my $before = seed();
    unlink $receipt or die "remove receipt: $!";
    no warnings 'redefine';
    local *Test::Mutation::Report::Publication::stage_receipt = sub (@arguments) {
        my $staged = $stage->(@arguments);
        symlink 'absent', $receipt or return $staged;
        return $staged;
    };
    my $error = dies { publish() };
    return unless Capability::has( 'file-symlinks', -l $receipt, 'the account cannot create a file symbolic link' );
    like $error, qr/report lock does not own/, 'authorization refuses a dangling link created after staging';
    is readlink($receipt), 'absent', 'the newer link keeps its target';
    is [ map { Test::Mutation::Source::read_bytes($_) } @paths[ 0, 1 ] ], [ $before->@[ 0, 1 ] ],
      'the dangling link leaves every report unchanged';
    unlink $receipt or die "remove dangling receipt link: $!";
};

subtest 'a receipt replaced after preparation is neither followed nor awaited' => sub {
    my $receipt = "$directory/.test-mutation-outputs";
    my $copy    = "$directory/receipt-copy";
    my $prepare = Test::Mutation::Report::Publication->can('_prepare');
    my $pipe;
    my @cases = (
        [
            'a longer receipt',
            1,
            sub ($observed) { write_file( $receipt, "${observed}more\n" ) },
            sub ($observed) { Test::Mutation::Source::read_bytes($receipt) eq "${observed}more\n" }
        ],
        [
            'a link to a copy of the receipt',
            Capability::has_file_symlinks(),
            sub ($observed) {
                write_file( $copy, $observed );
                symlink 'receipt-copy', $receipt or die "link the receipt: $!";
            },
            sub ($observed) { readlink($receipt) eq 'receipt-copy' }
        ],
        [
            'a named pipe that holds the receipt bytes',
            $Config{d_mkfifo},
            sub ($observed) {
                POSIX::mkfifo( $receipt, oct '600' ) or die "create the receipt pipe: $!";
                sysopen $pipe, $receipt, O_RDWR | O_NONBLOCK or die "open the receipt pipe: $!";
                syswrite $pipe, $observed or die "fill the receipt pipe: $!";
            },
            sub ($observed) { -p $receipt }
        ],
    );
    for my $case (@cases) {
        my ( $name, $supported, $replace, $kept ) = @$case;
        next unless $supported;
        my $before = seed();
        no warnings 'redefine';
        local *Test::Mutation::Report::Publication::_prepare = sub (@arguments) {    ## no critic (Variables::ProtectPrivateVars)
            $prepare->(@arguments);
            unlink $receipt or die "remove receipt: $!";
            $replace->( $before->[2] );
            return;
        };
        local $SIG{ALRM} = sub { die "the receipt check waited\n" };
        alarm 10;
        my $error = dies { publish() };
        alarm 0;
        like $error, qr/changed after/, "$name stops publication";
        ok $kept->( $before->[2] ), "$name returns to the receipt path";
        is [ map { Test::Mutation::Source::read_bytes($_) } @paths[ 0, 1 ] ], [ $before->@[ 0, 1 ] ],
          "$name leaves every report unchanged";
        unlink $receipt or die "remove the replaced receipt: $!";
        unlink $copy if -e $copy;
        close $pipe  if $pipe;
        undef $pipe;
    }

    my $before = seed();
    no warnings 'redefine';
    local $receipt_read_error                            = undef;
    local *Test::Mutation::Report::Publication::_prepare = sub (@arguments) {    ## no critic (Variables::ProtectPrivateVars)
        $prepare->(@arguments);
        $receipt_read_error = Errno::EIO();
        return;
    };
    like dies { publish() }, qr/cannot read .*[.]test-mutation-outputs/,
      'a failed read of the moved receipt stops publication';
    $receipt_read_error = undef;
    is stable(), $before, 'the failed read restores the receipt and every report';
};

subtest 'a report link without a resolvable target fails with a typed error' => sub {
    my $linked = "$root/unresolved";
    mkdir $linked or die "create linked report directory: $!";
    my $created = eval { symlink "$root/absent/mutation.json", "$linked/mutation.json" } ? 1 : 0;
    Capability::has( 'file-symlinks', $created, 'the account cannot create a file symbolic link' ) or return;
    my $settings = Test::Mutation::Settings::of_call( { root => $root, report_dir => 'unresolved' } );

    my $failure = dies { Test::Mutation::CLI->can('_file_reports')->( $result, $settings, ['json'] ) };
    is $failure, object {
        call outcome => 'Unchanged';
        call primary => object {
            call id      => 'file-unwritable';
            call message => match qr{\Acannot write unresolved/mutation[.]json: };
        };
    }, 'the publication names the report whose link has no target';
    is path_spelling( readlink("$linked/mutation.json") ), path_spelling("$root/absent/mutation.json"),
      'the report link keeps its target';
    opendir my $entries, $linked or die "list linked report directory: $!";
    is [ sort grep { !/\A[.][.]?\z/ } readdir $entries ], ['mutation.json'], 'no stage file remains';
    closedir $entries or die "close linked report directory: $!";
};

subtest 'a report linked to the receipt path cannot share its destination' => sub {
    my $joined = "$root/joined";
    mkdir $joined or die "create joined report directory: $!";
    my $settings = Test::Mutation::Settings::of_call( { root => $root, report_dir => 'joined' } );
    Test::Mutation::CLI->can('_file_reports')->( $result, $settings, ['json'] );
    my $receipt = Test::Mutation::Source::read_bytes("$joined/.test-mutation-outputs");

    # The link targets the existing receipt, so every platform resolves both entries to one file.
    unlink "$joined/mutation.json" or die "remove joined report: $!";
    my $linked = eval { symlink '.test-mutation-outputs', "$joined/mutation.json" } ? 1 : 0;
    Capability::has( 'file-symlinks', $linked, 'the account cannot create a file symbolic link' ) or return;

    like dies { Test::Mutation::CLI->can('_file_reports')->( $result, $settings, ['json'] ) },
      qr/more than one report file/, 'two staged files with one destination stop the publication';
    is readlink("$joined/mutation.json"), '.test-mutation-outputs', 'the report link keeps its target';
    is Test::Mutation::Source::read_bytes("$joined/.test-mutation-outputs"), $receipt,
      'the shared destination keeps its receipt';
};

done_testing;
