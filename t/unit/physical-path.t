use v5.36;
use Test2::V0;
use Cwd ();
use lib 't/lib';
use PhysicalPath;

# The long name of a Windows path, as Win32 returns it in the bytes of the ANSI code page of the host.
sub long_name ( $code_page, $long ) {
    no warnings qw(once redefine);
    local $^O                     = 'MSWin32';
    local $INC{'Win32.pm'}        = __FILE__;
    local *Win32::GetACP          = sub { return $code_page };
    local *Win32::GetLongPathName = sub ($short) { return $long };
    local *Cwd::abs_path          = sub ($path) { return $path };
    return PhysicalPath::resolve('C:/Users/SHORT~1');
}

subtest 'the long name of a Windows path takes forward slashes' => sub {
    is long_name( 1252,  "C:\\Users\\long name\\Temp" ),    'C:/Users/long name/Temp',    'a name in code page 1252';
    is long_name( 65001, "C:\\Users\\\xe3\x81\x82\\Temp" ), "C:/Users/\xe3\x81\x82/Temp", 'a name in UTF-8';
};

# Code page 932 writes a character such as U+30BD as the bytes 83 5C, whose second byte is a backslash.
subtest 'a separator replaces no byte of a character of a double-byte code page' => sub {
    is long_name( 932, "C:\\Users\\\x83\x5c\\Temp" ), "C:/Users/\x83\x5c/Temp", 'the character keeps both bytes';
};

done_testing;
