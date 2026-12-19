use v5.36;
use Test2::V0;
use Cwd ();
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Fixture qw(write_file);
use Test::Mutation::Pool;
use Test::Mutation::Store::Key;

my $directory = PhysicalPath::temporary();
my $selected  = "$directory/alternate perl";
write_file( $selected, "selected program\n" );
my $actual = Cwd::abs_path($^X);
my $config = "first='a'\ncontinued='b'\n";
my $data   = "$actual\0$config";
my $result = { output => $data, errors => 'a separate diagnostic', exit => 0, signal => 0 };
my @calls;
local $ENV{PERL5OPT} = '-MMissing::CallerOption';
no warnings 'redefine';
local *Test::Mutation::Pool::capture = sub ( $command, $cwd ) {
    push @calls, [ $command, $cwd, exists $ENV{PERL5OPT} ? 1 : 0 ];
    die "cannot start the selected process\n" unless $result;
    return $result;
};

my $key;
ok lives { $key = Test::Mutation::Store::Key::interpreter($selected) },
  'the alternate program supplies its configuration';
is \@calls,
  [ [ [ $selected, '-MConfig', '-e', 'print $^X, "\0", Config::config_sh()' ], Cwd::getcwd(), 0 ] ],
  'the supervisor receives each argument separately and a clean startup environment';
is $key,
  Test::Mutation::Store::Key::digest( $selected, Test::Mutation::Store::Key::file($selected),
    $actual, Test::Mutation::Store::Key::file($actual), $config ),
  'the executable and complete configuration both contribute to the key';
is $ENV{PERL5OPT}, '-MMissing::CallerOption', 'the original startup environment is restored';
is Test::Mutation::Store::Key::interpreter_build($selected),
  Test::Mutation::Store::Key::digest( Test::Mutation::Store::Key::file($selected),
    Test::Mutation::Store::Key::file($actual), $config ),
  'relocatable build metadata identifies the two binaries and the compiled configuration';
isa_ok dies { Test::Mutation::Store::Key::interpreter_build( $selected, 'extra' ) }, ['Error::TypeTiny'],
  'the build metadata query requires exactly one interpreter';

for my $failure (
    { exit       => 1 },
    { signal     => 9 },
    { timed_out  => 1 },
    { overflowed => 1 },
    { output     => $actual },
    { output     => "$actual\0" },
    { output     => "$directory/missing\0$config" }, undef
  )
{
    $result = defined $failure ? { output => $data, errors => q{}, exit => 0, signal => 0, %$failure } : undef;
    is dies { Test::Mutation::Store::Key::interpreter_build($selected) }, object { call id => 'interpreter-invalid' },
      'a failed or incomplete query cannot identify a Perl build';
}

done_testing;
