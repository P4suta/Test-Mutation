use 5.010;

package Test::Mutation::Windows::LexicalPath;
use strict;
use warnings;

our $VERSION = '0.001';

sub encoding {
    my ( $cached, $fallback ) = @_;
    return $$cached if defined $$cached;
    local $@ = q{};
    my $page = eval {
        require Win32;
        my $read = Win32->can('GetACP');
        $read ? $read->() : 0;
    } || $fallback;
    $$cached = !$page ? q{} : $page == 65001 ? 'UTF-8' : "cp$page";
    return $$cached;
}

sub characters {
    my ( $path, $read_encoding ) = @_;
    return unless defined $path;
    return $path if utf8::is_utf8($path) || $path !~ /[^\x00-\x7f]/;
    my $encoding = $read_encoding->() or return;
    local $@ = q{};
    require Encode;
    my $codec = Encode::find_encoding($encoding) or return;
    my $text  = $codec->decode( $path, Encode::FB_QUIET() );
    return if length $path;
    return $text;
}

sub bytes {
    my ( $path, $read_encoding ) = @_;
    return unless defined $path;
    if ( $path !~ /[^\x00-\x7f]/ ) {
        utf8::downgrade($path);
        return $path;
    }
    my $encoding = $read_encoding->() or return;
    local $@ = q{};
    require Encode;
    my $codec = Encode::find_encoding($encoding) or return;
    my $bytes = $codec->encode( $path, Encode::FB_QUIET() );
    return if length $path;
    return $bytes;
}

sub absolute {
    my ( $entry, $read_encoding ) = @_;
    require File::Spec::Win32;
    my $path = characters( $entry, $read_encoding );
    return unless defined $path;
    my $kind = File::Spec::Win32->file_name_is_absolute($path);
    if ( $kind != 2 ) {
        require Cwd;
        my ($volume) = File::Spec::Win32->splitpath($path);
        my $cwd = !$kind && defined &Cwd::getdcwd ? Cwd::getdcwd($volume) : undef;
        $cwd = Cwd::getcwd() unless defined $cwd;
        my $base = characters( $cwd, $read_encoding );
        return unless defined $base;
        my ($drive) = File::Spec::Win32->splitpath($base);
        return if length($volume) && uc($drive) ne uc($volume);

        if ($kind) {
            $path = $drive . $path;
        }
        else {
            $path = File::Spec::Win32->rel2abs( $path, $base );
        }
    }
    $path = File::Spec::Win32->canonpath($path);
    $path =~ tr{\\}{/};
    return bytes( $path, $read_encoding );
}

1;

__END__

=head1 NAME

Test::Mutation::Windows::LexicalPath - resolve Windows paths in the target Perl

=head1 DESCRIPTION

The shim and the compiler observer run on Perl 5.10 and later.

=head1 FUNCTIONS

=head2 encoding

Reads the system ANSI code page once and stores the encoding name in the supplied scalar reference.
The driver supplies a fallback code page for target interpreters without C<Win32::GetACP>.
An empty name means the code page is unknown.

=head2 characters

Decodes filesystem bytes with the supplied encoding callback and preserves Perl character strings.
Returns C<undef> when the decoder cannot consume the entire path.

=head2 bytes

Encodes a character path for the native filesystem and returns C<undef> when a character has no representation.

=head2 absolute

Returns the absolute path as native bytes with forward slashes.
Returns C<undef> when the target interpreter cannot resolve the drive directory or represent the path.

=cut
