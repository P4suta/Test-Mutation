package Capability;
use v5.36;
use File::Temp ();
use Test2::API qw(context);

my %KNOWN = map { $_ => 1 } qw(
  git class second-perl processor-count unprivileged toolchain
  windows-native darwin posix-processes linux-subreaper perl-threads utf8-code-page directory-symlinks
  unix-domain-sockets file-symlinks sa-nocldwait posix-directory-locks private-pid-namespace
);

sub directory_symlinks () {
    my $scratch = File::Temp->newdir;
    my $target  = "$scratch/directory";
    mkdir $target or die "create link probe target: $!";
    return eval { symlink $target, "$scratch/alias" } ? 1 : 0;
}

sub file_symlinks () {
    my $scratch = File::Temp->newdir;
    my $target  = File::Temp->new( DIR => "$scratch" );
    return eval { symlink $target->filename, "$scratch/alias" } ? 1 : 0;
}

sub has_file_symlinks () {
    return has( 'file-symlinks', file_symlinks(), 'the account cannot create a file symbolic link' );
}

sub has_directory_symlinks () {
    return has( 'directory-symlinks', directory_symlinks(), 'the account cannot create a directory symbolic link' );
}

sub decision ( $name, $present, $required ) {
    die "no capability is named $name\n" if !$KNOWN{$name};
    my @required = grep { length } map { s/\A\s+|\s+\z//gr } split /,/, $required;
    my @unknown  = grep { !$KNOWN{$_} } @required;
    die 'TEST_MUTATION_REQUIRE names no capability: ' . join( ', ', @unknown ) . "\n" if @unknown;
    return 'run'                                                                      if $present;
    return ( grep { $_ eq $name } @required ) ? 'fail' : 'skip';
}

# A job that lists a capability in TEST_MUTATION_REQUIRE gets a failure where another machine gets a skip.
sub _decided ( $name, $present, $reason ) {
    my $required = defined $ENV{TEST_MUTATION_REQUIRE} ? $ENV{TEST_MUTATION_REQUIRE} : q{};
    my $decision = decision( $name, $present ? 1 : 0, $required );
    die "TEST_MUTATION_REQUIRE lists $name, and $reason\n" if $decision eq 'fail';
    return $decision;
}

# The whole test file needs the capability.
sub need ( $name, $present, $reason ) {
    return if _decided( $name, $present, $reason ) eq 'run';
    my $context = context();
    $context->plan( 0, SKIP => $reason );
    $context->release;
    return;
}

# One case of a test needs the capability, and the answer tells whether to run it.
sub has ( $name, $present, $reason ) {
    return 1 if _decided( $name, $present, $reason ) eq 'run';
    my $context = context();
    $context->skip( "a case that needs $name", $reason );
    $context->release;
    return 0;
}

1;
