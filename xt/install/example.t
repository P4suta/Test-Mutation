use v5.36;
use Test2::V0;
use Config         qw(%Config);
use Cwd            ();
use File::Basename ();
use File::Path     ();
use File::Spec     ();
use File::Temp     ();
use IPC::Open3     ();
use JSON::PP       ();
use lib 't/lib';
use Gate;

sub read_text ($path) {
    open my $handle, '<:raw', $path or die "read $path: $!";
    local $/ = undef;
    my $text = readline $handle;
    close $handle or die "close $path: $!";
    return $text // q{};
}

sub embeds_perl_program ($path) {
    open my $handle, '<:raw', $path or return 0;
    while ( defined( my $line = readline $handle ) ) {
        return 1 if index( $line, '#!' ) == 0 && index( $line, 'perl' ) >= 0;
    }
    return 0;
}

sub first_installer ( $windows, @candidates ) {
    my ($installer) = grep { -f && ( $windows ? embeds_perl_program($_) : -x ) } @candidates;
    return $installer;
}

my $archive = $ENV{TEST_MUTATION_DISTRIBUTION};
my $mirror  = $ENV{TEST_MUTATION_CPAN_MIRROR} // 'https://cpan.metacpan.org';
unless ( defined $archive ) {
    my $meta = JSON::PP->new->decode( read_text('MYMETA.json') );
    $archive = "$meta->{name}-$meta->{version}.tar.gz";
}
bail_out("build the distribution archive $archive with mise run dist") unless -f $archive;
$archive = Cwd::abs_path($archive);
my $consumer  = Cwd::abs_path('xt/bin/check-installed-driver');
my $origins   = Cwd::abs_path('xt/install/module-paths.pl');
my $windows   = $^O eq 'MSWin32';
my $name      = $windows ? 'cpanm.bat' : 'cpanm';
my $installer = first_installer( $windows, map { File::Spec->catfile( $_, $name ) } File::Spec->path );
bail_out('cpanm is required to install the distribution') unless defined $installer;
$installer = Cwd::abs_path($installer);
note "installer: $installer";
my $scratch = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
subtest 'the installer search uses the platform file permissions' => sub {
    my $launcher = File::Temp->new( DIR => $scratch );
    print {$launcher} qq{\@perl -x -S "%~dp0cpanm" %*\r\n};
    $launcher->flush;
    my $shell = File::Temp->new( DIR => $scratch );
    print {$shell} qq{#!/bin/sh\r\nexec cpanm "\$\@"\r\n};
    $shell->flush;
    my $file = File::Temp->new( DIR => $scratch );
    print {$file} qq{\@rem = '--*-Perl-*--\r\n\@perl -x -S %0 %*\r\n\@rem ';\r\n#!perl\r\nexit;\r\n};
    $file->flush;
    is first_installer( 1, $scratch, $launcher->filename, $shell->filename, $file->filename ), $file->filename,
      'a Windows batch installer must be a regular file that embeds the Perl program';
    is first_installer( 0, $file->filename, $^X ), $^X, 'Unix skips a non-executable file earlier in the search'
      unless $windows;
};
my $prefix  = "$scratch/install";
my $project = "$scratch/project";
File::Path::make_path( $project, "$scratch/home", "$scratch/tmp" );
my $bin         = File::Basename::dirname( Cwd::abs_path($^X) );
my @tools       = $windows ? File::Spec->path : qw(/usr/bin /bin /usr/sbin /sbin);
my %environment = (
    PATH            => join( $Config{path_sep}, "$prefix/bin", $bin, @tools ),
    HOME            => "$scratch/home",
    PERL5LIB        => "$prefix/lib/perl5",
    PERL_CPANM_HOME => "$scratch/cpanm",
    TMPDIR          => "$scratch/tmp",
    LC_ALL          => 'C',
);

if ($windows) {
    @environment{qw(USERPROFILE TEMP TMP)} = ( "$scratch/home", "$scratch/tmp", "$scratch/tmp" );
    $environment{$_} = $ENV{$_} for grep { defined $ENV{$_} } qw(SystemRoot SystemDrive WINDIR ComSpec PATHEXT OS);
}

sub run_in_project (@command) {
    local %ENV = %environment;
    open my $log, '>:raw', "$scratch/command.log" or die "open command.log: $!";
    my $output = '>&' . fileno $log;
    open my $input, '<', File::Spec->devnull or die "open null input: $!";
    my $source = '<&' . fileno $input;
    my $where  = Cwd::getcwd();
    chdir $project or die "enter $project: $!";
    my $pid = IPC::Open3::open3( $source, $output, $output, @command );
    chdir $where               or die "return to $where: $!";
    close $input               or die "close command input: $!";
    waitpid( $pid, 0 ) == $pid or die "wait for the installed command: $!";
    my $status = $?;
    close $log or die "close command.log: $!";
    die "command ended on signal " . ( $status & 127 ) if $status & 127;
    return $status >> 8;
}

my $effective_home = q{my $home = $ENV{HOME} // (getpwuid $<)[7]; print $home if -c STDIN && -d $home && -w _};
my $home_status    = run_in_project( $^X, '-e', $effective_home );
is [ $home_status, read_text("$scratch/command.log") ], [ 0, "$scratch/home" ],
  'the installer receives null input and a private home directory'
  or bail_out('the installer input or home directory is not isolated');
my @extract   = $windows ? ('-x') : ();
my $installed = run_in_project( $^X, @extract, $installer, '--notest', '--from', $mirror, '-L', $prefix, $archive );
if ($installed) {
    diag read_text("$scratch/command.log");
    if ( -f "$scratch/cpanm/build.log" ) {
        my @lines = split /\n/, read_text("$scratch/cpanm/build.log");
        diag join "\n", @lines[ ( @lines > 80 ? @lines - 80 : 0 ) .. $#lines ];
    }
    bail_out("the clean installation exited with $installed");
}
is run_in_project( $^X, $origins ), 0, 'the installed driver loads its JSON and database modules'
  or diag read_text("$scratch/command.log");
my @origins = map { Cwd::abs_path($_) } split /\r?\n/, read_text("$scratch/command.log");
is scalar @origins, 4, 'each required module reports its path';
like $_, qr{\A\Q$prefix/\E}, 'the temporary installation supplies the module' for @origins;

is run_in_project( $^X, $consumer, $prefix ), 0, 'the installed command and API find and confirm a repaired test gap'
  or diag read_text("$scratch/command.log");

subtest 'the installation probe rejects a prefix without the driver' => sub {
    my $empty = "$scratch/empty";
    File::Path::make_path($empty);
    isnt run_in_project( $^X, $consumer, $empty ), 0, 'a driver from another directory cannot pass the probe';
    like read_text("$scratch/command.log"), qr/unexpected driver/, 'the probe reports the mismatched driver path';
};

Gate::checked(
    'modules loaded from the installation',
    scalar grep( { index( $_, "$prefix/" ) == 0 } @origins ),
    at_least => 3
);
done_testing;
