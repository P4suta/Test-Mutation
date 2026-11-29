use v5.36;
use Cwd        ();
use File::Copy ();
use File::Temp ();

my $inputs = Cwd::getcwd();
my $work   = File::Temp::tempdir( CLEANUP => 1 );
chdir $work or die "enter $work: $!";
local $ENV{LEAN_PATH} = $work;
File::Copy::copy( "$inputs/$_", $_ ) or die "copy $_: $!" for qw(Measurement.lean Contracts.lean);

sub run_lean ($module) {
    open my $process, q{-|}, 'lean', '-DwarningAsError=true', '-o', "$module.olean", "$module.lean"
      or die "start Lean: $!";
    my $output = do { local $/ = undef; readline $process }
      // q{};
    close $process;
    return ( $?, $output );
}

sub checked ($module) {
    my ( $status, $output ) = run_lean($module);
    die "$module failed ($status)\n$output" if $status;
    return $output;
}

sub rules ($variant) {
    File::Copy::copy( "$inputs/$variant.lean", 'Rules.lean' ) or die "copy $variant: $!";
    checked('Rules');
    return;
}

rules('Rules');
checked('Measurement');
my $axioms   = checked('Contracts');
my %expected = map { $_ => 1 }
  qw(shardPosition sameVerdicts preparedBound twoConfirmations specificProcessTargets passiveProcessTargets ownedGroupTarget unreapedCommandTarget reservedCommandGroup liveCommandFallback confirmedAdoptedChild exhaustedChildWait);
my %allowed = map { $_ => 1 } qw(propext Classical.choice Quot.sound);
for my $line ( split /\n/, $axioms ) {
    my ( $name, $uses ) =
      $line =~ /\A'Measurement\.(\w+)' (?:does not depend on any axioms|depends on axioms: \[([^\]]*)\])\z/;
    die "unexpected axiom report: $line" unless defined $name && delete $expected{$name};
    die "unverified axiom in $name: $uses" if defined $uses && grep { !$allowed{$_} } split /, /, $uses;
    say "Verified $name";
}
die 'missing proof obligations: ' . join( ', ', sort keys %expected ) if %expected;
system( 'leanchecker', qw(Rules Measurement Contracts) ) == 0 or die "kernel replay failed: $?";

open my $model, '<', 'Measurement.lean' or die "read model: $!";
my ( %declaration, $theorem );
while ( readline $model ) {
    $theorem = $1 if /\A(?:private )?(?:def|theorem|structure|inductive) (\w+)/;
    $declaration{$.} = $theorem;
}
close $model or die "close model: $!";
for my $case (
    [ WrongShard      => 'sameVerdicts' ],
    [ ExtraJob        => 'preparedBound' ],
    [ ReservedPid     => 'specificProcessTargets' ],
    [ CallerPid       => 'passiveProcessTargets' ],
    [ CollectedPid    => 'passiveProcessTargets' ],
    [ ForeignSession  => 'ownedGroupTarget' ],
    [ ForeignGroup    => 'ownedGroupTarget' ],
    [ DifferentChild  => 'reservedCommandGroup' ],
    [ FailedChildWait => 'confirmedAdoptedChild' ],
    [ FailedDrain     => 'exhaustedChildWait' ],
  )
{
    my ( $variant, $obligation ) = @$case;
    rules($variant);
    my ( $status, $diagnostic ) = run_lean('Measurement');
    my @lines = $diagnostic =~ /^Measurement\.lean:(\d+):\d+: error\b/gm;
    die "unexpected result for $variant ($status)\n$diagnostic"
      if $status != ( 1 << 8 ) || !@lines || grep { ( $declaration{$_} || q{} ) ne $obligation } @lines;
    say "Rejected $variant at $obligation";
}
chdir $inputs or die "leave $work: $!";
