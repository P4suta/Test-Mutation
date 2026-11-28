package Test::Mutation::Windows::Path;
use v5.36;
use Encode          ();
use Types::Standard qw(Str);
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

1;

__END__

=head1 NAME

Test::Mutation::Windows::Path - convert Perl strings for Windows APIs

=head1 FUNCTIONS

=head2 characters

Decodes native byte strings with the system ANSI code page and preserves Perl character strings.

=head2 wide

Returns a null-terminated UTF-16LE string for a wide Windows API.

=cut
