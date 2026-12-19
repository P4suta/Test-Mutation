package PhysicalPath;
use strict;
use warnings;
use Cwd        ();
use File::Temp ();

# The tests of the shim load this module on Perl 5.10, so it keeps to the syntax of that version.

# Cwd::abs_path resolves links, and on Windows it keeps a short name such as RUNNER~1 that the driver reports in full.
sub resolve {
    my ($path) = @_;
    my $physical = Cwd::abs_path($path);
    die "no physical path for $path: $!\n" if !defined $physical;
    return $physical                       if $^O ne 'MSWin32';
    require Win32;
    my $long = Win32::GetLongPathName($physical);
    die sprintf "no long name for %s: %s\n", $physical, $^E if !defined $long;

    # Win32 returns the bytes of the ANSI code page, where a double-byte character can end in the byte of a backslash.
    require Encode;
    my $code_page = Win32::GetACP();
    my $encoding  = $code_page == 65001 ? 'UTF-8' : "cp$code_page";
    my $name      = Encode::decode( $encoding, $long, Encode::FB_CROAK() | Encode::LEAVE_SRC() );
    $name =~ tr{\\}{/};
    return Encode::encode( $encoding, $name, Encode::FB_CROAK() );
}

# A new temporary directory that the test process removes at its end, named by its physical path.
sub temporary {
    my (%options) = @_;
    return resolve( File::Temp::tempdir( CLEANUP => 1, %options ) );
}

1;
