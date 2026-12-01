use v5.36;
use Test2::V0;
use File::Temp             ();
use Test::Mutation::Source ();

my $base_sources = <<'SOURCES';
Types: deb
# http://snapshot.debian.org/archive/debian/20261104T212339Z
URIs: http://deb.debian.org/debian
Suites: trixie trixie-updates
Components: main

Types: deb
# http://snapshot.debian.org/archive/debian-security/20261104T212339Z
URIs: http://deb.debian.org/debian-security
Suites: trixie-security
Components: main
SOURCES
my $sources = File::Temp->new;
print {$sources} $base_sources;
close $sources or die "close sources: $!";

is system( $^X, 'xt/bin/base-apt-snapshot', "$sources" ), 0, 'the base image snapshot becomes the package source';
my $expected = <<'SOURCES';
Types: deb
URIs: https://snapshot.debian.org/archive/debian/20261104T212339Z
Check-Valid-Until: no
Suites: trixie trixie-updates
Components: main

Types: deb
URIs: https://snapshot.debian.org/archive/debian-security/20261104T212339Z
Check-Valid-Until: no
Suites: trixie-security
Components: main
SOURCES
is Test::Mutation::Source::read_bytes("$sources"), $expected,
  'both package archives use the immutable snapshot over TLS and ignore expired metadata';

my $duplicate = $base_sources;
$duplicate =~ s/debian-security/debian/g;
my $extra = $base_sources . <<'SOURCES';

Types: deb
URIs: https://packages.example.invalid/debian
Suites: trixie
Components: main
SOURCES
for my $case ( [ 'a duplicated main archive', $duplicate ], [ 'an additional mutable source', $extra ], ) {
    my ( $description, $content ) = @$case;
    my $invalid = File::Temp->new;
    print {$invalid} $content;
    close $invalid or die "close invalid sources: $!";
    isnt system( $^X, 'xt/bin/base-apt-snapshot', "$invalid" ), 0, "$description is rejected";
    is Test::Mutation::Source::read_bytes("$invalid"), $content,   "$description leaves the source file unchanged";
}

done_testing;
