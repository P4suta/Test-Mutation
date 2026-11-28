package Test::Mutation::Windows::Path;
use v5.36;
use Encode          ();
use Types::Standard qw(Bool Maybe Str);
use Type::Params    qw(signature_for);

our $VERSION = '0.001';

signature_for characters => ( positional => [Str], returns => Str );

sub characters ($value) {
    return $value if utf8::is_utf8($value) || $value !~ /[^\x00-\x7f]/;
    require Win32;
    return Encode::decode( 'cp' . Win32::GetACP(), $value );
}

signature_for wide => ( positional => [Str], returns => Str );

sub wide ($value) {
    return Encode::encode( 'UTF-16LE', characters($value) . "\0" );
}

signature_for make_private => ( positional => [ Str, Str ], returns => Bool );

sub make_private ( $parent, $path ) {
    require XSLoader;
    XSLoader::load( 'Test::Mutation', $VERSION ) unless __PACKAGE__->can('_make_private_directory');
    return _make_private_directory( wide($parent), wide($path) );
}

signature_for resolved => ( positional => [Str], returns => Maybe [Str] );

sub resolved ($path) {
    require XSLoader;
    XSLoader::load( 'Test::Mutation', $VERSION ) unless __PACKAGE__->can('_final_path');
    my $bytes = _final_path( wide($path) );
    return unless defined $bytes;
    my $name = Encode::decode( 'UTF-16LE', $bytes );
    $name =~ tr{\\}{/};
    $name =~ s{\A//[?]/UNC/}{//}i;
    $name =~ s{\A//[?]/(?=[A-Za-z]:/)}{};
    return $name;
}

1;

__END__

=head1 NAME

Test::Mutation::Windows::Path - convert Perl strings for Windows APIs

=head1 FUNCTIONS

=head2 characters

Decodes native byte strings with the system ANSI code page and preserves Perl character strings.

=head2 wide

Returns a null-terminated UTF-16LE string for a wide Windows API.

=head2 resolved

Returns the final DOS or UNC path of an existing file or directory, with forward slashes.
Returns C<undef> when Windows cannot resolve the name through an open handle.

=head2 make_private

Creates a directory with an inheritable grant for the calling user.
Returns false with the Windows system error when the volume cannot protect the directory or creation fails.

=cut
