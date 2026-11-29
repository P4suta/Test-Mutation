package Test::Mutation::Workspace;
use v5.36;
use Moo;
use Fcntl           qw(:DEFAULT :flock);
use File::Spec      ();
use Types::Standard qw(Bool Enum FileHandle InstanceOf Int Str);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Tree;
use Test::Mutation::Try;
use Test::Mutation::Workspace::Processes;

our $VERSION = '0.001';

with 'Test::Mutation::Value';

my $MAX_MARKER_BYTES = 128;
has directory => ( is => 'ro', isa => Str,        required => 1 );
has _lock     => ( is => 'ro', isa => FileHandle, required => 1 );
has _pid      => ( is => 'ro', isa => Int,        default  => sub { $$ } );

signature_for acquire => ( positional => [Str], returns => InstanceOf [__PACKAGE__] );

sub acquire ($project) {
    my $parent = _temporary_parent($project);
    _reclaim($parent);
    my $directory = Test::Mutation::Tree::temporary( $parent, 'mutation-' );
    my $prepared  = Test::Mutation::Try::attempt(
        sub {
            my $path = "$directory/owner";
            my $lock = _owner_handle( $path, 1 )
              or Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" );
            flock $lock, LOCK_EX
              or Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" );
            Test::Mutation::Tree::make( map { "$directory/$_" } qw(tree slot work) );
            my $lease = "$directory/processes";
            sysopen my $file, $lease, O_WRONLY | O_CREAT | O_EXCL, oct '600'
              or Test::Mutation::Error::raise( 'file-unwritable', path => $lease, reason => "$!" );
            my $marker = Test::Mutation::Workspace::Processes::marker($file);
            Test::Mutation::Error::raise( 'file-unreadable', path => $lease, reason => "$!" ) unless defined $marker;
            close $file or Test::Mutation::Error::raise( 'file-unclosable', path => $lease, reason => "$!" );
            my $written = syswrite $lock, $marker;
            Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" )
              if !defined $written || $written != length $marker;
            return __PACKAGE__->new( directory => $directory, _lock => $lock );
        },
        'interruption'
    );
    return $prepared->{value} if exists $prepared->{value};
    Test::Mutation::Tree::remove($directory);
    die $prepared->{error};    ## no critic (ErrorHandling::RequireCarping)
}

sub _temporary_parent ($project) {
    my $root = Test::Mutation::Tree::physical($project);
    Test::Mutation::Error::raise( 'directory-missing', path => $project ) if !defined $root;
    my $selected = Test::Mutation::Tree::configured_temporary_root();
    $selected = File::Spec->tmpdir unless defined $selected;
    local %ENV = %ENV;
    delete @ENV{qw(TMPDIR TMP TEMP)};
    for my $candidate ( $selected, File::Spec->tmpdir ) {
        my $path = Test::Mutation::Tree::physical($candidate) or next;
        return $path unless Test::Mutation::Tree::contains( $root, $path );
    }
    return Test::Mutation::Error::raise(
        'directory-uncreatable',
        path   => $selected,
        reason => 'no temporary directory outside the project'
    );
}

sub _reclaim ($parent) {
    opendir my $entries, $parent
      or Test::Mutation::Error::raise( 'file-unreadable', path => $parent, reason => "$!" );
    my @names = grep { /\Amutation-[A-Za-z0-9]{6}\z/ } readdir $entries;
    closedir $entries or Test::Mutation::Error::raise( 'file-unclosable', path => $parent, reason => "$!" );
    _reclaim_directory("$parent/$_") for @names;
    return;
}

sub _owner_handle ( $path, $create ) {
    if ( $^O eq 'MSWin32' ) {
        require IO::File;
        require Win32API::File;
        require Test::Mutation::Windows::Path;
        my $access = Win32API::File::GENERIC_READ();
        $access |= Win32API::File::GENERIC_WRITE() if $create;
        my $sharing =
          Win32API::File::FILE_SHARE_READ() | Win32API::File::FILE_SHARE_WRITE() | Win32API::File::FILE_SHARE_DELETE();
        my $mode   = $create ? Win32API::File::CREATE_NEW() : Win32API::File::OPEN_EXISTING();
        my $native = Win32API::File::CreateFileW( Test::Mutation::Windows::Path::wide($path),
            $access, $sharing, [], $mode, Win32API::File::FILE_FLAG_OPEN_REPARSE_POINT(), [] )
          or return;
        my $handle = IO::File->new;
        return $handle if Win32API::File::OsFHandleOpen( $handle, $native, $create ? 'rwb' : 'rb' );
        Win32API::File::CloseHandle($native);
        return;
    }
    my $mode = $create ? O_RDWR | O_CREAT | O_EXCL : O_RDONLY | O_NOFOLLOW | O_NONBLOCK;
    sysopen my $handle, $path, $mode, oct '600' or return;
    return $handle;
}

sub _reclaim_directory ($directory) {
    return unless -o $directory;
    return if -l $directory;
    my $path = "$directory/owner";
    my $lock = _owner_handle( $path, 0 ) or return;
    return unless -f $lock;
    return unless -o $lock;
    return unless flock $lock, LOCK_EX | LOCK_NB;
    return unless _finish_lease( $directory, $lock );
    my @current = lstat $path;
    my @locked  = stat $lock;
    return unless @current && join( q{:}, @current[ 0, 1 ] ) eq join( q{:}, @locked[ 0, 1 ] );
    Test::Mutation::Tree::remove($directory);
    return;
}

sub _finish_lease ( $directory, $lock ) {
    return 0 unless defined sysseek $lock, 0, 0;
    my $read = sysread( $lock, my $marker, $MAX_MARKER_BYTES );
    return 0 unless $read;
    return Test::Mutation::Workspace::Processes::finish( "$directory/processes", $marker );
}

signature_for finish_lease => ( method => InstanceOf [__PACKAGE__], positional => [], returns => Bool );

sub finish_lease ($self) {
    return _finish_lease( $self->directory, $self->_lock );
}

signature_for release => ( method => InstanceOf [__PACKAGE__], positional => [Bool], returns => Bool );

sub release ( $self, $keep ) {
    return $self->release_status($keep) eq 'released' ? 1 : 0;
}

signature_for release_status => (
    method     => InstanceOf [__PACKAGE__],
    positional => [Bool],
    returns    => Enum [qw(released lease-unverified incomplete)]
);

sub release_status ( $self, $keep ) {
    return 'incomplete' if $$ != $self->_pid;
    my $lock = $self->_lock;
    return 'released' if !defined fileno $lock;
    my $directory = $self->directory;
    my $attempt   = Test::Mutation::Try::attempt(
        sub {
            if ( $keep && -e "$directory/owner" ) {
                rename "$directory/owner", "$directory/kept"
                  or Test::Mutation::Error::raise( 'file-unrenamable', path => "$directory/owner", reason => "$!" );
            }
            return 0                                 unless $self->finish_lease;
            Test::Mutation::Tree::remove($directory) unless $keep;
            return 1;
        }
    );
    return 'incomplete' if exists $attempt->{error};
    return 'lease-unverified' unless $attempt->{value};
    close $lock or Test::Mutation::Error::raise( 'file-unclosable', path => "$directory/owner", reason => "$!" );
    return 'released';
}

1;

__END__

=head1 NAME

Test::Mutation::Workspace - own the temporary files of a measurement

=head1 SYNOPSIS

    my $workspace = Test::Mutation::Workspace::acquire($project);
    my $tree = $workspace->directory . '/tree';
    $workspace->release(0);

=head1 DESCRIPTION

Each run holds a private directory with an exclusive lock.
Its reference tree, job slots, and task files share one lifetime.

=head1 FUNCTIONS

=head2 acquire

Creates a workspace outside the project and reclaims previously abandoned workspaces in the same temporary parent.

=head2 directory

Returns the absolute path containing C<tree>, C<slot>, and C<work>.

=head2 finish_lease

Checks whether the workspace's recorded process lease has been released.

=head2 release

The acquiring process removes the workspace, or retains it when the argument is true.
Returns true on success.

=head2 release_status

Releases the workspace and returns C<released> on success.
C<lease-unverified> means the driver could not confirm release of the original process lease.
C<incomplete> means another cleanup step failed or a different process requested release.

=cut
