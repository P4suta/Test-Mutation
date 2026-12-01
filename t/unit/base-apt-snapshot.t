use v5.36;
use Test2::V0;
use File::Temp ();
use Test::Mutation::Source ();

my $sources = File::Temp->new;
print {$sources} <<'SOURCES';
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
close $sources or die "close sources: $!";

is system( $^X, 'xt/bin/base-apt-snapshot', "$sources" ), 0,
  'the base image snapshot becomes the package source';
my $expected = <<'SOURCES';
Types: deb
URIs: http://snapshot.debian.org/archive/debian/20261104T212339Z
Check-Valid-Until: no
Suites: trixie trixie-updates
Components: main

Types: deb
URIs: http://snapshot.debian.org/archive/debian-security/20261104T212339Z
Check-Valid-Until: no
Suites: trixie-security
Components: main
SOURCES
is Test::Mutation::Source::read_bytes("$sources"), $expected,
  'both package archives use the immutable snapshot and ignore expired metadata';

done_testing;
