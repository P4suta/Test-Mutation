use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(all_records lib_dir project run_perl write_file);

my $root   = project();
my $source = write_file( "$root/lib/Measured.pm", "package Measured; sub value { 41 } 1;\n" );
write_file( "$root/process.pl", <<'PERL' );
use strict;
use warnings;
use Test::Mutation::Shim ();
my ($source, $records) = @ARGV;
Test::Mutation::Shim::activate({ observe => 1, targets => [{ original => $source, serve => $source }] }, $records);
{
    my $other_process = $$ + 1;
    local $$ = $other_process;
    mkdir "$records/$$.rec" or die "occupy child record: $!";
    Test::Mutation::Shim::seen(0);
    Test::Mutation::Shim::seen(0);
    rmdir "$records/$$.rec" or die "remove occupied record: $!";
}
print "$$";
PERL
my $ran = run_perl( root => $root, args => [ '-I' . lib_dir(), 'process.pl', $source, "$root/records" ] );
is $ran->{status}, 0, 'the process continues when its new record cannot open' or diag $ran->{stderr};
like $ran->{stderr}, qr/mutation: cannot open record/, 'the unavailable record is diagnosed';
is_deeply [ grep { $_->[0] ne 'begin' } @{ all_records($root) } ], [ [ 'end', $ran->{stdout} ] ],
  'observations under a changed process ID cannot reach the previous record';

subtest 'recording requires a nonempty directory' => sub {
    my $project = project();
    mkdir "$project/0" or die "create recording directory: $!";
    write_file( "$project/directory.pl", <<'PERL' );
use strict;
use warnings;
BEGIN {
    *CORE::GLOBAL::open = sub (*;$@) {
        if (@_ == 3 && $_[1] =~ />/ && caller eq 'Test::Mutation::Shim') {
            die "unexpected recording path $_[2]\n"
              unless defined $ARGV[1] && $ARGV[1] eq '0' && $_[2] =~ m{\A0/\d+\.(?:inc|rec)\z};
        }
        return @_ == 3 ? CORE::open($_[0], $_[1], $_[2]) : CORE::open($_[0], $_[1]);
    };
}
use Test::Mutation::Shim ();
my ($entry, $directory) = @ARGV;
if ($entry eq 'activate') {
    Test::Mutation::Shim::activate({ includes => 1, observe => 1, targets => [] }, $directory);
}
else {
    Test::Mutation::Shim::trace_source(0, __FILE__, __FILE__, $directory, 0);
}
print $$;
PERL
    for my $entry (qw(activate trace_source)) {
        for my $case ( [ 'missing' ], [ 'empty', q{} ], [ 'zero', '0' ] ) {
            my ( $name, @arguments ) = @$case;
            my $run = run_perl( root => $project, args => [ '-I' . lib_dir(), 'directory.pl', $entry, @arguments ] );
            is_deeply [ @$run{qw(status stderr)} ], [ 0, q{} ], "$entry accepts the $name directory value"
              or diag $run->{stderr};
            if ( $name eq 'zero' ) {
                my $base = "$project/0/$run->{stdout}";
                ok -s "$base.rec", "$entry writes observations in the relative directory named zero";
                ok -s "$base.inc", 'include paths reach the same relative directory' if $entry eq 'activate';
            }
        }
    }
};

my $observation = <<'PERL';
use strict;
use warnings;
use Test::Mutation::Shim ();
{
    package LoadRegistry;
    sub TIEHASH { my $class = shift; return bless [@_], $class }
    sub FIRSTKEY { return 0 }
    sub NEXTKEY { return $_[1] + 1 < @{$_[0]} ? $_[1] + 1 : undef }
    sub FETCH { return $_[0]->[$_[1]] }
}
my ($mode, $root) = @ARGV;
my $original = "$root/lib/Measured.pm";
my @targets = ({ original => $original, serve => $original });
my $alias = $mode eq 'suffix' ? './lib//Measured.pm' : './lib/Measured.pm';
if ($mode eq 'suffix') {
    my $peer = "$root/other/lib/Measured.pm";
    push @targets, { original => $peer, serve => $peer };
}
my $started = 0;
my $identity = \&Test::Mutation::Shim::_identity;
{
    no warnings 'redefine';
    local *Test::Mutation::Shim::_identity = sub {
        my ($path) = @_;
        if ($path eq '.') {
            return if !$started && $mode eq 'no initial directory';
            return ($started ? 19 : 17, 'same-inode') if $mode eq 'different device';
        }
        return $identity->($original) if $path eq 'D:/lib/Measured.pm' || $path eq '//server/share/Measured.pm';
        return $identity->($path);
    };
    Test::Mutation::Shim::activate({ observe => 1, placed => 1, targets => \@targets }, "$root/records");
    $started = 1;
    require $alias;
    print Measured::value(), "\n";
    my @entries = ($INC{$alias});
    if ($mode eq 'ordered' || $mode eq 'drive' || $mode eq 'share') {
        chdir 'other' or die "enter other directory: $!";
        @entries = $mode eq 'ordered' ? ($alias, $original)
          : ($mode eq 'drive' ? 'D:/lib/Measured.pm' : '//server/share/Measured.pm');
    }
    my $system = $mode eq 'drive' || $mode eq 'share' ? 'MSWin32' : $^O;
    local $^O = $system;
    local %INC;
    tie %INC, 'LoadRegistry', @entries;
    Test::Mutation::Shim::finish();
}
PERL
for my $case (
    [ 'stable',               1 ],
    [ 'no initial directory', 0 ],
    [ 'different device',     0 ],
    [ 'suffix',               0 ],
    [ 'ordered',              1 ],
    [ 'drive',                1 ],
    [ 'share',                1 ],
  )
{
    my ( $mode, $observed ) = @$case;
    my $project = project();
    my $file    = write_file( "$project/lib/Measured.pm", "package Measured; sub value { 41 } 1;\n" );
    write_file( "$project/other/lib/Measured.pm", "package Measured; sub value { 29 } 1;\n" );
    write_file( "$project/registry.pl",           $observation );
    my $run = run_perl( root => $project, args => [ '-I' . lib_dir(), 'registry.pl', $mode, $project ] );
    is_deeply [ @$run{qw(status stdout stderr)} ], [ 0, "41\n", q{} ],
      "$mode observes the loaded file without warnings";
    my @seen;

    for my $event ( @{ all_records($project) } ) {
        last if $event->[0] eq 'end';
        push @seen, $event if $event->[0] eq 'blind';
    }
    is_deeply \@seen, $observed ? [ [ 'blind', $file, 'loaded-at-exit' ] ] : [],
      "$mode attributes only a proven identity";
}
done_testing;
