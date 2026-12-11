use strict;
use warnings;
use Test::More;
use File::Spec::Unix               ();
use File::Spec::Win32              ();
use Test::Mutation::CompilerInputs ();

my $dependency = 'Test/Mutation/Windows/LexicalPath.pm';
Test::Mutation::CompilerInputs::_load_windows_path();    ## no critic (Subroutines::ProtectPrivateSubs)
delete $INC{$dependency};
my $loads = 0;
my @reloaded;
{
    # The retry compiles the helper again, so Perl reports each of its functions as redefined.
    local $SIG{__WARN__} = sub { push @reloaded, @_ };
    local @INC = (
        sub {
            my ( undef, $name ) = @_;
            return unless $name eq $dependency;
            return if $loads++;
            die "first path dependency load failed\n";
        },
        @INC
    );
    my $first = eval { Test::Mutation::CompilerInputs::_load_windows_path(); 1 };    ## no critic (Subroutines::ProtectPrivateSubs)
    ok !$first, 'the first path dependency failure reaches the compiler';
    my $retry = eval { Test::Mutation::CompilerInputs::_load_windows_path(); 1 };    ## no critic (Subroutines::ProtectPrivateSubs)
    ok $retry, 'a later compiler can retry the path dependency';
}
ok exists $INC{$dependency}, 'the successful retry records the loaded dependency';
is_deeply [ grep { !/\ASubroutine \w+ redefined at \S*\Q$dependency\E line \d+[.]\n\z/ } @reloaded ], [],
  'the retry warns only about the helper functions it compiles again';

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

my $loader      = sub { return };
my @directories = ( 'relative/lib', '/absolute/lib' );
for my $entries ( [ $loader, @directories ], [ ( reverse @directories ), $loader ] ) {
    ## no critic (Subroutines::ProtectPrivateSubs)
    my $observed = Test::Mutation::CompilerInputs::_directories(@$entries);
    my @expected = map { Test::Mutation::CompilerInputs::_absolute($_) } @directories;
    is_deeply [ sort keys %$observed ], [ sort @expected ], 'a loader position cannot hide later include directories';
    ## use critic
}
done_testing;
