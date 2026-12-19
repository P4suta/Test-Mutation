use v5.36;
use Test2::V0;
use File::Glob               ();
use Carton::Dist             ();
use CPAN::Meta::Requirements ();
use File::Temp               ();
use lib 't/lib', 't/e2e/lib', 'xt/lib';
use Fixture qw(write_file);
use Gate;
use LockedPrerequisites    ();
use Test::Mutation::Source ();

# cpm takes a module that the snapshot lacks from MetaCPAN without a failure, so an incomplete snapshot unlocks a version in silence.
# The gate reads the snapshot for every platform and Perl series, since no single machine installs every locked distribution.

my $SCRATCH = File::Temp::tempdir( CLEANUP => 1 );
my $RUNNING = '5.' . int( ( $] - 5 ) * 1000 + 0.5 );
my @SERIES  = map { '5.' . ( 0 + substr $_, 2, 3 ) } LockedPrerequisites::series('5.036')->@*;

my $DECLARED = <<'CPANFILE';
requires 'perl', '5.036';
requires 'Runtime::Thing', '1.0';
requires 'Test2::Suite',   '0.000162';
requires 'Windows::Thing', '2.0' if $^O eq 'MSWin32';
on develop => sub { requires 'Tool::Thing', '3.0' };
CPANFILE

sub targets ($declared) {
    state $written = 0;
    return LockedPrerequisites::targets( write_file( "$SCRATCH/" . ++$written . '/cpanfile', $declared ) );
}

sub distribution ( $name, $provides, $requires = {} ) {
    return Carton::Dist->new(
        name         => $name,
        pathname     => "A/AU/AUTHOR/$name.tar.gz",
        provides     => { map { $_ => { version => $provides->{$_} } } keys $provides->%* },
        requirements => CPAN::Meta::Requirements->from_string_hash($requires),
    );
}

# The older series lack Test2::Suite in their core, the newer ones hold it, and every series holds strict.
my %LOCKED = (
    runtime =>
      distribution( 'Runtime-Thing-1.0', { 'Runtime::Thing' => '1.0' }, { 'Helper::Thing' => '0.5', strict => 0 } ),
    helper  => distribution( 'Helper-Thing-0.5',     { 'Helper::Thing'  => '0.5' } ),
    suite   => distribution( 'Test-Simple-1.302219', { 'Test2::Suite'   => '1.302219', 'Test::More' => '1.302219' } ),
    windows => distribution( 'Windows-Thing-2.0',    { 'Windows::Thing' => '2.0' } ),
    tool    => distribution( 'Tool-Thing-3.0',       { 'Tool::Thing'    => '3.0' } ),
);

sub without (@left_out) {
    my %left_out = map { $_ => 1 } @left_out;
    return [ map { $LOCKED{$_} } grep { !$left_out{$_} } sort keys %LOCKED ];
}

sub names ($distributions) {
    return [ map { $_->name } $distributions->@* ];
}

sub gaps ( $module, $platforms, $series, $why = q{} ) {
    my @gaps;
    for my $platform ( $platforms->@* ) {
        push @gaps, map { "$platform on Perl $_ has no locked $module$why" } $series->@*;
    }
    return \@gaps;
}

# An install with the default resolvers of cpm asks MetaCPAN for whatever the snapshot lacks.
sub open_installs ($text) {
    my $locked = 'cpm install --resolver snapshot --no-default-resolvers ';
    return [ grep { /\bcpm[ ]install\b/ && index( $_, $locked ) < 0 } split /\n/, $text ];
}

my @PLATFORMS = qw(MSWin32 darwin linux);

subtest 'the series run from the oldest that cpanfile admits to the one that runs the gate' => sub {
    is $SERIES[0],                                  '5.36',      'the oldest series';
    is $SERIES[-1],                                 $RUNNING,    'the series of this Perl';
    is [ grep { ( split /[.]/ )[1] % 2 } @SERIES ], [],          'no development series';
    is scalar( targets($DECLARED)->@* ),            3 * @SERIES, 'one target for each platform and series';
};

subtest 'the rules accept a complete lock' => sub {
    my $targets = targets($DECLARED);
    is LockedPrerequisites::unmet( $targets, without() ),     [], 'every target finds what it asks for';
    is LockedPrerequisites::unreached( $targets, without() ), [], 'the installs pass through every distribution';
};

subtest 'the rules reject a module that the core of an older series lacks' => sub {
    is LockedPrerequisites::unmet( targets($DECLARED), without('suite') ),
      gaps( 'Test2::Suite 0.000162', \@PLATFORMS, [ '5.36', '5.38' ] ),
      'the series before Perl 5.40 would take the module from outside the snapshot';
};

subtest 'the rules reject a missing distribution of one platform' => sub {
    is LockedPrerequisites::unmet( targets($DECLARED), without('windows') ),
      gaps( 'Windows::Thing 2.0', ['MSWin32'], \@SERIES ), 'Windows alone asks for the distribution';
};

subtest 'the rules reject a missing development tool for the series that runs the gate' => sub {
    is LockedPrerequisites::unmet( targets($DECLARED), without('tool') ),
      gaps( 'Tool::Thing 3.0', \@PLATFORMS, [$RUNNING] ), 'no other series installs the development phase';
};

subtest 'the rules reject a missing prerequisite of a locked distribution' => sub {
    is LockedPrerequisites::unmet( targets($DECLARED), without('helper') ),
      gaps( 'Helper::Thing 0.5', \@PLATFORMS, \@SERIES ),
      'every target passes through the distribution that asks for it';
};

subtest 'the rules reject a locked version below the asked one' => sub {
    my $old = distribution( 'Runtime-Thing-0.9', { 'Runtime::Thing' => '0.9' }, { 'Helper::Thing' => '0.5' } );
    is LockedPrerequisites::unmet( targets($DECLARED), [ $old, without('runtime')->@* ] ),
      gaps( 'Runtime::Thing 1.0', \@PLATFORMS, \@SERIES ), 'no distribution and no core holds the asked version';
};

subtest 'the rules reject a distribution that no install passes through' => sub {
    my $stray = distribution( 'Stray-Thing-1.0', { 'Stray::Thing' => '1.0' } );
    is LockedPrerequisites::unreached( targets($DECLARED), [ $stray, without()->@* ] ), ['Stray-Thing-1.0'],
      'a distribution outside every chain of prerequisites';
};

subtest 'a lock keeps what this machine leaves out' => sub {
    my $newer = distribution( 'Helper-Thing-0.6', { 'Helper::Thing' => '0.6' } );
    my $stray = distribution( 'Stray-Thing-1.0',  { 'Stray::Thing'  => '1.0' } );
    my $held  = [ $newer, $stray, without( 'helper', 'suite', 'windows' )->@* ];
    is names( LockedPrerequisites::merged( targets($DECLARED), without(), $held ) ), names( without() ),
      'the other platform, the older series, and each accepted version stay';
    is names( LockedPrerequisites::merged( targets($DECLARED), [], [ $stray, without()->@* ] ) ), names( without() ),
      'a first lock takes what the targets ask for and nothing else';
};

subtest 'a lock takes a new distribution for what cpanfile asks beyond the old one' => sub {
    my $asked   = $DECLARED =~ s/'1[.]0'/'1.1'/r;
    my $runtime = distribution( 'Runtime-Thing-1.1', { 'Runtime::Thing' => '1.1' }, { 'Helper::Thing' => '0.6' } );
    my $helper  = distribution( 'Helper-Thing-0.6', { 'Helper::Thing' => '0.6' } );
    my $locked  = LockedPrerequisites::merged( targets($asked), without(), [ $runtime, $helper, $LOCKED{tool} ] );
    is names($locked), [ sort 'Runtime-Thing-1.1', 'Helper-Thing-0.6', names( without( 'runtime', 'helper' ) )->@* ],
      'the new version and the version that it asks for replace the old ones';
    is LockedPrerequisites::unmet( targets($asked), $locked ), [], 'the lock is complete';
};

subtest 'a lock drops what no install passes through any longer' => sub {
    my $asked = $DECLARED =~ s/^requires 'Windows.*\n//mr;
    is names( LockedPrerequisites::merged( targets($asked), without(), without('windows') ) ),
      names( without('windows') ),
      'the distribution of a removed prerequisite leaves the snapshot';
};

subtest 'a lock rejects a version that this machine leaves unlocked' => sub {
    my $asked  = $DECLARED =~ s/'2[.]0'/'2.1'/r;
    my $locked = LockedPrerequisites::merged( targets($asked), without(), without( 'suite', 'windows' ) );
    is names($locked), names( without('windows') ), 'the distribution below the asked version leaves the lock';
    is LockedPrerequisites::unmet( targets($asked), $locked ), gaps( 'Windows::Thing 2.1', ['MSWin32'], \@SERIES ),
      'the lock names the platform and each series that would leave the snapshot';
};

subtest 'a lock replaces a distribution whose own prerequisite the new cpanfile excludes' => sub {
    my $asked   = ( $DECLARED =~ s/'1[.]0'/'1.1'/r ) . "requires 'Helper::Thing', '0.6';\n";
    my $bound   = distribution( 'Runtime-Thing-1.0', { 'Runtime::Thing' => '1.0' }, { 'Helper::Thing' => '< 0.6' } );
    my $runtime = distribution( 'Runtime-Thing-1.1', { 'Runtime::Thing' => '1.1' }, { 'Helper::Thing' => '0.6' } );
    my $helper  = distribution( 'Helper-Thing-0.6', { 'Helper::Thing' => '0.6' } );
    my $old     = [ $bound, without('runtime')->@* ];
    my $locked  = LockedPrerequisites::merged( targets($asked), $old, [ $runtime, $helper, $LOCKED{tool} ] );
    is names($locked), [ sort 'Runtime-Thing-1.1', 'Helper-Thing-0.6', names( without( 'runtime', 'helper' ) )->@* ],
      'the range of the replaced distribution holds back no replacement';
    is LockedPrerequisites::unmet( targets($asked), $locked ), [], 'the lock is complete';
};

subtest 'the rules reject two ranges of a module that no version meets' => sub {
    my $asked  = $DECLARED . "requires 'Helper::Thing', '0.5';\n";
    my $bound  = distribution( 'Runtime-Thing-1.0', { 'Runtime::Thing' => '1.0' }, { 'Helper::Thing' => '< 0.5' } );
    my $newer  = distribution( 'Helper-Thing-0.6', { 'Helper::Thing' => '0.6' } );
    my $locked = [ $bound, without('runtime')->@* ];
    my $ranges = '< 0.5 from Runtime-Thing-1.0, 0.5 from cpanfile';
    my @clash;
    for my $platform (@PLATFORMS) {
        push @clash,
          map { "$platform on Perl $_ asks for versions of Helper::Thing that exclude each other: $ranges" } @SERIES;
    }
    is LockedPrerequisites::unmet( targets($asked), $locked ), \@clash,
      'a clash names its platform, its series, and each range with the one that asks for it';
    my $machine = [ $newer, grep { $_->name ne 'Helper-Thing-0.5' } $locked->@* ];
    is names( LockedPrerequisites::merged( targets($asked), $locked, $machine ) ),
      [ sort map { $_->name } $locked->@* ],
      'the clash stays while this machine holds the distribution that refuses';
};

subtest 'a lock replaces a kept distribution whose range refuses what cpanfile now asks for' => sub {
    my $asked   = $DECLARED . "requires 'Another::Thing', '1.0';\nrequires 'Helper::Thing', '0.6';\n";
    my $bound   = distribution( 'Runtime-Thing-1.0', { 'Runtime::Thing' => '1.0' }, { 'Helper::Thing' => '< 0.6' } );
    my $other   = distribution( 'Another-Thing-1.0', { 'Another::Thing' => '1.0' }, { 'Helper::Thing' => '0.5' } );
    my $runtime = distribution( 'Runtime-Thing-1.1', { 'Runtime::Thing' => '1.1' }, { 'Helper::Thing' => '0.6' } );
    my $another = distribution( 'Another-Thing-1.1', { 'Another::Thing' => '1.1' }, { 'Helper::Thing' => '0.5' } );
    my $helper  = distribution( 'Helper-Thing-0.6', { 'Helper::Thing' => '0.6' } );
    my $old     = [ $bound, $other, without('runtime')->@* ];
    my $locked  = LockedPrerequisites::merged( targets($asked), $old, [ $another, $runtime, $helper, $LOCKED{tool} ] );
    is names($locked),
      [ sort 'Another-Thing-1.0', 'Runtime-Thing-1.1', 'Helper-Thing-0.6',
        names( without( 'runtime', 'helper' ) )->@* ],
      'the distribution of this machine stands in for the one that refuses, and the one that accepts stays';
    is LockedPrerequisites::unmet( targets($asked), $locked ), [], 'the lock is complete';
};

subtest 'a lock replaces a kept distribution whose range refuses the version that this machine uses' => sub {
    my $asked   = $DECLARED . "requires 'Helper::Thing', '0.6';\n";
    my $bound   = distribution( 'Runtime-Thing-1.0', { 'Runtime::Thing' => '1.0' }, { 'Helper::Thing' => '<= 0.65' } );
    my $runtime = distribution( 'Runtime-Thing-1.1', { 'Runtime::Thing' => '1.1' }, { 'Helper::Thing' => '0.6' } );
    my $helper  = distribution( 'Helper-Thing-0.7', { 'Helper::Thing' => '0.7' } );
    my $old     = [ $bound, without('runtime')->@* ];
    my $locked  = LockedPrerequisites::merged( targets($asked), $old, [ $runtime, $helper, $LOCKED{tool} ] );
    is names($locked), [ sort 'Runtime-Thing-1.1', 'Helper-Thing-0.7', names( without( 'runtime', 'helper' ) )->@* ],
      'a range that leaves a gap without a clash gives way as well';
    is LockedPrerequisites::unmet( targets($asked), $locked ), [], 'the lock is complete';
};

subtest 'a lock replaces a kept distribution whose range refuses the core of this Perl' => sub {
    my $asked   = $DECLARED . "requires 'strict', '1.0';\n";
    my %needs   = ( 'Helper::Thing' => '0.5' );
    my $bound   = distribution( 'Runtime-Thing-1.0', { 'Runtime::Thing' => '1.0' }, { %needs, strict => '< 1.0' } );
    my $runtime = distribution( 'Runtime-Thing-1.1', { 'Runtime::Thing' => '1.1' }, { %needs, strict => '1.0' } );
    my $old     = [ $bound, without('runtime')->@* ];
    my $locked  = LockedPrerequisites::merged( targets($asked), $old, [ $runtime, without('runtime')->@* ] );
    is names($locked), [ sort 'Runtime-Thing-1.1', names( without('runtime') )->@* ],
      'the core stands for the version in use where this machine holds no distribution of the module';
    is LockedPrerequisites::unmet( targets($asked), $locked ), [], 'the lock is complete';
};

subtest 'the rules reject two locked distributions that ask for more than the other one holds' => sub {
    my $asked   = $DECLARED . "requires 'Helper::Thing', '0.5';\n";
    my $runtime = distribution( 'Runtime-Thing-1.0', { 'Runtime::Thing' => '1.0' }, { 'Helper::Thing'  => '0.6' } );
    my $helper  = distribution( 'Helper-Thing-0.5',  { 'Helper::Thing'  => '0.5' }, { 'Runtime::Thing' => '1.1' } );
    my @unmet;
    for my $platform (@PLATFORMS) {
        for my $series (@SERIES) {
            push @unmet, map { "$platform on Perl $series has no locked $_" } 'Helper::Thing 0.6', 'Runtime::Thing 1.1';
        }
    }
    is LockedPrerequisites::unmet( targets($asked), [ $runtime, $helper, without( 'runtime', 'helper' )->@* ] ),
      \@unmet, 'each install passes through both of them and meets both ranges';
};

subtest 'the rules reject a distribution that asks for a newer Perl than a series' => sub {
    my $young = distribution( 'Helper-Thing-0.5', { 'Helper::Thing' => '0.5' }, { perl => '5.040' } );
    is LockedPrerequisites::unmet( targets($DECLARED), [ $young, without('helper')->@* ] ),
      gaps( 'Helper::Thing 0.5', \@PLATFORMS, [ '5.36', '5.38' ], ', and Helper-Thing-0.5 asks for perl 5.040' ),
      'the series before Perl 5.40 cannot install the distribution';
};

subtest 'the rules leave a distribution aside where the core of every series serves' => sub {
    my $shadow = distribution( 'strict-0.01', { strict => '0.01' } );
    my $locked = [ $shadow, without()->@* ];
    is LockedPrerequisites::unmet( targets($DECLARED), $locked ), [], 'every series holds the module in its core';
    is LockedPrerequisites::unreached( targets($DECLARED), $locked ), ['strict-0.01'],
      'no install passes through the distribution';
};

subtest 'the rules reject a core module that a passed distribution holds below the asked version' => sub {
    my $runtime =
      distribution( 'Runtime-Thing-1.0', { 'Runtime::Thing' => '1.0' }, { 'Helper::Thing' => '0.5', strict => '1.0' } );
    my $helper = distribution( 'Helper-Thing-0.5', { 'Helper::Thing' => '0.5', strict => '0.01' } );
    is LockedPrerequisites::unmet( targets($DECLARED), [ $runtime, $helper, without( 'runtime', 'helper' )->@* ] ),
      gaps( 'strict 1.0', \@PLATFORMS, \@SERIES ), 'the local library comes before the core';
};

subtest 'a lock rejects a new distribution for a series whose Perl it refuses' => sub {
    my $asked = $DECLARED =~ s/'1[.]0'/'1.1'/r;
    my $young =
      distribution( 'Runtime-Thing-1.1', { 'Runtime::Thing' => '1.1' }, { 'Helper::Thing' => '0.5', perl => '5.040' } );
    my $locked = LockedPrerequisites::merged( targets($asked), without(), [ $young, without('runtime')->@* ] );
    is LockedPrerequisites::unmet( targets($asked), $locked ),
      gaps( 'Runtime::Thing 1.1', \@PLATFORMS, [ '5.36', '5.38' ], ', and Runtime-Thing-1.1 asks for perl 5.040' ),
      'the lock names each series that the new distribution leaves out';
};

# A project whose snapshot holds the given distributions, and an install that records what one machine would hold.
sub project ( $declared, $before, $machine ) {
    state $projects = 0;
    my $root     = "$SCRATCH/project-" . ++$projects;
    my $cpanfile = write_file( "$root/cpanfile", $declared );
    my $snapshot = "$root/cpanfile.snapshot";
    LockedPrerequisites::save( $snapshot, $before );
    return ( $snapshot, $cpanfile, sub { LockedPrerequisites::save( $snapshot, $machine ); return } );
}

subtest 'a lock writes the distributions of every target into the snapshot' => sub {
    my $newer = distribution( 'Helper-Thing-0.6', { 'Helper::Thing' => '0.6' } );
    my ( $snapshot, $cpanfile, $install ) =
      project( $DECLARED, without(), [ $newer, without( 'helper', 'suite', 'windows' )->@* ] );
    my $before = Test::Mutation::Source::read_bytes($snapshot);
    LockedPrerequisites::rewrite( $snapshot, $cpanfile, $install );
    is Test::Mutation::Source::read_bytes($snapshot), $before,
      'the lock of an unchanged cpanfile on one machine leaves the snapshot as it stood';
};

subtest 'a lock rejects a gap and restores the snapshot' => sub {
    my $asked = $DECLARED =~ s/'2[.]0'/'2.1'/r;
    my ( $snapshot, $cpanfile, $install ) = project( $asked, without(), without( 'suite', 'windows' ) );
    my $before = Test::Mutation::Source::read_bytes($snapshot);
    like dies { LockedPrerequisites::rewrite( $snapshot, $cpanfile, $install ) },
      qr/closes these gaps:\n  MSWin32 on Perl 5[.]36 has no locked Windows::Thing 2[.]1\n.*Lock once more/s,
      'the lock names the platform and the series of each gap';
    is Test::Mutation::Source::read_bytes($snapshot), $before, 'the snapshot stands as before the install';
};

subtest 'a lock rejects a failed install and restores the snapshot' => sub {
    my ( $snapshot, $cpanfile, $install ) = project( $DECLARED, without(), without( 'suite', 'windows' ) );
    my $before = Test::Mutation::Source::read_bytes($snapshot);
    my $failed = sub { $install->(); die "carton install failed\n" };
    like dies { LockedPrerequisites::rewrite( $snapshot, $cpanfile, $failed ) }, qr/\Acarton install failed\n\z/,
      'the lock passes the failure on';
    is Test::Mutation::Source::read_bytes($snapshot), $before, 'the snapshot stands as before the install';
};

subtest 'a failed lock removes the snapshot that it wrote where none stood' => sub {
    my ( $snapshot, $cpanfile, $install ) = project( $DECLARED, without(), without( 'suite', 'windows' ) );
    unlink $snapshot or die "remove $snapshot: $!\n";
    my $failed = sub { $install->(); die "carton install failed\n" };
    like dies { LockedPrerequisites::rewrite( $snapshot, $cpanfile, $failed ) }, qr/\Acarton install failed\n\z/,
      'the lock passes the failure on';
    ok !-e $snapshot, 'no snapshot stays behind';
};

subtest 'a lock rejects a failed install first when the snapshot cannot go back' => sub {
    my ( $snapshot, $cpanfile ) = project( $DECLARED, without(), without() );
    my $blocked = sub {
        unlink $snapshot or die "remove $snapshot: $!\n";
        mkdir $snapshot  or die "create $snapshot: $!\n";
        die "carton install failed\n";
    };
    my $why = dies { LockedPrerequisites::rewrite( $snapshot, $cpanfile, $blocked ) };
    like $why, qr/\Acarton install failed\n/,                               'the failure of the install comes first';
    like $why, qr/\nThe snapshot stays as the failed lock left it: write /, 'the failed restore follows it';
};

subtest 'the gate rejects an install that may leave the snapshot' => sub {
    is open_installs("RUN cpm install -L local\n"), ['RUN cpm install -L local'],
      'the default resolvers follow the snapshot';
    is open_installs("cpm install --resolver snapshot -L local\n"), ['cpm install --resolver snapshot -L local'],
      'a named resolver alone keeps the default ones behind it';
    is open_installs("cpm install --resolver snapshot --no-default-resolvers -L local\ncarton install --deployment\n"),
      [],
      'the snapshot as the only resolver, and an install that Carton limits to the snapshot';
};

subtest 'every install of the project takes its modules from the snapshot alone' => sub {
    my @files =
      ( 'mise.toml', 'xt/realworld/Dockerfile', sort { $a cmp $b } File::Glob::bsd_glob('.github/workflows/*.yml') );
    my %text     = map { $_ => Test::Mutation::Source::read_bytes($_) } @files;
    my @installs = map { /\bcpm[ ]install\b/g } values %text;
    Gate::findings( 'the installs', [ map { open_installs($_)->@* } values %text ] );
    Gate::checked( 'installs with cpm', scalar @installs, at_least => 4 );
};

subtest 'the snapshot locks every platform and series and holds nothing else' => sub {
    my $targets = LockedPrerequisites::targets('cpanfile');
    my $locked  = LockedPrerequisites::distributions('cpanfile.snapshot');
    Gate::findings(
        'the snapshot',
        [
            LockedPrerequisites::unmet( $targets, $locked )->@*,
            map { "no install passes through $_" } LockedPrerequisites::unreached( $targets, $locked )->@*
        ]
    );
    is names( LockedPrerequisites::merged( $targets, $locked, $locked ) ), names($locked),
      'a lock against the same installs changes nothing';
    LockedPrerequisites::save( "$SCRATCH/written", $locked );
    is Test::Mutation::Source::read_bytes("$SCRATCH/written"), Test::Mutation::Source::read_bytes('cpanfile.snapshot'),
      'the snapshot has the form that the lock writes';
    Gate::checked( 'platforms and series', scalar $targets->@*, at_least => 15 );
    Gate::checked( 'locked distributions', scalar $locked->@*,  at_least => 100 );
};

done_testing;
