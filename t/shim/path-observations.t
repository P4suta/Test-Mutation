use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness          qw(all_records lib_dir project record_files run_bare write_file);
use Test::Mutation::Shim ();

my $basename = Test::Mutation::Shim->can('_basename');
my $disk     = Test::Mutation::Shim->can('_disk_path');
{
    local $^O = 'linux';
    is $basename->('lib/plain\name.pm'), 'plain\name.pm', 'a backslash is part of a POSIX filename';
}
{
    no warnings qw(once redefine);
    local $^O              = 'MSWin32';
    local $INC{'Win32.pm'} = __FILE__;
    local *Win32::GetACP   = sub { return 932 };
    my $leaf = pack 'H*', '835c';
    is $basename->("Q:\\lib\\$leaf.pm"), "$leaf.pm", 'the Windows basename preserves a multibyte character';
    my $unreadable = "Q:\\lib\\\x83";
    is $disk->($unreadable), $unreadable, 'an undecodable filename retains its original bytes';
}

my $root = project();
write_file( "$root/includes.pl", <<'PERL' );
use strict;
use warnings;
use Cwd ();
use File::Spec::Win32 ();
use Test::Mutation::Shim ();
my ($helper) = @ARGV;
my $include = sub {
    my (undef, $file) = @_;
    return unless $file eq 'Test/Mutation/Windows/LexicalPath.pm';
    open my $handle, '<', $helper or die "open path converter: $!";
    return $handle;
};
{
    no warnings qw(once redefine);
    local $^O = 'MSWin32';
    local *Cwd::getcwd = sub { return 'Q:\project' };
    local *Cwd::getdcwd = sub { return };
    local *Test::Mutation::Shim::_identity = sub { return };
    local @INC = ($include, 'Q:\first', 'D:unavailable', 'Q:\last', 'Q:\first');
    Test::Mutation::Shim::activate({ includes => 1, observe => 1, targets => [] }, 'records');
}
PERL
my $module = lib_dir() . '/Test/Mutation/Windows/LexicalPath.pm';
my $run    = run_bare( root => $root, args => [ '-I' . lib_dir(), 'includes.pl', $module ] );
is $run->{status}, 0, 'the include observer can load its path converter on demand' or diag $run->{stderr};
my ($list) = record_files( "$root/records", qr/\.inc\z/ );
ok defined $list, 'the observed process publishes its include list';
if ( defined $list ) {
    open my $handle, '<:raw', $list or die "read include list: $!";
    chomp( my @encoded = <$handle> );
    my @paths = map { pack 'H*', $_ } @encoded;
    close $handle or die "close include list: $!";
    is_deeply \@paths, [ 'Q:/first', 'Q:/last' ],
      'valid include directories on either side of a missing drive appear once';
}
is_deeply [ grep { $_->[0] eq 'error' } @{ all_records($root) } ],
  [ [ 'error', 'records', 'cannot resolve a Windows include directory' ] ],
  'the observer records the directory resolution error';

my $identities = project();
write_file( "$identities/source",      q{source} );
write_file( "$identities/identity.pl", <<'PERL' );
use strict;
use warnings;
BEGIN {
    *CORE::GLOBAL::stat = sub (;$) {
        my ($path) = @_;
        my @stat = CORE::stat($path);
        $stat[1] = 0 if @stat && $path eq 'source';
        return wantarray ? @stat : scalar @stat;
    };
}
use Cwd ();
use Test::Mutation::Shim ();
no warnings qw(once redefine);
local *Cwd::abs_path = sub { return };
local *Test::Mutation::Shim::_native_lookup = sub {
    my (undef, $driver, undef, $operation, $input) = @_;
    die 'unexpected file identity request' unless $driver eq $^X && $operation eq '--file-identity' && $input eq 'source';
    return $ARGV[0];
};
my $identity = Test::Mutation::Shim->can('_identity');
print join(q{:}, map { defined $_ ? $_ : 'unknown' } $identity->('source')), "\n";
PERL
my $shim_file = lib_dir() . '/Test/Mutation/Shim.pm';
open my $source_handle, '<:raw', $shim_file or die "read shim: $!";
my $generation = do { local $/ = undef; <$source_handle> };
close $source_handle                                                       or die "close shim: $!";
$generation =~ s/^my \$IDENTITY_PERL;(?=\r?$)/my \$IDENTITY_PERL = \$^X;/m or die 'missing driver declaration';
write_file( "$identities/staged/Test/Mutation/Shim.pm", $generation );

for my $case (
    [ 'the driver returns a volume and file ID', "$identities/staged", '17-531', "17:531\n" ],
    [ 'the driver cannot identify the file',     "$identities/staged", q{},      "\n" ],
    [ 'the physical name is unavailable',        lib_dir(),            q{},      "\n" ],
  )
{
    my ( $label, $library, $reply, $expected ) = @$case;
    my $result = run_bare( root => $identities, args => [ "-I$library", 'identity.pl', $reply ] );
    is_deeply [ $result->{status}, $result->{stdout}, $result->{stderr} ], [ 0, $expected, q{} ], $label;
}

my $copies   = project();
my $ordinary = "package Enrolled; sub value { 11 } 1;\n";
write_file( "$copies/source/Enrolled.pm",    $ordinary );
write_file( "$copies/installed/Enrolled.pm", $ordinary );
write_file( "$copies/replacement",           "package Enrolled; sub value { 29 } 1;\n" );
write_file( "$copies/require.pl",            <<'PERL' );
use strict;
use warnings;
use Test::Mutation::Shim ();
my $mode = shift;
my $checking = 0;
my $identify = Test::Mutation::Shim->can('_identity');
no warnings qw(once redefine);
local *Test::Mutation::Shim::_identity = sub {
    my ($path) = @_;
    return (7, 93) if $path eq 'installed/Enrolled.pm';
    return $identify->($path) unless $path eq 'source/Enrolled.pm';
    return (7, 31) unless $checking;
    return (8, 31) if $mode eq 'volume';
    return (7, 32) if $mode eq 'file';
    return () if $mode eq 'absent';
    return (7, 31);
};
Test::Mutation::Shim::activate({ targets => [{ original => 'source/Enrolled.pm', serve => 'replacement' }] }, 'records');
$checking = 1;
require Enrolled;
print Enrolled::value(), "\n";
PERL
for my $case (
    [ retained => 29, 'a registered source supplies the replacement to its installed copy' ],
    [ volume   => 11, 'a matching file ID on another volume keeps the installed bytes' ],
    [ file     => 11, 'another file ID on the same volume keeps the installed bytes' ],
    [ absent   => 11, 'an unidentified source keeps the installed bytes' ],
  )
{
    my ( $mode, $value, $label ) = @$case;
    my $result = run_bare( root => $copies, args => [ '-I' . lib_dir(), '-Iinstalled', 'require.pl', $mode ] );
    is_deeply [ $result->{status}, $result->{stdout}, $result->{stderr} ], [ 0, "$value\n", q{} ], $label;
}

for my $outside_exists ( 0, 1 ) {
    my $project = project();
    my $source  = write_file( "$project/lib/Resident.pm", "package Resident; sub value { 13 } 1;\n" );
    my $outside = "$project/original/lib/Resident.pm";
    write_file( $outside,        "package Resident; sub value { 23 } 1;\n" ) if $outside_exists;
    write_file( "$project/spec", "observe\t1\nplaced\t1\ntarget\t$source\t$source\t$outside\n" );
    write_file( "$project/load.pl",
        "require Resident;\nprint Resident::value(), qq{\\n}, \$INC{'Resident.pm'}, qq{\\n};\n" );
    my $result = run_bare(
        root => $project,
        args => [ '-I' . lib_dir(), '-Ilib', '-MTest::Mutation::Shim', 'load.pl' ],
        env  => { TEST_MUTATION_SPEC => "$project/spec", TEST_MUTATION_RECORD => "$project/records" },
    );
    is_deeply [ $result->{status}, $result->{stdout}, $result->{stderr} ], [ 0, "13\nlib/Resident.pm\n", q{} ],
      'the interpreter records the relative name of the loaded module';
    my @observed = grep { $_->[0] eq 'outside' || $_->[0] eq 'blind' } @{ all_records($project) };
    is_deeply \@observed, $outside_exists ? [] : [ [ 'blind', $source, 'loaded-at-exit' ] ],
      $outside_exists
      ? 'two files with the same suffix leave the load unattributed'
      : 'a missing outside file leaves one matching input';
}

done_testing;
