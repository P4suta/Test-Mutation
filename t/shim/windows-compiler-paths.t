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
    my $checkout = "C:/checkout/\xe9/lib";
    if ( $^O eq 'MSWin32' ) {
        $absolute->($checkout);
    }
    else {
        local $^O              = 'MSWin32';
        local $INC{'Win32.pm'} = 'host code page fixture';
        local *Win32::GetACP   = sub { return 1252 };
        $absolute->($checkout);
    }
    *Test::Mutation::CompilerInputs::_absolute = sub {
        my ($path) = @_;
        return $absolute->($path) unless defined $path && $path =~ /\AQ:/;
        local $^O              = 'MSWin32';
        local @File::Spec::ISA = ('File::Spec::Win32');
        local *Test::Mutation::CompilerInputs::_windows_encoding = sub { return 'cp932' };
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
    my @drives;
    local *Cwd::getcwd  = sub { return 'C:/current' };
    local *Cwd::getdcwd = sub { push @drives, uc $_[0]; return };
    my $encoding = sub { return 'cp932' };
    is Test::Mutation::Windows::LexicalPath::absolute( 'D:relative', $encoding ), undef,
      'unavailable drive context cannot attribute a read to the current drive';
    is Test::Mutation::Windows::LexicalPath::absolute( 'c:relative', $encoding ), 'C:/current/relative',
      'the current directory still resolves a relative name on the same drive';
    is Test::Mutation::Windows::LexicalPath::absolute( '/lib/entry', $encoding ), 'C:/lib/entry',
      'a rooted input takes its drive from the current directory';
    is Test::Mutation::Windows::LexicalPath::absolute( 'Q:/lib/./nested//entry', $encoding ), 'Q:/lib/nested/entry',
      'a fully qualified input has one canonical spelling for redundant separators and dots';
    is_deeply \@drives, [ 'D:', 'C:' ], 'only drive-relative inputs request a per-drive directory';
}
{
    require Test::Mutation::Windows::LexicalPath;
    my $encoding   = sub { return 'cp932' };
    my $unknown    = sub { return 'unavailable-target-encoding' };
    my $error      = 'exception in the target program';
    my $characters = \&Test::Mutation::Windows::LexicalPath::characters;
    my $bytes      = \&Test::Mutation::Windows::LexicalPath::bytes;
    my $ascii      = 'Q:/lib/entry';
    utf8::upgrade($ascii);
    my $native = $bytes->( $ascii, $encoding );
    is $native, $ascii, 'an ASCII character path keeps its spelling';
    ok !utf8::is_utf8($native), 'the target filesystem receives an ASCII byte string';
    {
        local $INC{'Encode.pm'} = undef;
        my $no_page = sub { return q{} };
        is scalar $characters->( "\x83\x5c", $no_page ), undef, 'unidentified path bytes need no decoder';
        is scalar $bytes->( "\x{30bd}", $no_page ), undef, 'a target without a code page declines a non-ASCII name';
    }
    for my $case (
        [ 'a partial byte sequence',      $characters, "Q:/\x83",      $encoding ],
        [ 'an unrepresentable character', $bytes,      "Q:/\x{1f600}", $encoding ],
        [ 'an unknown decoder',           $characters, "\x83\x5c",     $unknown ],
        [ 'an unknown encoder',           $bytes,      "\x{30bd}",     $unknown ],
      )
    {
        my ( $label, $convert, $input, $read_encoding ) = @$case;
        local $@ = $error;
        my $path = $convert->( $input, $read_encoding );
        is_deeply [ $path, $@ ], [ undef, $error ], "$label preserves the target exception";
    }
    local $INC{'Win32.pm'} = undef;
    local $@ = $error;
    my $cached;
    my $fallback = Test::Mutation::Windows::LexicalPath::encoding( \$cached, 932 );
    is_deeply [ $fallback, $@ ], [ 'cp932', $error ], 'a missing Win32 module preserves the target exception';
}
done_testing;
