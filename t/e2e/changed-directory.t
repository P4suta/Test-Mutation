use v5.36;
use Test2::V0;
use B          ();
use File::Temp ();
use lib 't/e2e/lib', 't/lib';
use PhysicalPath;
use Fixture qw(run_fixture statuses write_file);

# prove names its library directories in full, so a test may change its directory before it loads a module.

my $root = PhysicalPath::temporary();

# A temporary directory may hold a quote or a dollar sign, so the generated test reads the directory as a Perl literal.
my $elsewhere = B::perlstring("$root/elsewhere");
write_file( "$root/lib/Late.pm",
    "package Late;\nuse strict;\nuse warnings;\nsub next_one { return \$_[0] + 1 }\n1;\n" );
write_file( "$root/t/late.t", <<"PERL" );
use Test::More tests => 4;
use File::Spec ();
use File::Temp ();
chdir File::Temp::tempdir( CLEANUP => 1 ) or die \$!;
require Late;
is Late::next_one(2), 3, 'the next one';
my \@full = map { File::Spec->canonpath(\$_) } grep { File::Spec->file_name_is_absolute(\$_) } \@INC;
is scalar( grep { /\\blib\\z/ && -f "\$_/Late.pm" } \@full ), 1, 'the relative directory is named in full';
is scalar( grep { \$_ eq File::Spec->canonpath($elsewhere) } \@full ), 1, 'a directory named in full stays';
ok \$^W, 'another switch stays';
PERL

my ($result) = run_fixture( $root, switch => [ '-Ilib', "-I$root/elsewhere", '-w' ] );
is $result->baseline_failures, [], 'the unmodified run passes';
is statuses($result),
  {
    'lib/Late.pm:4 removed the body of next_one' => 'Killed',
    'lib/Late.pm:4 removed the return value'     => 'Killed',
    'lib/Late.pm:4 replaced + with -'            => 'Killed',
  },
  'the mutants of a module that loads after the change of directory are measured';

done_testing;
