package Test::Mutation::Report::Windows;
use v5.36;
use Fcntl           qw(LOCK_EX LOCK_NB);
use Symbol          ();
use Time::HiRes     ();
use Type::Params    qw(signature_for);
use Types::Standard qw(Bool ClassName FileHandle GlobRef InstanceOf Int Maybe Str Undef);
use Test::Mutation::Error;

our $VERSION = '0.001';

sub _native () {
    require Test::Mutation::Windows::Path;
    require Win32API::File;
    require XSLoader;
    XSLoader::load( 'Test::Mutation', $VERSION ) unless __PACKAGE__->can('_directory_id');
    return;
}

signature_for marker => ( positional => [ Str, Bool, Bool ], returns => Maybe [FileHandle] );

sub marker ( $path, $write, $create ) {
    _native();
    my $native = _open_marker( Test::Mutation::Windows::Path::wide($path), $write, $create );
    Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$^E" ) unless defined $native;
    return                                                                            unless $native;
    require IO::File;
    my $file = IO::File->new;
    return $file if Win32API::File::OsFHandleOpen( $file, $native, $write ? 'rwb' : 'rb' );
    my $reason = "$^E";
    Win32API::File::CloseHandle($native);
    return Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => $reason ) if $write;
    return Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => $reason );
}

signature_for directory_lock => ( positional => [ Str, Int, Str ], returns => Maybe [GlobRef] );

sub directory_lock ( $directory, $mode, $display ) {
    _native();
    my $handle = Win32API::File::CreateFileW(
        Test::Mutation::Windows::Path::wide($directory),
        0, Win32API::File::FILE_SHARE_READ() | Win32API::File::FILE_SHARE_WRITE(),
        [],
        Win32API::File::OPEN_EXISTING(),
        Win32API::File::FILE_FLAG_BACKUP_SEMANTICS(), []
    ) or Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => "$^E" );
    my $id = _directory_id($handle);
    if ( !defined $id ) {
        my $reason = "$^E";
        Win32API::File::CloseHandle($handle);
        Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => $reason );
    }
    my $lock = Symbol::gensym();
    my $held = tie *{$lock}, __PACKAGE__, $handle, $id;
    my $name = 'Global\\Test-Mutation-Report-' . unpack 'H*', $id;
    my $token;

    while (1) {
        $token = _try_lock( $name, $mode & LOCK_EX );
        if ( !defined $token ) {
            Test::Mutation::Error::raise( 'file-unwritable', path => $display, reason => "$^E" ) if $mode & LOCK_EX;
            Test::Mutation::Error::raise( 'file-unreadable', path => $display, reason => "$^E" );
        }
        last   if $token;
        return if $mode & LOCK_NB;
        require Test::Mutation::Signals;
        Test::Mutation::Signals::check();
        Time::HiRes::sleep(0.01);
    }
    push @{ $held->{handles} }, $token;
    return $lock;
}

signature_for directory_identity => ( positional => [GlobRef], returns => Str );

sub directory_identity ($lock) {
    return tied(*$lock)->{identity};
}

signature_for lock_active => ( positional => [GlobRef], returns => Bool );

sub lock_active ($lock) {
    my $held = tied(*$lock);
    return $held && @{ $held->{handles} } ? 1 : 0;
}

signature_for path_identity => ( positional => [ Str, Str ], returns => Str );

sub path_identity ( $directory, $display ) {
    _native();
    my $handle = Win32API::File::CreateFileW(
        Test::Mutation::Windows::Path::wide($directory),
        0, Win32API::File::FILE_SHARE_READ() | Win32API::File::FILE_SHARE_WRITE(),
        [],
        Win32API::File::OPEN_EXISTING(),
        Win32API::File::FILE_FLAG_BACKUP_SEMANTICS(), []
    ) or Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => "$^E" );
    my $identity = _directory_id($handle);
    my $reason   = "$^E";
    my $closed   = Win32API::File::CloseHandle($handle);
    Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => $reason )
      unless defined $identity;
    Test::Mutation::Error::raise( 'file-unclosable', path => $display, reason => "$^E" ) unless $closed;
    return $identity;
}

signature_for TIEHANDLE => ( positional => [ ClassName, Int, Str ], returns => InstanceOf [__PACKAGE__] );

sub TIEHANDLE ( $class, $directory, $identity ) {
    return bless { handles => [$directory], identity => $identity }, $class;
}

signature_for CLONE_SKIP => ( positional => [ClassName], returns => Bool );

sub CLONE_SKIP ($class) {
    return 1;
}

signature_for CLOSE => ( method => InstanceOf [__PACKAGE__], positional => [], returns => Bool );

sub CLOSE ($self) {
    my $success = 1;
    for my $handle ( reverse splice @{ $self->{handles} } ) {
        Win32API::File::CloseHandle($handle) or $success = 0;
    }
    return $success;
}

signature_for DESTROY => ( method => InstanceOf [__PACKAGE__], positional => [], returns => Undef );

sub DESTROY ($self) {
    local $^E = $^E;
    $self->CLOSE;
    return;
}

1;

__END__

=head1 NAME

Test::Mutation::Report::Windows - coordinate access to reports on Windows

=head1 FUNCTIONS

=head2 marker

Opens an ordinary metadata file without following reparse points.
A new record needs an unused name and an existing record must have exactly one hard link.

=head2 directory_lock

Opens a lock on the volume and file ID of a report directory.
The returned handle holds the directory and its shared or exclusive kernel object until close.

=head2 directory_identity

Returns the volume and file identity held by a live directory lock.

=head2 lock_active

Reports whether a directory lock still owns its native handles.

=head2 path_identity

Returns the current volume and file identity of a directory path.

=head2 TIEHANDLE

Takes ownership of the open directory handle.

=head2 CLONE_SKIP

Keeps the handles in the Perl interpreter that opened them.

=head2 CLOSE

Closes each native handle and returns whether all closes succeeded.

=head2 DESTROY

Releases any handles still held by the tied file.

=cut
