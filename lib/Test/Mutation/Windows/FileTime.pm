package Test::Mutation::Windows::FileTime;
use v5.36;
use Types::Standard       qw(Bool FileHandle Maybe Num Str);
use Types::Common::String qw(StrLength);
use Type::Params          qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Windows::Path;

our $VERSION = '0.001';

my $SNAPSHOT = StrLength [ 60, 60 ];

sub _load () {
    require XSLoader;
    XSLoader::load( 'Test::Mutation', $VERSION ) unless __PACKAGE__->can('_times');
    return;
}

signature_for snapshot => ( positional => [Str], returns => Maybe [$SNAPSHOT] );

sub snapshot ($path) {
    _load();
    return _times( Test::Mutation::Windows::Path::wide($path), undef );
}

signature_for snapshot_handle => ( positional => [FileHandle], returns => Maybe [$SNAPSHOT] );

sub snapshot_handle ($file) {
    require Win32API::File;
    _load();
    return _handle_snapshot( Win32API::File::GetOsFHandle($file) );
}

signature_for apply => ( positional => [ Str, $SNAPSHOT ], returns => Bool );

sub apply ( $path, $stamp ) {
    _load();
    return 1 if _times( Test::Mutation::Windows::Path::wide($path), $stamp );
    return Test::Mutation::Error::raise( 'file-time-unsettable', path => $path, reason => "$^E" );
}

signature_for modified => ( positional => [$SNAPSHOT], returns => Str );

sub modified ($stamp) {
    my $ticks = substr $stamp, 8, 8;
    return scalar reverse $ticks;
}

signature_for changed => ( positional => [$SNAPSHOT], returns => Num );

sub changed ($stamp) {
    my ( $low, $high ) = unpack 'x16VV', $stamp;
    my $ticks = $high * 4_294_967_296 + $low;
    return $ticks / 10_000_000 - 11_644_473_600;
}

signature_for identity => ( positional => [$SNAPSHOT], returns => Str );

sub identity ($stamp) {
    return unpack 'H*', substr( $stamp, 24, 24 );
}

signature_for fingerprint => ( positional => [$SNAPSHOT], returns => Str );

sub fingerprint ($stamp) {
    return unpack 'H*', substr( $stamp, 8 );
}

1;

__END__

=head1 NAME

Test::Mutation::Windows::FileTime - read file identity and timestamps from a Windows handle

=head1 FUNCTIONS

=head2 snapshot

Returns an opaque snapshot of the file times, volume and file identity, size, and attributes.
An unavailable file or filesystem record returns an undefined value.

=head2 snapshot_handle

Reads the same metadata from an open Perl filehandle without taking ownership of it.

=head2 apply

Copies the recorded access and modification times to the destination with Windows FILETIME precision.

=head2 modified

Returns an eight-byte modification time suitable for string ordering at 100-nanosecond resolution.

=head2 changed

Returns the metadata change time in seconds since the Unix epoch.

=head2 identity

Returns the volume and file identifier in hexadecimal.

=head2 fingerprint

Returns the modification and change times, identity, size, and attributes in hexadecimal.

=cut
