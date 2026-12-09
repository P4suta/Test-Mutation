package Test::Mutation::NativePath;
use v5.36;
use Encode          ();
use Types::Standard qw(Str);
use Type::Params    qw(signature_for);

our $VERSION = '0.001';

signature_for bytes => ( positional => [Str], returns => Str );

sub bytes ($value) {
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Windows::Path;
        return Test::Mutation::Windows::Path::native($value);
    }
    return $value unless utf8::is_utf8($value);
    return Encode::encode_utf8($value);
}

signature_for literal => ( positional => [Str], returns => Str );

sub literal ($value) {
    my $hex = unpack 'H*', bytes($value);
    return 'CORE::pack(q{H*},q{' . $hex . '})';
}

1;

__END__

=head1 NAME

Test::Mutation::NativePath - convert Perl paths to native filesystem bytes

=head1 FUNCTIONS

=head2 bytes

Preserves byte paths and converts character paths to the platform's native filesystem bytes.
POSIX uses UTF-8, and Windows uses the active ANSI code page.

=head2 literal

Returns Perl source that reconstructs the native path bytes from hexadecimal.

=cut
