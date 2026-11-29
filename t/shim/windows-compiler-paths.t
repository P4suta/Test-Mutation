use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(lib_dir project run_bare write_file);

my $root = project();
write_file( "$root/observe.pl", <<'PERL' );
use Cwd ();
use File::Spec::Win32 ();
BEGIN {
    my $absolute = Test::Mutation::CompilerInputs->can('_absolute');
    no warnings qw(once redefine);
    *Test::Mutation::CompilerInputs::_absolute = sub {
        my ($path) = @_;
        return $absolute->($path) unless defined $path && $path =~ /\AQ:/;
        local $^O              = 'MSWin32';
        local @File::Spec::ISA = ('File::Spec::Win32');
        local $INC{'Win32.pm'} = 'code page fixture';
        local *Win32::GetACP   = sub { return 932 };
        return $absolute->($path);
    };
    push @INC, pack 'H*', $ENV{COMPILER_INCLUDES};
}
PERL

my $component = pack 'H*', '835c';
my $record    = "$root/records/native";
for my $case ( [ "Q:\\checks\\$component\\lib", "Q:/checks/$component/lib" ], [ "Q:\\checks\\\x83", undef ] ) {
    my ( $include, $expected ) = @$case;
    my $run = run_bare(
        root => $root,
        perl => $ENV{TEST_MUTATION_SECOND_PERL} || $^X,
        env  => { TEST_MUTATION_COMPILER_INPUTS => $record, COMPILER_INCLUDES => unpack( 'H*', $include ) },
        args => [ '-I' . lib_dir(), '-MTest::Mutation::CompilerInputs', '-c', 'observe.pl' ],
    );
    is $run->{status}, 0, 'the target Perl completes its compilation' or diag $run->{stderr};
    if ( defined $expected ) {
        open my $in, '<:raw', $record or die "open compiler record: $!";
        chomp( my @lines = <$in> );
        close $in or die "close compiler record: $!";
        ok scalar( grep { $_ eq unpack( 'H*', $expected ) } @lines ),
          'the record preserves the include directory in the system code page';
        my $helper = 'm' . unpack( 'H*', lib_dir() . '/Test/Mutation/Windows/LexicalPath.pm' );
        ok !scalar( grep { $_ eq $helper } @lines ),
          'the compiler does not record its path conversion code as a project input';
        is $lines[-1], q{.}, 'the driver can read the complete observation';
    }
    else {
        ok !-e $record, 'an invalid directory cannot leave a reusable observation';
    }
}
{
    require Cwd;
    require Test::Mutation::Windows::LexicalPath;
    no warnings qw(once redefine);
    local *Cwd::getcwd  = sub { return 'C:/current' };
    local *Cwd::getdcwd = sub { return };
    my $encoding = sub { return 'cp932' };
    is Test::Mutation::Windows::LexicalPath::absolute( 'D:relative', $encoding ), undef,
      'unavailable drive context cannot attribute a read to the current drive';
    is Test::Mutation::Windows::LexicalPath::absolute( 'c:relative', $encoding ), 'C:/current/relative',
      'the current directory still resolves a relative name on the same drive';
}
{
    require Test::Mutation::Windows::LexicalPath;
    my $encoding = sub { return 'cp932' };
    my $unknown  = sub { return 'unavailable-target-encoding' };
    my $error    = 'exception in the target program';
    local $@ = $error;
    my $bad_byte = Test::Mutation::Windows::LexicalPath::characters( "Q:/\x83", $encoding );
    is_deeply [ $bad_byte, $@ ], [ undef, $error ], 'a partial byte sequence preserves the target exception';
    $@ = $error;
    my $bad_character = Test::Mutation::Windows::LexicalPath::bytes( "Q:/\x{1f600}", $encoding );
    is_deeply [ $bad_character, $@ ], [ undef, $error ], 'an unrepresentable character preserves the target exception';
    $@ = $error;
    my $missing_decoder = Test::Mutation::Windows::LexicalPath::characters( "\x83\x5c", $unknown );
    is_deeply [ $missing_decoder, $@ ], [ undef, $error ], 'an unknown decoder preserves the target exception';
    $@ = $error;
    my $missing_encoder = Test::Mutation::Windows::LexicalPath::bytes( "\x{30bd}", $unknown );
    is_deeply [ $missing_encoder, $@ ], [ undef, $error ], 'an unknown encoder preserves the target exception';
    local $INC{'Win32.pm'};
    $@ = $error;
    my $cached;
    my $fallback = Test::Mutation::Windows::LexicalPath::encoding( \$cached, 932 );
    is_deeply [ $fallback, $@ ], [ 'cp932', $error ], 'a missing Win32 module preserves the target exception';
}
done_testing;
