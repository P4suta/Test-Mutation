use 5.010;

package Test::Mutation::Windows::LexicalPath;
use strict;
use warnings;

our $VERSION = '0.001';

sub encoding {
    my ( $cached, $fallback ) = @_;
    return $$cached if defined $$cached;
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
    require Encode;
    return eval { Encode::decode( $encoding, $path, Encode::FB_CROAK() ) };
}

sub bytes {
    my ( $path, $read_encoding ) = @_;
    return unless defined $path;
    if ( $path !~ /[^\x00-\x7f]/ ) {
        utf8::downgrade($path);
        return $path;
    }
    my $encoding = $read_encoding->() or return;
    require Encode;
    return eval { Encode::encode( $encoding, $path, Encode::FB_CROAK() ) };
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
        if ($kind) {
            my ($drive) = File::Spec::Win32->splitpath($base);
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
C<encoding> uses the driver's ANSI code page for interpreters without C<Win32::GetACP>.
C<characters> decodes filesystem bytes and C<bytes> encodes characters using that code page.
C<absolute> returns the absolute path as native bytes with forward slashes.
An undefined result means the interpreter could not represent the path.

=cut
