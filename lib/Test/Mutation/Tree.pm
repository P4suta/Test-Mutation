package Test::Mutation::Tree;
use v5.36;
use Cwd             ();
use Digest::SHA     ();
use File::Basename  ();
use File::Copy      ();
use File::Find      ();
use File::Spec      ();
use List::Util      ();
use Scalar::Util    ();
use Time::HiRes     ();
use Types::Standard qw(ArrayRef Bool CodeRef HashRef Int Maybe Optional Slurpy Str Undef);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Signals;
use Test::Mutation::Windows::FileTime;

our $VERSION = '0.001';

my @LETTERS        = ( 'a' .. 'z', 'A' .. 'Z', 0 .. 9 );
my $NAME_LENGTH    = 6;
my $NAME_TRIES     = 20;
my $RECENT_SECONDS = 2;

signature_for physical => ( positional => [Str], returns => Maybe [Str] );

sub physical ($path) {
    return Cwd::abs_path($path) unless $^O eq 'MSWin32';
    require Test::Mutation::Windows::Path;
    my $name = Test::Mutation::Windows::Path::resolved($path);
    return unless defined $name;
    if ( $name !~ /[^\x00-\x7f]/ ) {
        utf8::downgrade($name);
        return $name;
    }
    require Win32;
    my $bytes = Win32::GetANSIPathName($name);
    return defined $bytes && index( $bytes, '?' ) < 0 ? $bytes : undef;
}

signature_for absolute => ( positional => [ Str, Optional [ Maybe [Str] ] ], returns => Str );

sub absolute ( $path, $base = undef ) {
    return File::Spec->rel2abs( $path, $base ) unless $^O eq 'MSWin32';
    require Test::Mutation::Windows::Path;
    my $name = Test::Mutation::Windows::Path::characters($path);
    return Test::Mutation::Windows::Path::native( File::Spec->canonpath($name) )
      if File::Spec->file_name_is_absolute($name) == 2;
    if ( !defined $base || !length $base ) {
        $base = $name =~ m{\A([a-z]:)(?![/\\])}i ? _drive_directory($1) : Cwd::getcwd();
    }
    return Test::Mutation::Windows::Path::native(
        File::Spec->rel2abs( $name, Test::Mutation::Windows::Path::characters($base) ) );
}

sub _drive_directory ($drive) {
    my $directory;
    $directory = Cwd::getdcwd($drive) if defined &Cwd::getdcwd;
    $directory = Cwd::getcwd() unless defined $directory;
    return $directory if defined $directory && lc( substr( $directory, 0, 2 ) ) eq lc $drive;
    return Test::Mutation::Error::raise(
        'directory-unopenable',
        path   => $drive,
        reason => 'the current directory of the drive is unavailable'
    );
}

signature_for parent => ( positional => [Str], returns => Str );

sub parent ($path) {
    return File::Basename::dirname($path) unless $^O eq 'MSWin32';
    require Test::Mutation::Windows::Path;
    return Test::Mutation::Windows::Path::native(
        File::Basename::dirname( Test::Mutation::Windows::Path::characters($path) ) );
}

signature_for name => ( positional => [Str], returns => Str );

sub name ($path) {
    return File::Basename::basename($path) unless $^O eq 'MSWin32';
    require Test::Mutation::Windows::Path;
    return Test::Mutation::Windows::Path::native(
        File::Basename::basename( Test::Mutation::Windows::Path::characters($path) ) );
}

signature_for relative => ( positional => [ Str, Str ], returns => Str );

sub relative ( $root, $path ) {
    my $relative = join '/', File::Spec->splitdir( _relative( $root, $path ) );
    return $^O eq 'MSWin32' ? Test::Mutation::Windows::Path::native($relative) : $relative;
}

signature_for contains => ( positional => [ Str, Str ], returns => Bool );

sub contains ( $root, $path ) {
    my $relative = _relative( $root, $path );
    my ($first) = File::Spec->splitdir($relative);
    return !File::Spec->file_name_is_absolute($relative) && $first ne File::Spec->updir;
}

sub _relative ( $root, $path ) {
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Windows::Path;
        ( $root, $path ) = map { Test::Mutation::Windows::Path::characters($_) } $root, $path;
    }
    return File::Spec->abs2rel( $path, $root );
}

signature_for make => ( positional => [ Slurpy [ ArrayRef [Str] ] ], returns => Int );

sub make ($paths) {
    return List::Util::sum0( map { _make($_) } $paths->@* );
}

sub _make ($path) {
    return 0 if -d $path;
    my $made = _make( parent($path) );
    return $made + 1 if mkdir $path;
    my $reason = "$!";
    return $made if $!{EEXIST} && -d $path;
    return Test::Mutation::Error::raise( 'directory-uncreatable', path => $path, reason => $reason );
}

signature_for configured_temporary_root => ( positional => [], returns => Maybe [Str] );

sub configured_temporary_root () {
    return unless $^O eq 'MSWin32';
    for my $path ( @ENV{qw(TMPDIR TEMP TMP)} ) {
        return absolute($path) if defined $path && !Scalar::Util::tainted($path) && -d $path && -w _;
    }
    return;
}

signature_for temporary => ( positional => [ Str, Str ], returns => Str );

sub temporary ( $parent, $prefix ) {
    my @candidates =
      map {
        "$parent/$prefix" . join q{},
          map { $LETTERS[ rand @LETTERS ] }
          1 .. $NAME_LENGTH
      } 1 .. $NAME_TRIES;

    # A name that another process took a moment ago is no failure, so the next candidate has its turn.
    my $made = List::Util::first {
        if ( $^O eq 'MSWin32' ) {
            require Test::Mutation::Windows::Path;
            Test::Mutation::Windows::Path::make_private( $parent, $_ );
        }
        else {
            mkdir $_, oct '700';
        }
    }
    @candidates;
    Test::Mutation::Error::raise( 'directory-uncreatable', path => $candidates[-1], reason => "$^E" ) if !defined $made;
    return $made;
}

signature_for find_root => ( positional => [Str], returns => Str );

sub find_root ($root) {
    return $root unless $^O eq 'MSWin32';
    require Test::Mutation::Windows::Path;
    return Test::Mutation::Windows::Path::native( Test::Mutation::Windows::Path::forward_slashes($root) );
}

signature_for find_entries => ( positional => [ Str, CodeRef ], returns => Undef );

sub find_entries ( $root, $wanted ) {
    if ( $^O ne 'MSWin32' || index( $root, "\\" ) < 0 ) {
        File::Find::find( { no_chdir => 1, wanted => $wanted }, $root );
        return;
    }

    # File::Find rewrites every backslash byte in its Windows starting directory.
    my @pending = ( [ $root, $root ] );
    while ( my $entry = pop @pending ) {
        local ( $File::Find::name, $File::Find::dir ) = @$entry;
        local $File::Find::prune = 0;
        local $_                 = $File::Find::name;
        $wanted->();
        next if $File::Find::prune || !_is_directory($File::Find::name);
        push @pending, map { [ "$File::Find::name/$_", $File::Find::name ] } _names($File::Find::name);
    }
    return;
}

signature_for snapshot => (
    named   => [ root => Str, skip => ArrayRef [Str], known => HashRef [Str] ],
    returns => HashRef [Str],
);

# The known signatures are the earlier state that the snapshot will meet in a comparison.
# A file whose earlier signature has a digest gets a digest again, since a rewrite within the same timestamp tick keeps its metadata.
sub snapshot ($arg) {
    my $root   = find_root( $arg->root );
    my $recent = Time::HiRes::time() - $RECENT_SECONDS;
    my %skip   = map { $_ => 1 } $arg->skip->@*;
    my $known  = $arg->known;
    my %state;
    find_entries(
        $root,
        sub {
            return if $File::Find::name eq $root;
            my $path = substr $File::Find::name, 1 + length $root;
            if ( $skip{$path} ) {
                $File::Find::prune = 1;
                return;
            }
            my $signature = _signature( $File::Find::name, $recent, $known->{$path} );
            $known->{$path} = $signature if _settles( $known->{$path}, $signature );
            $state{$path} = $signature;
            return;
        },
    );
    return \%state;
}

# A signature without a digest settles an earlier one with the same metadata, because the snapshot compared their digests.
sub _settles ( $earlier, $signature ) {
    return 0 if !defined $earlier || index( $signature, "\0" ) >= 0;
    my ( $identity, $digest ) = split /\0/, $earlier, 2;
    return defined $digest && $identity eq $signature;
}

sub _signature ( $path, $recent, $earlier = undef ) {
    my @status = Time::HiRes::lstat($path) or return 'gone';
    return "link $status[1] " . readlink $path if -l _;
    my $mode = sprintf '%04o', $status[2] & oct '7777';
    return "directory $mode $status[1]" if -d _;
    my $regular  = -f _;
    my $identity = join q{ }, 'file', $mode, @status[ 0, 1, 7, 9, 10 ];
    my $changed  = $status[10];
    if ( $^O eq 'MSWin32' && $regular ) {
        require Test::Mutation::Windows::FileTime;
        my $stamp = Test::Mutation::Windows::FileTime::snapshot($path);
        if ( defined $stamp ) {
            $identity = join q{ }, 'file', $mode, Test::Mutation::Windows::FileTime::fingerprint($stamp);
            $changed  = Test::Mutation::Windows::FileTime::changed($stamp);
        }
        else {
            $changed = $recent;
        }
    }
    my $settled = $status[9] < $recent && $changed < $recent;
    my $compare = defined $earlier     && index( $earlier, "\0" ) >= 0;
    return $identity if !$regular || $settled && !$compare;
    return $identity unless open my $file, '<:raw', $path;
    my $digest = Digest::SHA->new(256)->addfile($file)->hexdigest;
    close $file or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
    my $signature = join "\0", $identity, $digest;

    # Once both times leave the recent window, a later write changes them, so the metadata alone suffices again.
    return $settled && $signature eq $earlier ? $identity : $signature;
}

sub _changed ( $before, $after ) {
    return 0 if $before eq $after;
    my ( $old, $first ) = split /\0/, $before, 2;
    my ( $new, $last )  = split /\0/, $after,  2;
    return $old ne $new || defined $first && defined $last && $first ne $last;
}

signature_for changes => ( positional => [ HashRef [Str], HashRef [Str] ], returns => ArrayRef [Str] );

sub changes ( $before, $after ) {
    my %seen  = ( $before->%*, $after->%* );
    my @lines = map {
            !exists $before->{$_}                   ? "created $_"
          : !exists $after->{$_}                    ? "removed $_"
          : _changed( $before->{$_}, $after->{$_} ) ? "changed $_"
          : ()
    } sort keys %seen;
    return \@lines;
}

signature_for copy => (
    named =>
      [ from => Str, to => Str, skip => ArrayRef [Str], link => ArrayRef [Str], state => Optional [ HashRef [Str] ] ],
    returns => Int,
);

sub copy ($arg) {
    my ( $from, $to ) = ( find_root( $arg->from ), $arg->to );
    Test::Mutation::Error::raise( 'directory-missing', path => $from ) if !-d $from;
    my %skip = map { $_ => 1 } $arg->skip->@*;
    my %link = map { $_ => 1 } $arg->link->@*;
    make($to);
    my ( $count, %directory ) = (0);
    my $state  = $arg->state;
    my $recent = Time::HiRes::time() - $RECENT_SECONDS;
    find_entries(
        $from,
        sub {
            return if $File::Find::name eq $from;

            # The copy of a large tree takes its time, so a signal ends the work between two paths.
            Test::Mutation::Signals::check();
            my $path = substr $File::Find::name, 1 + length $from;
            if ( $skip{$path} || $link{$path} ) {
                $File::Find::prune = 1;
                return if $skip{$path};
                symlink $File::Find::name, "$to/$path"
                  or Test::Mutation::Error::raise( 'file-unlinkable', path => "$to/$path", reason => "$!" );
                $state->{$path} = _signature( "$to/$path", $recent ) if $state;
                return;
            }
            my $kind = _copy_node( $File::Find::name, "$to/$path" );
            $count++ if length $kind;
            $directory{$path} = 1                                  if $kind eq q{directory};
            $state->{$path}   = _signature( "$to/$path", $recent ) if $state && length $kind && $kind ne q{directory};
            return;
        },
    );

    # A directory may forbid new entries, so each one gets its mode after its content.
    for my $path ( sort keys %directory ) {
        _copy_mode( "$from/$path", "$to/$path" );
        $state->{$path} = _signature( "$to/$path", $recent ) if $state;
    }
    return $count;
}

# Copies one file, directory, or link without the content of a directory, and returns its kind.
# A pipe, a socket, or a device has no kind and stays out.
sub _copy_node ( $source, $target ) {
    my @status = Time::HiRes::lstat($source)
      or Test::Mutation::Error::raise( 'file-unreadable', path => $source, reason => "$!" );
    if ( -l _ ) {
        symlink readlink($source), $target
          or Test::Mutation::Error::raise( 'file-unlinkable', path => $target, reason => "$!" );
        return q{link};
    }
    if ( -d _ ) {
        mkdir $target or Test::Mutation::Error::raise( 'directory-uncreatable', path => $target, reason => "$!" );
        return q{directory};
    }
    return q{} if !-f _;
    my $stamp;
    if ( $^O eq 'MSWin32' ) {
        $stamp = Test::Mutation::Windows::FileTime::snapshot($source);
        Test::Mutation::Error::raise( 'file-unreadable', path => $source, reason => "$^E" ) unless defined $stamp;
    }
    File::Copy::copy( $source, $target )
      or Test::Mutation::Error::raise( 'file-uncopyable', source => $source, target => $target, reason => "$!" );
    _copy_mode( $source, $target );
    if ( defined $stamp ) {
        Test::Mutation::Windows::FileTime::apply( $target, $stamp );
    }
    else {
        Time::HiRes::utime( $status[8], $status[9], $target )
          or Test::Mutation::Error::raise( 'file-time-unsettable', path => $target, reason => "$!" );
    }
    return q{file};
}

sub _is_directory ($path) {
    return -d $path && !-l $path ? 1 : 0;
}

sub _copy_mode ( $source, $target ) {
    my $mode = ( stat $source )[2];
    chmod $mode & oct '7777', $target
      or Test::Mutation::Error::raise( 'file-mode-unsettable', path => $target, reason => "$!" );
    return;
}

sub _below ( $path, $closed ) {
    while ( $path =~ s{/[^/]+\z}{} ) {
        return 1 if $closed->{$path};
    }
    return 0;
}

signature_for restore => (
    named   => [ from => Str, to => Str, changes => ArrayRef [Str], state => Optional [ HashRef [Str] ] ],
    returns => Int,
);

sub restore ($arg) {
    my ( $from, $to ) = ( $arg->from, $arg->to );

    # A directory sorts before its content, so a removed directory returns before its files.
    my @paths = sort map { s/\A\w+[ ]//r } $arg->changes->@*;
    my ( %directory, %closed );
    for my $path (@paths) {
        my ( $source, $target ) = ( "$from/$path", "$to/$path" );

        # A path below a file, a link, or a gap of the source went with that path, and a link there leads elsewhere.
        next               if _below( $path, \%closed );
        $closed{$path} = 1 if !_is_directory($source);
        if ( _is_directory($source) && _is_directory($target) ) {

            # A directory that stays may forbid new entries, so its own mode waits for its content.
            chmod oct q{700}, $target
              or Test::Mutation::Error::raise( 'directory-unopenable', path => $target, reason => "$!" );
        }
        else {
            remove($target);
            next if !-e $source && !-l $source;
            next if _copy_node( $source, $target ) ne q{directory};
        }
        $directory{$path} = 1;
    }
    _copy_mode( "$from/$_", "$to/$_" ) for sort keys %directory;
    if ( my $state = $arg->state ) {
        my $recent = Time::HiRes::time() - $RECENT_SECONDS;
        $state->{$_} = _signature( "$to/$_", $recent ) for grep { exists $state->{$_} } @paths;
    }
    return scalar @paths;
}

# The handle of the directory closes with the call, so a deep tree holds no handle open for each level.
sub _names ($path) {
    opendir my $handle, $path or Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => "$!" );
    return grep { $_ ne q{.} && $_ ne q{..} } readdir $handle;
}

signature_for remove => ( positional => [Str], returns => Int );

sub remove ($path) {
    if ( _is_directory($path) ) {

        # A test may take the rights of a directory away, and its content is out of reach without them.
        chmod oct q{700}, $path
          or Test::Mutation::Error::raise( 'directory-unopenable', path => $path, reason => "$!" );
        my $count = 1;
        $count += remove("$path/$_") for _names($path);
        rmdir $path or Test::Mutation::Error::raise( 'file-unremovable', path => $path, reason => "$!" );
        return $count;
    }
    return 0 if !-e $path && !-l $path;
    unlink $path or Test::Mutation::Error::raise( 'file-unremovable', path => $path, reason => "$!" );
    return 1;
}

1;

__END__

=head1 NAME

Test::Mutation::Tree - copy the files of a project and tell whether they changed

=head1 SYNOPSIS

    my $before = Test::Mutation::Tree::snapshot( root => $root, skip => [ '.git', '.mutation' ], known => {} );
    my $after  = Test::Mutation::Tree::snapshot( root => $root, skip => [ '.git', '.mutation' ], known => $before );
    my $changes = Test::Mutation::Tree::changes( $before, $after );

    Test::Mutation::Tree::copy( from => $root, to => $copy, skip => ['.git'], link => ['local'] );
    Test::Mutation::Tree::restore( from => $root, to => $copy, changes => $changes );

=head1 DESCRIPTION

A mutant runs with the rights of the tests, so it may create, change, or remove a file of the project.
The run compares the state of a tree before and after a mutant to find such a change.
The tests run in copies of the project, and a changed copy returns to the state of its source.

Every function dies with a L<Test::Mutation::Error> of the kind C<environment> when the system refuses a step.

=head1 FUNCTIONS

=head2 physical

Resolves a filesystem path through symbolic links and returns C<undef> when the operating system cannot resolve the path.
On Windows, the returned bytes use the system code page or an available short filename.

=head2 relative

Returns the relative path using the forward slashes of the source inventory.

=head2 absolute

Resolves a path against the supplied directory or the current working directory and returns its filesystem spelling.
A drive-relative Windows path without a base uses the current directory of its named drive.

=head2 parent

Returns the containing directory in the spelling used for filesystem operations.

=head2 name

Returns the final filename component in the spelling used for filesystem operations.

=head2 find_root

Returns the root with the directory separators that L<File::Find> supplies to its callbacks.

=head2 find_entries

Visits entries below a normalized root without changing the working directory or following directory links.
The callback receives the path and parent through L<File::Find> and can prune a directory.

=head2 contains

Checks whether an absolute path names the root or an entry below the root on the same volume.
Callers resolve symbolic links before checking their destinations.

=head2 make

    my $made = Test::Mutation::Tree::make( "$root/.mutation", "$root/mutation-report" );

Creates each directory with every parent that it lacks, and returns the number of new directories.

=head2 configured_temporary_root

Returns the first usable Windows directory named by C<TMPDIR>, C<TEMP>, or C<TMP> as an absolute native path.
Returns C<undef> when the caller should use its default temporary directory selection.

=head2 temporary

    my $work = Test::Mutation::Tree::temporary( "$root/.mutation", 'run-' );

Creates a new directory below the parent and returns its path.
Its name is the prefix and six letters that no other entry has, and its owner alone may enter it.

=head2 snapshot

Returns a signature for every file, directory, and link below C<root>, keyed by its path from the root.
A path in C<skip> is left out with all it holds.
File signatures include the device, inode, mode, size, modification time, and change time.
The run also hashes readable regular files modified or changed within two seconds of a snapshot.
Directory signatures include their mode and inode.

C<known> holds the earlier state that the snapshot meets in C<changes>, or an empty hash for a first observation.
A file whose known signature has a digest gets a digest again, since a same-size rewrite within one timestamp tick keeps the metadata.
When both times have left the two seconds and the digest still matches, the file settles.
The snapshot then records the metadata alone, and its known signature takes the same value, so a later snapshot reads no contents.

=head2 changes

Compares two states and returns one line for each path that was created, removed, or changed, in the order of the paths.

=head2 copy

Copies the tree below C<from> into the new directory C<to> and returns the number of copied paths.
A file keeps its mode and its times, a link stays a link, and a pipe or a socket is left out.
A path in C<skip> is left out with all it holds, and a path in C<link> becomes a link to the original.

=head2 restore

Returns the paths that C<changes> names in the tree C<to> to their state in the tree C<from>, and returns their number.
C<changes> takes the lines of the function C<changes>.

=head2 remove

Removes a file, a link, or a directory with all it holds, and returns the number of removed paths.
A directory without any right for its owner is removed too, and the target of a link stays.

=cut
