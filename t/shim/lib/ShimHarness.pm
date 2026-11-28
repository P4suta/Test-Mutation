package ShimHarness;
use strict;
use warnings;
use Config     qw(%Config);
use Cwd        ();
use File::Path ();
use File::Temp ();
use Exporter 'import';

our @EXPORT_OK = qw(project write_file write_spec run_perl run_bare run_command need records all_records lib_dir);

# t/lib/Capability.pm lists the same names for the tests of the driver.
my %CAPABILITY = map { $_ => 1 } qw(toolchain);

sub lib_dir { return Cwd::abs_path('lib') }

sub capabilities {
    my @names = sort keys %CAPABILITY;
    return @names;
}

# A test that needs a tool of the platform leaves the run where the tool is missing.
# A job that lists the capability in TEST_MUTATION_REQUIRE gets a failure instead, so no test goes missing unnoticed.
sub need {
    my ( $name, $present, $reason ) = @_;
    die "no capability is named $name\n" if !$CAPABILITY{$name};
    return 1                             if $present;
    my $required = defined $ENV{TEST_MUTATION_REQUIRE} ? $ENV{TEST_MUTATION_REQUIRE} : q{};
    die "TEST_MUTATION_REQUIRE lists $name, and $reason\n" if grep { /\A\s*\Q$name\E\s*\z/ } split /,/, $required;
    require Test::More;
    Test::More::plan( skip_all => $reason );
    return 0;
}

sub project {
    my $root = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
    File::Path::mkpath("$root/records");
    return $root;
}

sub write_file {
    my ( $path, $content ) = @_;
    my ($dir) = $path =~ m{\A(.*)/[^/]+\z};
    File::Path::mkpath($dir) if defined $dir && !-d $dir;
    open my $handle, '>', $path or die "write $path: $!";
    binmode $handle;
    print {$handle} $content or die "print $path: $!";
    close $handle            or die "close $path: $!";
    return $path;
}

sub write_spec {
    my ( $path, %spec ) = @_;
    my @lines = ( "trace\t" . ( $spec{trace} ? 1 : 0 ) );
    push @lines, join "\t", 'target', @{$_} for @{ $spec{targets} };
    return write_file( $path, join q{}, map { "$_\n" } @lines );
}

sub run_perl {
    my (%run) = @_;
    my %extra = %{ $run{env} || {} };
    $extra{PERL5OPT} = join q{ }, grep { defined && length } $ENV{PERL5OPT}, $extra{PERL5OPT};
    $extra{PERL5LIB} = join $Config{path_sep}, grep { defined && length } $extra{PERL5LIB}, $ENV{PERL5LIB};
    my %given  = ( %ENV, %extra, OUTER_HOOKS => scalar grep { ref } @INC );
    my $result = _run( $run{root}, $run{root}, \%given, [ $^X, _outer_switches(), @{ $run{args} } ] );
    delete $result->{signal};
    return $result;
}

# The variables that give an interpreter modules, library directories, handle layers, or a debugger.
my @INTERPRETER_SETTINGS = qw(PERL5OPT PERL5LIB PERLLIB PERL_UNICODE PERLIO PERL5DB);

# An experiment observes the interpreter itself, so its command gets no setting of the interpreter from the environment.
# An outer shim would own the debugger hook and the flags that such a probe reads.
sub run_command {
    my (%run) = @_;
    my %given = $run{clear} ? () : %ENV;
    delete @given{@INTERPRETER_SETTINGS};
    %given = ( %given, %{ $run{env} || {} } );
    delete @given{ grep { !defined $given{$_} } keys %given };
    my $cwd = defined $run{cwd} ? $run{cwd} : $run{root};
    return _run( $run{root}, $cwd, \%given, $run{command} );
}

sub _run {
    my ( $root, $cwd, $environment, $command ) = @_;
    my $out = "$root/stdout.txt";
    my $err = "$root/stderr.txt";
    my $status =
      $^O eq 'MSWin32'
      ? _run_windows( $cwd, $environment, $command, $out, $err )
      : _run_posix( $cwd, $environment, $command, $out, $err );
    return { status => $status >> 8, signal => $status & 127, stdout => _slurp($out), stderr => _slurp($err) };
}

sub _run_posix {
    my ( $cwd, $environment, $command, $out, $err ) = @_;
    my $pid = fork;
    die "fork: $!" unless defined $pid;
    if ( !$pid ) {
        chdir $cwd or die "chdir $cwd: $!";
        %ENV = %{$environment};    ## no critic (Variables::RequireLocalizedPunctuationVars)
        open STDOUT, '>', $out or die "stdout: $!";
        open STDERR, '>', $err or die "stderr: $!";
        {
            # The message below names the command that cannot start, once.
            no warnings 'exec';
            exec { $command->[0] } @{$command};
        }
        print {*STDERR} "exec $command->[0]: $!\n" or 1;
        require POSIX;
        POSIX::_exit(127);
    }
    waitpid( $pid, 0 ) == $pid or die "wait for $command->[0]: $!";
    return $?;
}

sub _run_windows {
    my ( $cwd, $environment, $command, $out, $err ) = @_;
    require IPC::Open3;
    open my $stdout, '>', $out or die "stdout: $!";
    open my $stderr, '>', $err or die "stderr: $!";
    my $here = Cwd::getcwd();
    chdir $cwd or die "chdir $cwd: $!";
    my ( $pid, $input, $reason );
    {
        local %ENV = %{$environment};
        $pid    = eval { IPC::Open3::open3( $input, '>&' . fileno($stdout), '>&' . fileno($stderr), @{$command} ) };
        $reason = "$!";
    }
    chdir $here or die "chdir $here: $!";
    if ( !defined $pid || $pid <= 1 ) {
        print {$stderr} "exec $command->[0]: $reason\n" or die "write $err: $!";
        return 127 << 8;
    }
    close $input               or die "close stdin: $!";
    waitpid( $pid, 0 ) == $pid or die "wait for $command->[0]: $!";
    return $?;
}

sub run_bare {
    my (%run) = @_;
    return run_command( %run, command => [ $^X, @{ $run{args} } ] );
}

sub all_records {
    my ($root) = @_;
    my @lines;
    for my $file ( sort glob "$root/records/*.rec" ) {
        push @lines, grep { length } split /\n/, _slurp($file);
    }
    return [ map { [ split /\t/, $_, -1 ] } @lines ];
}

# Perl loads command-line modules before the ones in PERL5OPT.
# An outer run must load its shim first, so its switches go to the front of the command line.
sub _outer_switches {
    return if !defined $ENV{TEST_MUTATION_GENERATION};
    my @directories = grep { length } split /\Q$Config{path_sep}\E/, defined $ENV{PERL5LIB} ? $ENV{PERL5LIB} : q{};
    my @modules     = grep { length } split q{ },                    defined $ENV{PERL5OPT} ? $ENV{PERL5OPT} : q{};
    return ( ( map { "-I$_" } @directories ), @modules );
}

sub records {
    my ($root) = @_;
    return [ grep { $_->[0] ne 'begin' } @{ all_records($root) } ];
}

sub _slurp {
    my ($path) = @_;
    open my $handle, '<', $path or return q{};
    local $/ = undef;
    my $content = <$handle>;
    close $handle or die "close $path: $!";
    return defined $content ? $content : q{};
}

1;
