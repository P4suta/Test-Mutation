use strict;
use warnings;
use Test::More;
use File::Spec::Unix               ();
use File::Spec::Win32              ();
use Test::Mutation::CompilerInputs ();

for my $case (
    [ 'File::Spec::Unix',  '/usr/lib/sample.pm',         '/usr/lib/sample.pm' ],
    [ 'File::Spec::Unix',  '/source/an\ordinary-name',   '/source/an\ordinary-name' ],
    [ 'File::Spec::Win32', 'C:\project\lib\Sample.pm',   'C:/project/lib/Sample.pm' ],
    [ 'File::Spec::Win32', 'D:/settings/release config', 'D:/settings/release config' ],
    [ 'File::Spec::Win32', '\\\\server\\share\\vendor',  '//server/share/vendor' ],
  )
{
    my ( $flavor, $path, $expected ) = @$case;
    local $^O              = $flavor eq 'File::Spec::Win32' ? 'MSWin32' : 'linux';
    local @File::Spec::ISA = ($flavor);
    is Test::Mutation::CompilerInputs::_absolute($path), $expected, "the compiler resolves $path";    ## no critic (Subroutines::ProtectPrivateSubs)
}
done_testing;
