use v5.36;
use Test2::V0;
use Config                qw(%Config);
use Cwd                   ();
use Errno                 ();
use File::Basename        ();
use File::Copy            ();
use File::Spec            ();
use File::Temp            ();
use Test::Mutation::Types qw(PosixChildPid);
our $faults;    ## no critic (Variables::ProhibitPackageVars)

sub _sysread : prototype(*\$;$) {    ## no critic (Subroutines::RequireArgUnpacking)
                                     # The prototype passes the destination buffer by reference.
    my $fd = $faults && caller eq 'Test::Mutation::Pool' && $faults->{pipe} ? fileno $_[0] : undef;
    die "Git did not finish reading its pipes\n" if defined $fd && ++$faults->{reads} > 1000;
    my $error = defined $fd ? shift $faults->{read_errors}->@* : undef;
    my $count;
    if ($error) {
        $! = $error;                 ## no critic (Variables::RequireLocalizedPunctuationVars)
    }
    else {
        $count = @_ == 4 ? CORE::sysread( $_[0], ${ $_[1] }, $_[2], $_[3] ) : CORE::sysread( $_[0], ${ $_[1] }, $_[2] );
    }
    $! = Errno::EINTR() if defined $fd && defined $count && $faults->{stale_errno};    ## no critic (Variables::RequireLocalizedPunctuationVars)
    return $count;
}

sub _record_wait ( $target, $event ) {
    my $line = "$target $event\n";
    syswrite( $faults->{events}, $line ) == length $line or die "record process wait: $!";
    return;
}

sub _waitpid : prototype($$) ( $pid, $flags ) {
    return CORE::waitpid( $pid, $flags ) unless $faults && caller eq 'Test::Mutation::Pool::Posix';
    $pid = PosixChildPid->assert_return($pid);
    die "Git waited after reaping its child\n" if ++$faults->{waits} > 200;
    my $target = $$ == $faults->{driver} ? 'supervisor' : getpgrp() == $$ ? 'command' : 'session';
    if ( my $error = shift $faults->{"${target}_errors"}->@* ) {
        _record_wait( $target, 'fault' );
        if ( $error != Errno::ECHILD() ) {
            $! = $error;    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return -1;
        }
        CORE::waitpid( $pid, 0 ) == $pid or die "reap the fixture $target: $!";
        _record_wait( $target, 'reaped' );
    }
    my $waited = CORE::waitpid( $pid, $flags );
    _record_wait( $target, 'reaped' ) if $waited == $pid;
    $! = Errno::EINTR()               if $waited >= 0 && $faults->{stale_errno};    ## no critic (Variables::RequireLocalizedPunctuationVars)
    return $waited;
}

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::sysread = \&_sysread;
    *CORE::GLOBAL::waitpid = \&_waitpid;
}

use lib 't/contract/lib', 't/e2e/lib', 't/lib';
use PhysicalPath;
use Capability;
use Fixture qw(write_file);
use Raised;
use World;
use Test::Mutation::Git;
use Test::Mutation::Settings;
use Test::Mutation::Select;

my $project = PhysicalPath::temporary();
write_file( "$project/lib/Addition.pm", 'package Addition; sub sum { $_[0] + $_[1] } 1;' );
my $output = "$project/reports";
mkdir $output or die $!;

sub config (%settings) {
    return Test::Mutation::Settings::of_call( { root => $project, report_dir => 'reports', %settings } );
}

sub checked ( $config, $summary = undef ) {
    my $dirname = \&File::Basename::dirname;
    no warnings 'redefine';
    local *File::Basename::dirname = sub ($path) {
        my $parent = $dirname->($path);
        die "the report directory search continued past its root\n" if $parent eq $path;
        return $parent;
    };
    return Test::Mutation::Select::outputs( $config, $summary );
}

sub refused ($code) {
    my $error = Raised::error($code);
    return ref $error ? $error->[1] : $error;
}

sub version_program ($root) {
    if ( $^O eq 'MSWin32' ) {
        require ExtUtils::CBuilder;

        # The Windows linker of ExtUtils::CBuilder deletes each apostrophe from its paths, so the build names its files inside the root.
        my $source   = File::Spec->rel2abs('t/contract/fixtures/interpreter-version.c');
        my $previous = Cwd::getcwd();
        chdir $root or die "enter $root: $!";
        my $builder = ExtUtils::CBuilder->new( quiet => 1 );
        my $object  = $builder->compile( source => $source, object_file => "probe$Config{obj_ext}" );
        $builder->link_executable( objects => $object, exe_file => 'program.exe' );
        chdir $previous or die "return to $previous: $!";
        return "$root/program.exe";
    }
    my $path = write_file( "$root/program", "#!$^X\n" . <<'PROGRAM' );
print $ENV{TEST_MUTATION_PROBE_VERSION};
print STDERR $ENV{TEST_MUTATION_PROBE_DIAGNOSTIC};
exit $ENV{TEST_MUTATION_PROBE_EXIT};
PROGRAM
    chmod 0700, $path or die $!;
    return $path;
}

subtest 'a child that cannot execute the interpreter terminates at the version probe' => sub {
    my $result = Test::Mutation::Pool::capture( [ "$project/missing-version-probe", '-e', 'print $]' ], $project );
    is [ $result->@{qw(exit signal)} ], [ 127, 0 ], 'the process supervisor reports the failed exec';
    like $result->{errors}, qr/missing-version-probe/, 'the launch error identifies the missing program';
};

subtest 'the usable report destinations are checked before a test starts' => sub {
    my $json    = config( format => ['json'] );
    my $html    = config( format => ['html'] );
    my $summary = config( format => [], github => 1 );
    mkdir "$output/mutation.json" or die $!;
    is refused( sub { checked($json) } ), 'file-unwritable', 'a directory cannot be a JSON report';
    is checked($html),                    undef,             'a format that was left out needs no usable destination';
    rmdir "$output/mutation.json" or die $!;
    symlink 'missing', "$output/mutation.html" or die $!;
    is refused( sub { checked($html) } ), 'file-unwritable', 'a dangling link cannot receive an HTML report';
    is checked($json),                    undef,             'the usable JSON destination remains independent';
    unlink "$output/mutation.html" or die $!;
    is refused( sub { checked( $summary, 'lib/Addition.pm/summary' ) } ), 'file-unwritable',
      'a regular file cannot be the parent of a job summary';
    is checked( $summary, 'reports/summary' ),            undef, 'a writable parent can receive a new summary';
    is refused( sub { checked( $summary, 'reports' ) } ), 'file-unwritable', 'a job summary must be a file';
    is checked( config( format => ['terminal'], github => 0 ), 'lib/Addition.pm/summary' ), undef,
      'a disabled job summary leaves its destination alone';
    is checked( $summary, undef ), undef, 'the job can run without a summary destination';
    is checked( $summary, q{} ),   undef, 'an empty destination leaves the job summary unwritten';
    symlink 'reports', "$project/valid" or die $!;
    is checked( config( format => ['json'], report_dir => 'valid/nested' ) ), undef,
      'an existing directory link is usable';
    symlink 'missing', "$project/broken" or die $!;
    is refused( sub { checked( config( format => ['json'], report_dir => 'broken/nested' ) ) } ),
      'directory-uncreatable', 'a broken directory link stops the search for a parent';
    my $original = \&File::Basename::dirname;
    my $calls    = 0;
    {
        no warnings 'redefine';
        local *File::Basename::dirname = sub ($path) {
            die "no existing ancestor found\n" if ++$calls > 32;
            return $original->($path);
        };
        is checked( config( format => ['json'], report_dir => 'new/nested/reports' ) ), undef,
          'the search stops at an existing ancestor';
    }
    return if !Capability::has( 'unprivileged', $> != 0, 'the access checks need an unprivileged account' );
    for my $mode ( map { oct } qw(500 600) ) {
        chmod $mode, $output or die $!;
        is refused( sub { checked($json) } ), 'directory-uncreatable',               "a report parent with mode $mode";
        is refused( sub { checked( $summary, 'reports/new' ) } ), 'file-unwritable', "a summary parent with mode $mode";
        chmod 0700, $output or die $!;
    }
    my $path = write_file( "$output/mutation.json", "prior report\n" );
    chmod 0400, $path or die $!;
    is refused( sub { checked($json) } ), 'file-unwritable', 'a read-only report is left intact';
    chmod 0600, $path or die $!;
    is checked($json), undef, 'an existing writable report can be refreshed';
};

subtest 'the library resolves the actual root and checks the executable before acquiring resources' => sub {
    my $select = sub (%settings) { Test::Mutation::Select::resolve( config => config(%settings) ) };
    my $alias  = "$project/alias";
    symlink $project, $alias or die $!;
    is $select->( root => $alias )->project, $project, 'the selection identifies the physical directory';
    is refused( sub { $select->( root => "$project/absent" ) } ), 'directory-closed', 'a missing library root';
    my $path = version_program($project);
    local @ENV{qw(TEST_MUTATION_PROBE_VERSION TEST_MUTATION_PROBE_DIAGNOSTIC TEST_MUTATION_PROBE_EXIT)} =
      ( '5.040', q{}, 0 );
    is refused( sub { $select->( root => $path ) } ), 'directory-closed',
      'an executable file cannot be the project root';
    is refused( sub { $select->( perl => 'reports' ) } ), 'interpreter-invalid', 'the interpreter must be a program';
    my $selected = $select->( perl => './program' );
    is File::Spec->canonpath( $selected->perl ), File::Spec->canonpath($path),
      'the selected interpreter can be relative to the project';
    {
        no warnings 'redefine';
        local *Test::Mutation::Pool::capture = sub { die "the version probe could not start\n" };
        is refused( sub { $select->( perl => './program' ) } ), 'interpreter-invalid',
          'the interpreter must start under the process supervisor';
    }
    {
        no warnings 'redefine';
        local *Test::Mutation::Pool::capture = sub {
            return { exit => 0, signal => 15, output => '5.040', errors => q{} };
        };
        is refused( sub { $select->( perl => './program' ) } ), 'interpreter-invalid',
          'a signaled interpreter cannot supply its version';
    }
    local $ENV{TEST_MUTATION_PROBE_DIAGNOSTIC} = "version diagnostic\n";
    my $listing = Test::Mutation::Pool::capture(
        [ $^X, '-Ilib', '-Iblib/arch', 'bin/mutation', '-C', $project, 'list', '--perl', './program' ],
        Cwd::getcwd() );
    is [ $listing->@{qw(exit signal errors)} ], [ 0, 0, q{} ], 'a successful probe keeps its diagnostics private';
    ok $selected->DOES('Test::Mutation::Value'), 'the selection refuses unknown constructor arguments';
    local $ENV{TEST_MUTATION_PROBE_EXIT} = 1;
    is refused( sub { $select->( perl => './program' ) } ), 'interpreter-invalid',
      'a failed version probe cannot supply a version';
    local $ENV{TEST_MUTATION_PROBE_EXIT}    = 0;
    local $ENV{TEST_MUTATION_PROBE_VERSION} = '5.009';
    is refused( sub { $select->( perl => './program' ) } ), 'interpreter-invalid', 'the shim requires Perl 5.10';
    {
        my $name   = $^O eq 'MSWin32' ? 'candidate.exe' : 'candidate';
        my $hidden = write_file( "$project/first/candidate", "not executable\n" );
        my $usable = "$project/second/$name";
        mkdir "$project/second"            or die $!;
        File::Copy::copy( $path, $usable ) or die "copy test interpreter: $!";
        chmod 0600, $hidden or die $!;
        chmod 0700, $usable or die $!;
        local $ENV{PATH} = join $Config{path_sep}, "$project/first", "$project/second";
        local $ENV{TEST_MUTATION_PROBE_VERSION} = '5.040';
        is File::Spec->canonpath( $select->( perl => 'candidate' )->perl ), File::Spec->canonpath($usable),
          'PATH skips a nonexecutable file before an interpreter';
        unlink $hidden               or die $!;
        mkdir "$project/first/$name" or die $!;
        is File::Spec->canonpath( $select->( perl => 'candidate' )->perl ), File::Spec->canonpath($usable),
          'PATH skips a searchable directory before an interpreter';
    }
    local $ENV{TEST_MUTATION_PROBE_VERSION} = '6wrong';
    is refused( sub { $select->( perl => './program' ) } ), 'interpreter-invalid', 'the entire version must be numeric';
    local $ENV{TEST_MUTATION_PROBE_VERSION} = '5.010';
    is File::Spec->canonpath( $select->( perl => './program' )->perl ), File::Spec->canonpath($path),
      'the first supported interpreter is accepted';
    local $ENV{TEST_MUTATION_PROBE_VERSION} = q{};
    is refused( sub { $select->( perl => './program' ) } ), 'interpreter-invalid',
      'a successful silent probe gives no version';
    my $invalid = $^O eq 'MSWin32' ? 'invalid.exe' : 'invalid';
    write_file( "$project/$invalid", "#!/absent-interpreter-for-mutation\n" );
    chmod 0700, "$project/$invalid" or die $!;
    is refused( sub { $select->( perl => "./$invalid" ) } ), 'interpreter-invalid',
      'an executable that cannot start gives no version';
    File::Copy::copy( $path, "$project/inert.txt" ) or die "copy test interpreter: $!";
    chmod 0600, "$project/inert.txt" or die $!;
    local $ENV{TEST_MUTATION_PROBE_VERSION} = '5.040';
    is refused( sub { $select->( perl => './inert.txt' ) } ), 'interpreter-invalid',
      'a non-executable file cannot run tests';
    return if !Capability::has( 'unprivileged', $> != 0, 'the root search permission needs an unprivileged account' );
    chmod 0600, $output or die $!;
    is refused( sub { $select->( root => $output ) } ), 'directory-closed', 'the library root needs search permission';
    chmod 0700, $output or die $!;
};

subtest 'output validation belongs to measurement and merging' => sub {
    my @invalid = ( '--format', 'terminal', '--format', 'json', '--report-dir', 'lib/Addition.pm/reports' );
    my $run     = World::observe( [ 'run', 'lib/Addition.pm', @invalid ], cwd => $project );
    is [ $run->@{qw(exit stdout)} ], [ 5, q{} ], 'a path-based run rejects its outputs before writing';
    my $listing = World::observe( [ 'list', 'lib/Addition.pm', @invalid ], cwd => $project );
    is $listing->{exit}, 0, 'a listing needs no writable report destination';
    my $all    = Test::Mutation::Select::resolve( config => config() )->mutants;
    my ($id)   = map { $_->id } grep { $_->mutator eq 'arithmetic' } @$all;
    my $prefix = substr $id, 0, 3;
    is refused( sub { Test::Mutation::Select::resolve( config => config( mutant => [$prefix] ) ) } ),
      'mutant-unknown', 'three digits are too short to select a mutant for measurement';
    is Test::Mutation::Select::resolve( config => config( mutant => [ substr $id, 0, 4 ] ) )->mutants->[0]->id,
      $id, 'a unique four-digit measurement prefix is sufficient';
};

subtest 'Git keeps both streams separate and retries interrupted reads and waits' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the Unix pipe faults use POSIX process calls' ) or return;
    my $git = write_file( "$project/tools/git", "#!$^X\n" . <<'PROGRAM' );
use strict;
use warnings;
my $command = $ARGV[3];
print STDERR "a warning that belongs to standard error\n";
if ($command eq 'rev-parse') { print "abcdef\n" }
if ($command eq 'diff') { print "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-old\n+new\n" }
if ($command eq 'ls-files') { print 'lib/', ('nested/' x 60), "file-$_\0" for 1 .. 200 }
PROGRAM
    chmod 0700, $git or die $!;
    local $ENV{PATH} = join $Config{path_sep}, "$project/tools", File::Spec->path;
    my $run = sub (%fault) {
        my $events = File::Temp->new( DIR => $project );
        local $faults = {
            driver            => $$,
            events            => $events,
            read_errors       => [],
            command_errors    => [],
            session_errors    => [],
            supervisor_errors => [],
            %fault
        };
        local $SIG{ALRM} = sub { die "Git did not finish its fixture commands\n" };
        my $owner = \&Test::Mutation::Pool::_owner;    ## no critic (Variables::ProtectPrivateVars)
        no warnings 'redefine';
        local *Test::Mutation::Pool::_owner = sub (@args) {    ## no critic (Variables::ProtectPrivateVars)
            my @owner = $owner->(@args);
            $faults->{pipe} = @owner ? 1 : 0;
            return @owner;
        };

        # A writer that stays open after the child exits can prevent EOF.
        alarm 20;
        my $observed = eval { Test::Mutation::Git::changed( $project, 'HEAD' ) };
        my $error    = $@;
        alarm 0;
        die $error if !ref $error && $error =~ /Git (?:left|did not finish)/;
        seek $events, 0, 0 or die "read process events: $!";
        my @events = readline $events;
        chomp @events;

        if ($observed) {
            is [ sort grep { / reaped\z/ } @events ],
              [ ('command reaped') x 3, ('session reaped') x 3, ('supervisor reaped') x 3 ],
              'each Git process in the custody chain was reaped';
        }
        for my $target (qw(command supervisor)) {
            ok scalar grep( { $_ eq "$target fault" } @events ), "the wait fault reached the $target"
              if exists $fault{"${target}_errors"};
        }
        return $observed || $error;
    };
    for my $fault (
        {},
        { read_errors       => [ Errno::EINTR() ] },
        { command_errors    => [ Errno::EINTR() ] },
        { supervisor_errors => [ Errno::EINTR() ] },
        { stale_errno       => 1 }
      )
    {
        my $observed = $run->(%$fault);
        is ref $observed, 'HASH', 'a successful read completes after a signal';
        next unless ref $observed eq 'HASH';
        is scalar( keys %$observed ), 201,          'a multi-buffer listing and the changed file, without diagnostics';
        is $observed->{a},            [ [ 1, 1 ] ], 'the diff comes from the output stream';
        my $prefix = 'lib/' . ( 'nested/' x 60 );
        ok exists $observed->{"${prefix}file-1"} && exists $observed->{"${prefix}file-200"},
          'both ends of the listing survived';
    }
    my $lost_supervisor = $run->( supervisor_errors => [ Errno::ECHILD() ] );
    is ref $lost_supervisor, 'Test::Mutation::Error', 'an unavailable supervisor status cannot confirm exact custody';
    if ( ref $lost_supervisor eq 'Test::Mutation::Error' ) {
        is $lost_supervisor->id, 'git-failed', 'Git preserves the failed supervision boundary';
        like $lost_supervisor->message, qr/cannot wait for a process/, 'the diagnostic identifies the lost custody';
    }
    my $lost = $run->( command_errors => [ Errno::ECHILD() ] );
    is ref $lost, 'Test::Mutation::Error', 'an unavailable child status cannot indicate successful Git output';
    is $lost->id, 'git-failed', 'the diagnostic identifies the failed Git command'
      if ref $lost eq 'Test::Mutation::Error';
    my $error = $run->( read_errors => [ Errno::EIO() ] );
    is ref $error, 'Test::Mutation::Error', 'a permanent read failure stops revision resolution';
    is $error->id, 'git-failed', 'the operating failure is reported by Git' if ref $error eq 'Test::Mutation::Error';
};

done_testing;
