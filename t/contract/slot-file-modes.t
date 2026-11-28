use v5.36;
use Test2::V0;
use Cwd        ();
use Encode     ();
use File::Temp ();
use lib 't/e2e/lib';
use Fixture qw(write_file);
use Test::Mutation::Source;
use Test::Mutation::Workspace::Slot;

my $page = 'UTF-8';
if ( $^O eq 'MSWin32' ) {
    require Win32;
    $page = 'cp' . Win32::GetACP();
}
my ($encoded) = grep { defined } map {
    eval { Encode::encode( $page, $_, Encode::FB_CROAK() | Encode::LEAVE_SRC() ) }
} chr(0x6e2c), chr(0xe9), chr(0x3b1), chr(0x416), chr(0x5d0), chr(0x627), chr(0xe01);
ok defined $encoded, "the active encoding $page supplies a non-ASCII filename";
my $name    = ( $encoded // 'module' ) . ' [slot] &.pm';
my $base    = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $slot    = "$base/slot";
my $outside = write_file( "$base/neighbor/library.pm", "outside\n" );
my $source  = write_file( "$slot/$name",               "initial\n" );
my $alias   = "$base/neighbor/source-link.pm";
link $source, $alias or die "link private fixture: $!";
chmod oct '444', $source or die "protect source: $!";
my $placed = eval { Test::Mutation::Workspace::Slot::install( $slot, $name, "replacement\n", {} ) };
is $placed,                                     [$name], 'a private read-only source can be replaced' or diag $@;
is Test::Mutation::Source::read_bytes($source), "replacement\n", 'the replacement contains the new bytes';
ok !( ( stat $source )[2] & oct '200' ), 'the replacement remains read-only';
is Test::Mutation::Source::read_bytes($alias), "initial\n", 'a hard link outside the slot retains the original bytes';
ok !( ( stat $alias )[2] & oct '200' ), 'a hard link outside the slot remains read-only';
is Test::Mutation::Workspace::Slot::install( $slot, $name, "second replacement\n", {} ), [$name],
  'a read-only file with a single name can also be replaced';
is Test::Mutation::Source::read_bytes($source), "second replacement\n", 'the second replacement publishes its bytes';
ok !( ( stat $source )[2] & oct '200' ), 'the second replacement remains read-only';
like dies { Test::Mutation::Workspace::Slot::install( $slot, '../neighbor/library.pm', 'misplaced', {} ) },
  qr/outside the job copy/, 'the resolved parent must remain in the slot';
is Test::Mutation::Source::read_bytes($outside), "outside\n", 'the neighboring source retains its contents';

if ( $^O eq 'MSWin32' ) {
    open my $reader, '<:raw', $source or die "hold source: $!";
    like dies { Test::Mutation::Workspace::Slot::install( $slot, $name, 'not installed', {} ) },
      qr/cannot rename/, 'a sharing violation prevents replacement';
    is Test::Mutation::Source::read_bytes($source), "second replacement\n",
      'a sharing violation retains the preceding contents';
    ok !( ( stat $source )[2] & oct '200' ), 'a sharing violation restores the original read-only attribute';
    close $reader or die "close source: $!";
}
done_testing;
