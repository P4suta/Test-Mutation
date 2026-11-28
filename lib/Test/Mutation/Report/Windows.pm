package Test::Mutation::Report::Windows;
use v5.36;
use Fcntl           qw(LOCK_EX LOCK_NB);
use Symbol          ();
use Time::HiRes     ();
use Type::Params    qw(signature_for);
use Types::Standard qw(GlobRef Int Maybe Str);
use Test::Mutation::Error;

our $VERSION = '0.001';

sub _native () {
    require Test::Mutation::Windows::Path;
    require Win32API::File;
    require XSLoader;
    XSLoader::load( 'Test::Mutation', $VERSION ) unless __PACKAGE__->can('_directory_id');
    return;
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
    my $lock = Symbol::gensym();
    my $held = tie *{$lock}, __PACKAGE__, $handle;
    my $id   = _directory_id($handle);
    Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => "$^E" ) unless defined $id;
    my $name = 'Global\\Test-Mutation-Report-' . unpack 'H*', $id;
    my $token;

    while (1) {
        $token = _try_lock( $name, $mode & LOCK_EX );
        Test::Mutation::Error::raise(
            $mode & LOCK_EX ? 'file-unwritable' : 'file-unreadable',
            path   => $display,
            reason => "$^E"
        ) unless defined $token;
        last   if $token;
        return if $mode & LOCK_NB;
        Time::HiRes::sleep(0.01);
    }
    push @$held, $token;
    return $lock;
}

sub TIEHANDLE ( $class, $directory ) {
    return bless [$directory], $class;
}

sub CLOSE ($self) {
    my $success = 1;
    while (@$self) {
        Win32API::File::CloseHandle( pop @$self ) or $success = 0;
    }
    return $success;
}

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

=head2 directory_lock

Opens a lock on the volume and file ID of a report directory.
The returned handle holds the directory and its shared or exclusive kernel object until close.

=cut
