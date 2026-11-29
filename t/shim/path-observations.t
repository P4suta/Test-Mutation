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

done_testing;
