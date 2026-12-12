package Test::Mutation::Report::Publication;
use v5.36;
use Digest::SHA     ();
use Errno           ();
use Fcntl           qw(LOCK_EX LOCK_NB O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK O_RDONLY O_RDWR SEEK_SET S_ISREG);
use File::Temp      ();
use Scalar::Util    ();
use Types::Standard qw(ArrayRef Bool Defined Dict Enum HashRef InstanceOf Int Maybe Optional Str StrMatch Undef);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Report::Publication::Lock;
use Test::Mutation::Source;
use Test::Mutation::Tree;
use Test::Mutation::Try;

our $VERSION = '0.001';

my $NAME       = '.test-mutation-outputs';
my $INCOMPLETE = '.test-mutation-incomplete';
my @FILES      = qw(mutation.json mutation.html);
my $HEX        = qr/[0-9a-f]{64}/;
my $DIGEST     = StrMatch [qr/\A$HEX\z/];
my $RECORD     = Dict [ map { ( $_ => Optional [$DIGEST] ) } @FILES ];
my $MAX_BYTES  = 256;
my $ERROR      = InstanceOf ['Test::Mutation::Error'];
my $CAPABILITY = InstanceOf ['Test::Mutation::Report::Publication::Lock'];
my $ACQUIRED   = Dict [ outcome => Enum ['Acquired'], lock => $CAPABILITY ];
my $LOCK =
  $ACQUIRED | Dict [ outcome => Enum ['Busy'] ] | Dict [ outcome => Enum ['Failed'], error => $ERROR ];
my $STAGED = Dict [
    path         => Str,
    logical_path => Str,
    name         => Str,
    file         => InstanceOf ['File::Temp'],
    observed     => Optional [ Maybe [Str] ]
];
my $PUBLICATION =
  Dict [ outcome => Enum ['Committed'] ] | Dict [ outcome => Enum ['Committed'], cleanup => Defined ] |
  Dict [ outcome => Enum ['Unchanged'],     primary => Defined ] |
  Dict [ outcome => Enum ['Indeterminate'], primary => Defined, rollback => Defined ];
my $BUSY            = bless {}, __PACKAGE__ . '::Busy';
my $CAPABILITY_SEAL = {};
my %WOULD_BLOCK     = map { $_ => 1 } ( Errno::EAGAIN(), Errno::EWOULDBLOCK() );

my $issue_lock = sub ( $handle, $identity, $exclusive ) {
    my $state;
    my $lock = bless \$state, 'Test::Mutation::Report::Publication::Lock';
    $state = {
        active    => 1,
        exclusive => $exclusive,
        handle    => $handle,
        identity  => $identity,
        issuer    => $$,
        owner     => $lock,
        seal      => $CAPABILITY_SEAL
    };
    Scalar::Util::weaken( $state->{owner} );
    return $lock;
};

signature_for directory_lock => ( positional => [ Str, Int, Str ], returns => $LOCK );

sub directory_lock ( $directory, $mode, $display ) {
    my $attempt = Test::Mutation::Try::attempt(
        sub {
            my $handle = _directory_handle( $directory, $mode, $display );
            return defined $handle ? $handle : $BUSY;
        }
    );
    if ( exists $attempt->{error} ) {
        my $error = $attempt->{error};
        die $error unless $ERROR->check($error);    ## no critic (ErrorHandling::RequireCarping)
        return { outcome => 'Failed', error => $error };
    }
    return { outcome => 'Busy' } if ref $attempt->{value} eq ref $BUSY;
    return {
        outcome => 'Acquired',
        lock    => $issue_lock->( $attempt->{value}{handle}, $attempt->{value}{identity}, $mode & LOCK_EX ? 1 : 0 )
    };
}

signature_for blocking_directory_lock => ( positional => [ Str, Int, Str ], returns => $CAPABILITY );

sub blocking_directory_lock ( $directory, $mode, $display ) {
    my $attempt = directory_lock( $directory, $mode, $display );
    die $attempt->{error}                                                if $attempt->{outcome} eq 'Failed';    ## no critic (ErrorHandling::RequireCarping)
    Test::Mutation::Error::raise( 'report-lock-busy', path => $display ) if $attempt->{outcome} eq 'Busy';
    return $attempt->{lock};
}

sub _directory_handle ( $directory, $mode, $display ) {
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Report::Windows;
        my $handle = Test::Mutation::Report::Windows::directory_lock( $directory, $mode, $display );
        return unless defined $handle;
        return { handle => $handle, identity => Test::Mutation::Report::Windows::directory_identity($handle) };
    }
    sysopen my $handle, $directory, O_RDONLY
      or Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => "$!" );
    if ( flock $handle, $mode ) {
        my @identity = stat $handle;
        Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => "$!" ) unless @identity;
        return { handle => $handle, identity => join( q{:}, @identity[ 0, 1 ] ) };
    }
    return if $mode & LOCK_NB && exists $WOULD_BLOCK{ int $! };
    return Test::Mutation::Error::raise( 'file-unwritable', path => $display, reason => "$!" ) if $mode & LOCK_EX;
    return Test::Mutation::Error::raise( 'file-unreadable', path => $display, reason => "$!" );
}

signature_for release_lock => ( positional => [ $CAPABILITY, Str ], returns => Bool );

sub release_lock ( $lock, $display ) {
    my $state = _state($lock);
    Test::Mutation::Error::raise('report-lock-released') unless $state->{active};
    $state->{active} = 0;
    my $handle   = delete $state->{handle};
    my $released = close $handle;
    Test::Mutation::Error::raise( 'file-unclosable', path => $display, reason => "$!" ) unless $released;
    return 1;
}

sub _handle_live ($handle) {
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Report::Windows;
        return Test::Mutation::Report::Windows::lock_active($handle);
    }
    return defined fileno $handle;
}

sub _directory_identity ( $directory, $display ) {
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Report::Windows;
        return Test::Mutation::Report::Windows::path_identity( $directory, $display );
    }
    my @identity = stat $directory;
    Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => "$!" ) unless @identity;
    return join q{:}, @identity[ 0, 1 ];
}

sub _state ($lock) {
    my $state = Scalar::Util::reftype($lock) eq 'REF' ? $$lock : undef;
    Test::Mutation::Error::raise('report-lock-invalid')
      unless ref $state eq 'HASH'
      && ref $state->{owner}
      && Scalar::Util::refaddr( $state->{owner} ) == Scalar::Util::refaddr($lock)
      && ref $state->{seal}
      && Scalar::Util::refaddr( $state->{seal} ) == Scalar::Util::refaddr($CAPABILITY_SEAL);
    Test::Mutation::Error::raise('report-lock-foreign-process') unless $state->{issuer} == $$;
    return $state;
}

sub _live_state ($lock) {
    my $state = _state($lock);
    Test::Mutation::Error::raise('report-lock-released')
      unless $state->{active} && _handle_live( $state->{handle} );
    return $state;
}

signature_for validate_reader => ( positional => [ $CAPABILITY, Str, Str ], returns => Bool );

sub validate_reader ( $lock, $directory, $display ) {
    my $state    = _live_state($lock);
    my $identity = _directory_identity( $directory, $display );
    Test::Mutation::Error::raise( 'report-lock-mismatch', path => $display )
      unless $identity eq $state->{identity};
    return 1;
}

signature_for complete => ( positional => [ $CAPABILITY, Str, Str ], returns => Bool );

sub complete ( $lock, $directory, $display ) {
    validate_reader( $lock, $directory, $display );
    return 0 if lstat "$directory/$INCOMPLETE";
    return $!{ENOENT} ? 1 : 0;
}

sub _authorize ( $lock, $entries ) {
    my $state = _live_state($lock);
    Test::Mutation::Error::raise('report-lock-shared') unless $state->{exclusive};
    my %claimed;
    for my $entry (@$entries) {
        Test::Mutation::Error::raise( 'report-destination-shared', path => $entry->{name} )
          if $claimed{ $entry->{path} };
        $claimed{ $entry->{path} } = $entry;
        my $parent   = Test::Mutation::Tree::parent( $entry->{logical_path} );
        my $identity = _directory_identity( $parent, $entry->{name} );
        Test::Mutation::Error::raise( 'report-lock-mismatch', path => $entry->{name} )
          unless $identity eq $state->{identity};
        my $destination = $entry->{logical_path};
        $destination = Test::Mutation::Tree::physical($destination) if -l $destination;
        Test::Mutation::Error::raise( 'report-lock-mismatch', path => $entry->{name} )
          unless defined $destination && $destination eq $entry->{path};

        # A case-insensitive file system resolves every spelling of the marker name to the marker.
        Test::Mutation::Error::raise( 'report-destination-reserved', path => $entry->{name} )
          if fc( Test::Mutation::Tree::name($destination) ) eq fc($INCOMPLETE);
    }
    return;
}

sub _rename ( $source, $target, $name ) {
    rename $source, $target or Test::Mutation::Error::raise( 'file-unrenamable', path => $name, reason => "$!" );
    return;
}

sub _remove_installed ($entry) {
    unlink $entry->{path}
      or Test::Mutation::Error::raise( 'file-unremovable', path => $entry->{name}, reason => "$!" );
    return;
}

# The publisher marks its directory before the first rename, and only a finished transaction removes the mark.
# An existing mark belongs to an earlier transaction that left the directory unfinished.
# A commit clears that mark only when it replaces every report there, since a report it leaves may come from that transaction.
sub _mark ($entries) {
    my $parent = Test::Mutation::Tree::parent( $entries->[0]{logical_path} );
    my $path   = "$parent/$INCOMPLETE";
    my $handle = _marker( $path, O_RDWR | O_CREAT );
    if ( !$handle ) {
        my %replaced   = map  { Test::Mutation::Tree::name( $_->{logical_path} ) => 1 } @$entries;
        my @unreplaced = grep { !$replaced{$_} && ( -e "$parent/$_" || -l "$parent/$_" ) } @FILES;
        return { path => $path, created => 0, clears => @unreplaced ? 0 : 1 };
    }
    close $handle or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
    return { path => $path, created => 1, clears => 1 };
}

sub _unmark ($mark) {
    unlink $mark->{path} or Test::Mutation::Error::raise( 'file-unremovable', path => $mark->{path}, reason => "$!" );
    return;
}

sub _rollback ( $entries, $backups ) {
    my @errors;
    my %blocked;
    for my $entry ( reverse @$entries ) {
        next unless $entry->{installed};
        my $attempt =
          Test::Mutation::Try::attempt_effect( sub { _rename( $entry->{path}, $entry->{stage}, $entry->{name} ) } );
        $blocked{ $entry->{path} } = $entry if exists $attempt->{error};
    }
    for my $backup ( reverse @$backups ) {
        next unless $backup->{moved};
        my $blocked = delete $blocked{ $backup->{target} };
        Test::Mutation::Try::attempt_effect( sub { _remove_installed($blocked) } ) if $blocked;
        my $attempt =
          Test::Mutation::Try::attempt_effect( sub { _rename( $backup->{path}, $backup->{target}, $backup->{name} ) } );
        push @errors, $attempt->{error} if exists $attempt->{error};
    }
    for my $entry ( reverse @$entries ) {
        next unless delete $blocked{ $entry->{path} };
        my $attempt = Test::Mutation::Try::attempt_effect( sub { _remove_installed($entry) } );
        push @errors, $attempt->{error} if exists $attempt->{error};
    }
    die $errors[0] if @errors;    ## no critic (ErrorHandling::RequireCarping)
    return;
}

# The entry moved aside holds the bytes that staging read, or the rollback returns a newer entry to its path.
# Preparation refuses an entry that appeared after staging read none, so every moved receipt has observed bytes.
sub _confirm_observed ($backup) {
    my $text = _moved_bytes( $backup, length( $backup->{observed} ) + 1 );
    Test::Mutation::Error::raise( 'report-receipt-changed', path => $backup->{name} )
      unless defined $text && $text eq $backup->{observed};
    return;
}

# Another process may have put a link or a special file in place, so the read neither follows nor waits on the entry.
sub _moved_bytes ( $backup, $limit ) {
    my $input = _marker( $backup->{path}, O_RDONLY );
    return unless $input && S_ISREG( ( stat $input )[2] );
    my $size = sysread( $input, my $text, $limit );
    Test::Mutation::Error::raise( 'file-unreadable', path => $backup->{name}, reason => "$!" ) unless defined $size;
    return $text;
}

sub _prepare ( $entries, $backups ) {
    for my $entry (@$entries) {
        close $entry->{file}
          or Test::Mutation::Error::raise( 'file-unclosable', path => $entry->{name}, reason => "$!" );
    }
    for my $entry ( grep { exists $_->{observed} && !defined $_->{observed} } @$entries ) {
        Test::Mutation::Error::raise( 'report-receipt-changed', path => $entry->{name} )
          if -e $entry->{path};
    }
    for my $entry ( grep { -f $_->{path} || -l $_->{path} } @$entries ) {
        my $parent = Test::Mutation::Tree::parent( $entry->{path} );
        my $file   = File::Temp->new(
            TEMPLATE => "$parent/.mutation-backup-XXXXXXXXXX",
            PERMS    => oct '600'
        );
        close $file or Test::Mutation::Error::raise( 'file-unclosable', path => $entry->{name}, reason => "$!" );
        push @$backups,
          {
            target => $entry->{path},
            path   => $file->filename,
            name   => $entry->{name},
            file   => $file,
            moved  => 0,
            exists $entry->{observed} ? ( observed => $entry->{observed} ) : ()
          };
    }
    for my $backup (@$backups) {
        unlink $backup->{path}
          or Test::Mutation::Error::raise( 'file-unremovable', path => $backup->{path}, reason => "$!" );
        $backup->{file}->unlink_on_destroy(0);
    }
    return;
}

signature_for publish => ( positional => [ $CAPABILITY, ArrayRef [ $STAGED, 1 ] ], returns => $PUBLICATION );

sub publish ( $lock, $outputs ) {
    my @entries;
    for my $output (@$outputs) {
        push @entries,
          {
            path         => $output->{path},
            logical_path => $output->{logical_path},
            name         => $output->{name},
            file         => $output->{file},
            stage        => $output->{file}->filename,
            exists $output->{observed} ? ( observed => $output->{observed} ) : ()
          };
    }
    my @backups;
    my $mark;
    my $prepared = Test::Mutation::Try::attempt_effect(
        sub {
            _authorize( $lock, \@entries );
            _prepare( \@entries, \@backups );
            $mark = _mark( \@entries );
            return;
        },
        'interruption'
    );
    if ( exists $prepared->{error} ) {
        return { outcome => 'Unchanged', primary => $prepared->{error} };
    }

    my $attempt = Test::Mutation::Try::attempt_effect(
        sub {
            for my $backup (@backups) {
                _rename( $backup->{target}, $backup->{path}, $backup->{name} );
                $backup->{moved} = 1;
                _confirm_observed($backup) if exists $backup->{observed};
            }
            for my $entry (@entries) {
                _rename( $entry->{stage}, $entry->{path}, $entry->{name} );
                $entry->{installed} = 1;
            }
            return;
        },
        'interruption'
    );
    if ( exists $attempt->{error} ) {
        my $rollback = Test::Mutation::Try::attempt_effect(
            sub {
                _rollback( \@entries, \@backups );
                _unmark($mark) if $mark->{created};
                return;
            },
            'interruption'
        );
        return {
            outcome  => 'Indeterminate',
            primary  => $attempt->{error},
            rollback => $rollback->{error}
          }
          if exists $rollback->{error};
        return { outcome => 'Unchanged', primary => $attempt->{error} };
    }
    my $cleanup = Test::Mutation::Try::attempt_effect(
        sub {
            my @errors;
            for my $backup (@backups) {
                my $removed = Test::Mutation::Try::attempt_effect(
                    sub {
                        unlink $backup->{path}
                          or
                          Test::Mutation::Error::raise( 'file-unremovable', path => $backup->{path}, reason => "$!" );
                        return;
                    },
                    'interruption'
                );
                push @errors, $removed->{error} if exists $removed->{error};
            }
            my $unmarked =
              Test::Mutation::Try::attempt_effect( sub { _unmark($mark) if $mark->{clears}; return }, 'interruption' );
            push @errors, $unmarked->{error} if exists $unmarked->{error};
            die $errors[0] if @errors;    ## no critic (ErrorHandling::RequireCarping)
            return;
        },
        'interruption'
    );
    if ( exists $cleanup->{error} ) {
        return { outcome => 'Committed', cleanup => $cleanup->{error} };
    }
    return { outcome => 'Committed' };
}

sub _seal ( $relative, @digests ) {
    my $path = length $relative ? $relative : q{.};
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Windows::Path;
        $path = Test::Mutation::Windows::Path::characters($path);
    }
    utf8::encode($path) if utf8::is_utf8($path);
    return Digest::SHA::sha256_hex( join "\0", $path, @digests );
}

signature_for names => ( positional => [], returns => ArrayRef [Str] );

sub names () {
    return [ $NAME, @FILES ];
}

signature_for outputs => ( positional => [ Str, Str ], returns => HashRef [ Maybe [Str] ] );

sub outputs ( $directory, $relative ) {
    my $path   = "$directory/$NAME";
    my $input  = _marker( $path, O_RDONLY ) or return {};
    my $values = _outputs( $input, $relative );
    close $input or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
    return $values;
}

sub _marker ( $path, $mode ) {
    my $create = $mode & O_CREAT;
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Report::Windows;
        return Test::Mutation::Report::Windows::marker( $path, $mode & O_RDWR ? 1 : 0, $create ? 1 : 0 );
    }
    my $flags = $create ? $mode | O_EXCL : $mode | O_NOFOLLOW | O_NONBLOCK;
    my $handle;
    return $handle if sysopen $handle, $path, $flags, oct '600';
    return if !$create || $!{EEXIST};
    return Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" );
}

sub _outputs ( $input, $relative ) {
    my ( $mode, $links ) = ( stat $input )[ 2, 3 ];
    return {} unless S_ISREG($mode);
    return {} if $links != 1 || $mode & oct '111';
    my $size = sysread( $input, my $text, $MAX_BYTES );
    return {} if !defined $size || $size >= $MAX_BYTES;
    my ( $seal, @values ) = split /\n/, $text, -1;
    return {} unless @values == 3 && pop(@values) eq q{} && $seal eq _seal( $relative, @values );
    return {} if grep { $_ ne q{-} && $_ !~ /\A$HEX\z/ } @values;
    return { $NAME => undef, map { $values[$_] ne q{-} ? ( $FILES[$_] => $values[$_] ) : () } 0 .. $#FILES };
}

sub _receipt_text ( $relative, $old, $digests ) {
    my %values = ( %$old, %$digests );
    my @slots  = map { $values{$_} || q{-} } @FILES;
    return join "\n", _seal( $relative, @slots ), @slots, q{};
}

signature_for stage_receipt => ( positional => [ Str, Str, $RECORD ], returns => Maybe [$STAGED] );

sub stage_receipt ( $root, $directory, $digests ) {
    my $project = Test::Mutation::Tree::physical($root)      or return;
    my $place   = Test::Mutation::Tree::physical($directory) or return;
    return unless Test::Mutation::Tree::contains( $project, $place );
    my $relative = Test::Mutation::Tree::relative( $project, $place );
    my $path     = "$place/$NAME";
    my $old      = {};
    my $observed;
    if ( -e $path || -l $path ) {
        my $input = _marker( $path, O_RDONLY ) or return;
        $old = _outputs( $input, $relative );
        close $input or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
        return unless exists $old->{$NAME};

        # A valid receipt has exactly the canonical text of its values.
        $observed = _receipt_text( $relative, $old, {} );
    }
    my $file = File::Temp->new( TEMPLATE => "$place/.mutation-receipt-XXXXXXXXXX", PERMS => oct '600' );
    my $text = _receipt_text( $relative, $old, $digests );
    my $size = syswrite $file, $text;
    Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" )
      if !defined $size || $size != length $text;
    return { path => $path, logical_path => $path, name => $path, file => $file, observed => $observed };
}

signature_for record => ( positional => [ Str, Str, $RECORD ], returns => Undef );

sub record ( $root, $directory, $digests ) {
    my $project = Test::Mutation::Tree::physical($root)      or return;
    my $place   = Test::Mutation::Tree::physical($directory) or return;
    return unless Test::Mutation::Tree::contains( $project, $place );
    my $relative = Test::Mutation::Tree::relative( $project, $place );
    my $path     = "$place/$NAME";
    my $old      = {};
    my $file     = _marker( $path, O_RDWR | O_CREAT );
    if ( !$file ) {
        $file = _marker( $path, O_RDWR ) or return;
        $old  = _outputs( $file, $relative );
        return unless exists $old->{$NAME};
        sysseek $file, 0, SEEK_SET or Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" );
    }
    my $text = _receipt_text( $relative, $old, $digests );
    my $size = syswrite $file, $text;
    Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" )
      if !defined $size || $size != length $text;
    close $file or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
    return;
}

1;

__END__

=head1 NAME

Test::Mutation::Report::Publication - identify unchanged reports at their published paths

=head1 FUNCTIONS

=head2 directory_lock

Attempts to acquire a shared or exclusive lock for a report directory.
The result is I<Acquired> with its capability, I<Busy> for a conflicting nonblocking request, or I<Failed> with its typed error.

=head2 blocking_directory_lock

Acquires a shared or exclusive lock and returns its opaque capability.
An acquisition failure reaches the caller as its typed error, and an impossible I<Busy> result raises an invariant error.

=head2 release_lock

Consumes a live capability and releases its native directory handle exactly once.
A failed native close invalidates the capability and reaches the caller as a typed error.

=head2 validate_reader

Verifies that a live shared capability still owns the directory identity that the reader will inspect.
Readers validate before and after inspection so a replacement directory cannot be accepted as one locked generation.

=head2 complete

Reports whether a locked report directory holds no unfinished publication.
A publication marks its directory before the first rename, and a marker that the reader can't examine counts as unfinished.

=head2 names

Returns the names a publisher can change while holding its directory lock.

=head2 publish

Closes every staged report before replacing any public path.
If a backup or install fails, restores the preceding set of reports before returning the error.
The caller supplies an acquired exclusive directory lock and receives a typed publication outcome.
A completed rollback returns I<Unchanged>, an unrecovered rollback returns I<Indeterminate>, and post-commit cleanup retains I<Committed>.
The directory carries a marker from before the first rename until a commit or a complete rollback, so a stopped publisher leaves it behind.
A rollback keeps the marker of an earlier unfinished publication, and a failure to remove the marker after a rollback leaves the outcome I<Indeterminate>.
A commit removes the marker of an earlier unfinished publication only when it replaces every report file in the directory.
A report that resolves to the marker name stops publication before any rename.

=head2 record

Records the SHA-256 digests of published UTF-8 bytes in the report directory under the publisher's directory lock.
The project-relative directory and both digests identify the record.
An external report directory or an unrelated file at the metadata path receives no record.

=head2 stage_receipt

Stages a publication receipt beside its report files without changing its public path.
An existing valid receipt contributes the digest of any format outside the transaction.

=head2 outputs

Returns the expected digest of each published report in the supplied project-relative directory.
A recognized metadata file has an undefined digest in the returned hash.

=cut
