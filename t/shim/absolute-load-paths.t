use strict;
use warnings;
use Cwd        ();
use File::Path ();
use File::Spec ();
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(all_records lib_dir project record_files run_bare write_file);

my $root = project() . '/load [inputs]';
File::Path::mkpath("$root/records");
my $target        = write_file( "$root/lib/Located.pm", "package Located; sub result { 43 } 1;\n" );
my $library       = File::Spec->canonpath("$root/lib");
my $native_target = File::Spec->canonpath($target);
write_file( "$root/spec",    "includes\t1\nobserve\t1\nplaced\t1\ntarget\t$target\t$target\n" );
write_file( "$root/load.pl", <<'PERL' );
my $path = shift;
require $path;
print Located::result();
PERL
my $run = ShimHarness::run_bare(
    root => $root,
    args => [ '-I' . lib_dir(), "-I$library", '-MTest::Mutation::Shim', 'load.pl', $native_target ],
    env  => { TEST_MUTATION_SPEC => "$root/spec", TEST_MUTATION_RECORD => "$root/records" }
);
is $run->{status}, 0,    'Perl loads the module by its native absolute path' or diag $run->{stderr};
is $run->{stdout}, '43', 'the target supplies the value';
is_deeply [ grep { $_->[0] eq 'blind' } @{ all_records($root) } ], [ [ 'blind', $target, 'loaded-at-exit' ] ],
  'the recorded target is the file that Perl loaded';
my ($name) = record_files( "$root/records", qr/\.inc\z/ );
open my $list, '<:raw', $name or die "read includes: $!";
my @lines = <$list>;
chomp @lines;
my @includes = map { pack 'H*', $_ } @lines;
close $list or die "close includes: $!";
ok scalar( grep { -d $_ && Cwd::abs_path($_) eq Cwd::abs_path($library) } @includes ),
  'a native absolute include directory still locates the library';

subtest 'Windows path normalization preserves the bytes of a multibyte file name' => sub {
    require Test::Mutation::Shim;
    my $disk_path = Test::Mutation::Shim->can('_disk_path');
    my $native    = pack( 'H*', '835c' );
    no warnings qw(once redefine);
    local $^O              = 'MSWin32';
    local $INC{'Win32.pm'} = 'fixture';
    local *Win32::GetACP   = sub { return 932 };
    is $disk_path->("C:\\lib\\$native.pm"),  "C:/lib/$native.pm",  'only native directory separators change';
    is $disk_path->("C:\\lib\\\x{30bd}.pm"), "C:/lib/\x{30bd}.pm", 'a character path stays a character path';
    is $disk_path->('C:\\lib\\plain.pm'),    'C:/lib/plain.pm',    'ASCII paths use forward slashes';
    my $include_path = Test::Mutation::Shim->can('_windows_include_path');
    ok $include_path, 'the shim resolves Windows include directories by character' or return;
    local *Cwd::getcwd  = sub { return "C:\\source\\$native" };
    local *Cwd::getdcwd = sub {
        my ($volume) = @_;
        return $volume eq 'D:' ? "D:\\source\\$native" : undef;
    };
    is $include_path->('lib'), "C:/source/$native/lib",         'a drive path keeps its multibyte parent component';
    is $include_path->("C:\\libs\\$native"), "C:/libs/$native", 'an absolute include path keeps its multibyte leaf';
    is $include_path->('D:lib'), "D:/source/$native/lib",       'a drive-relative include uses that drive directory';
    is $include_path->("\\libs\\$native"), "C:/libs/$native",   'a rooted include uses the current drive';
    done_testing;
};

done_testing;
