use v5.36;
use Test2::V0;
use lib 't/lib';
use Capability;
use Config     qw(%Config);
use Cwd        ();
use Encode     ();
use File::Temp ();
use POSIX      ();
use Test::Mutation::Pool;
use Test::Mutation::Tree;
use Test::Mutation::Types qw(PosixChildPid);
use Test::Mutation::Workspace;
use Test::Mutation::Workspace::Processes;

my $project = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
my $parent  = Cwd::abs_path( File::Temp::tempdir( CLEANUP => 1 ) );
local $ENV{TMPDIR} = $parent;
my $first = Test::Mutation::Workspace::acquire($project);
my $held  = $first->directory;
like $held, qr{\A\Q$parent\E/mutation-[[:alnum:]]{6}\z}, 'the private workspace uses the selected temporary parent';
ok -f "$held/owner", 'the workspace contains its lock';
ok -d "$held/$_",    "$_ is inside the workspace" for qw(tree slot work);
my $other = Test::Mutation::Workspace::acquire($project);
isnt $other->directory, $held, 'two simultaneous runs have separate directories';
ok -d $held, 'reclamation respects a live lock';

subtest 'a new interpreter respects the live workspace of its parent' => sub {
    my $code = <<'PERL';
use Test::Mutation::Workspace;
my ($project, $held) = @ARGV;
my $peer = Test::Mutation::Workspace::acquire($project);
exit 1 unless -f "$held/owner" && $peer->directory ne $held;
exit 2 unless $peer->release(0) && !-e $peer->directory;
PERL
    local $ENV{PERL5LIB} = join $Config{path_sep}, grep { !ref } @INC;
    my $peer = Test::Mutation::Pool::capture( [ $^X, '-e', $code, $project, $held ], Cwd::getcwd() );
    is [ $peer->@{qw(exit signal)} ], [ 0, 0 ], 'the child can release only its own workspace' or diag $peer->{errors};
};

subtest 'POSIX defers workspace reclamation until an escaped child releases its inherited lease' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'Windows supervises child processes with Job Objects' )
      or return;
    my $workspace = Test::Mutation::Workspace::acquire($project);
    my $directory = $workspace->directory;
    my $lease     = Test::Mutation::Workspace::Processes::inherit("$directory/processes");
    pipe my $ready, my $started or die "pipe: $!";
    pipe my $until, my $finish  or die "pipe: $!";
    my $worker = fork;
    die "fork: $!" unless defined $worker;

    if ( !$worker ) {
        close $ready  or POSIX::_exit(1);
        close $finish or POSIX::_exit(1);
        open STDIN,  '<&', $until   or POSIX::_exit(1);
        open STDOUT, '>&', $started or POSIX::_exit(1);
        setpgrp 0, 0 or POSIX::_exit(1);
        my $command = <<'PERL';
alarm 30;
syswrite STDOUT, 'R' or exit 1;
my $count = sysread STDIN, my $message, 1;
exit 1 if !defined $count || $count != 0;
exit 0;
PERL
        exec {$^X} $^X, '-e', $command or POSIX::_exit(1);
    }
    $worker = PosixChildPid->assert_return($worker);
    close $started or die "close ready pipe: $!";
    close $until   or die "close finish pipe: $!";
    close $lease   or die "close parent lease: $!";
    is sysread( $ready, my $byte, 1 ), 1, 'the independent Perl process started with its inherited descriptor';
    close $ready or die "close ready pipe: $!";
    ok !$workspace->release(0), 'the escaped child keeps the workspace alive';
    undef $workspace;
    my $peer = Test::Mutation::Workspace::acquire($project);
    ok -f "$directory/owner", 'a later measurement preserves the abandoned workspace while the lease is held';
    ok $peer->release(0),     'the later measurement can release its own workspace';
    close $finish or die "release child: $!";
    my $ended  = waitpid $worker, 0;
    my $status = $?;
    is $ended,  $worker, 'the parent reaps the child after releasing its pipe';
    is $status, 0,       'the escaped child exits normally';
    my $next = Test::Mutation::Workspace::acquire($project);
    ok !-e $directory,    'the next measurement reclaims the abandoned workspace after the lease closes';
    ok $next->release(0), 'the last measurement releases its own workspace';
};

subtest 'a forked child cannot release its parent workspace' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'Windows supervises child processes with Job Objects' )
      or return;
    my $pid = fork;
    die "fork: $!" if !defined $pid;
    if ( !$pid ) {
        POSIX::_exit( $first->release(0) ? 1 : 0 );
    }
    my $waited = waitpid PosixChildPid->assert_return($pid), 0;
    my $status = $?;
    is $waited, $pid, 'the parent reaps the child that attempted the release';
    is $status, 0,    'a forked child receives a refusal when releasing its parent workspace';
};

subtest 'workspace cleanup requires the lease file created with its owner marker' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'POSIX workspaces identify the inherited file lease' )
      or return;
    my $outside = File::Temp->new( DIR => $parent );
    for my $entry (qw(missing regular link dangling)) {
        my $workspace = Test::Mutation::Workspace::acquire($project);
        my $directory = $workspace->directory;
        my $path      = "$directory/processes";
        my $lease     = Test::Mutation::Workspace::Processes::inherit($path);
        rename $path, "$directory/original" or die "move the lease: $!";
        if ( $entry eq 'regular' ) {
            open my $replacement, '>', $path or die "make the replacement: $!";
            close $replacement or die "close the replacement: $!";
        }
        symlink $outside->filename,  $path or die "link the replacement: $!"   if $entry eq 'link';
        symlink "$directory/absent", $path or die "link the absent target: $!" if $entry eq 'dangling';
        ok !$workspace->release(0), "the live workspace rejects a $entry lease entry";
        undef $workspace;
        my $peer = Test::Mutation::Workspace::acquire($project);
        ok -f "$directory/owner", "the next measurement preserves a $entry lease entry";
        close $lease or die "release original lease: $!";
        ok $peer->release(0), 'the peer releases its own workspace';
        next unless -d $directory;
        unlink $path or die "remove the substitute: $!" if $entry ne 'missing';
        rename "$directory/original", $path or die "restore the lease: $!";
        my $after = Test::Mutation::Workspace::acquire($project);
        ok !-e $directory,     'restoring the original unlocked lease permits reclamation';
        ok $after->release(0), 'the last measurement completes';
    }
    ok -f $outside->filename, 'the external symlink target remains intact';
};

subtest 'a POSIX owner marker without a lease identity keeps its workspace' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'POSIX workspaces identify the inherited file lease' )
      or return;
    my $workspace = Test::Mutation::Workspace::acquire($project);
    my $directory = $workspace->directory;
    undef $workspace;
    open my $marker, '>', "$directory/owner" or die "open marker: $!";
    print {$marker} "Test::Mutation workspace\n" or die "write old marker: $!";
    close $marker                                or die "close marker: $!";
    my $peer = Test::Mutation::Workspace::acquire($project);
    ok -f "$directory/owner", 'the original marker format supplies no proof of lease identity';
    ok $peer->release(0),     'the peer completes';
};
ok -d $held,           'a child cannot release the workspace of its parent';
ok $first->release(0), 'the acquiring process releases its workspace';
ok !-e $held,          'success removes the directory';
ok $first->release(0), 'the completed release can be retried';

my $kept = $other->directory;
ok $other->release(1), 'an explicit request retains a finished run';
my $stale     = Test::Mutation::Workspace::acquire($project);
my $abandoned = $stale->directory;
undef $stale;
my $unrelated = Test::Mutation::Tree::temporary( $parent, 'mutation-' );
open my $ordinary, '>', "$unrelated/owner" or die $!;
print {$ordinary} "unrelated application\n" or die $!;
close $ordinary                             or die $!;
my $next = Test::Mutation::Workspace::acquire($project);
ok !-e $abandoned,        'a later run removes an abandoned workspace';
ok -d $kept,              'a kept workspace survives a later start';
ok -f "$unrelated/owner", 'another application can use the same directory prefix safely';
$next->release(0);

subtest 'an incomplete release preserves the requested recovery tree across the next measurement' => sub {
    my $workspace = Test::Mutation::Workspace::acquire($project);
    my $directory = $workspace->directory;
    open my $backup, '>', "$directory/tree/original" or die "open backup: $!";
    print {$backup} "original\n" or die "write backup: $!";
    close $backup                or die "close backup: $!";
    {
        no warnings 'redefine';
        local *Test::Mutation::Workspace::Processes::finish = sub { return 0 };
        ok !$workspace->release(1), 'a live descendant leaves process cleanup incomplete';
        ok -f "$directory/kept",    'the backup is retained as soon as recovery is requested';
        ok !$workspace->release(1), 'a retry while the descendant lives still reports incomplete cleanup';
    }
    undef $workspace;
    my $later = Test::Mutation::Workspace::acquire($project);
    ok -f "$directory/tree/original", 'a subsequent run cannot reclaim a backup marked for recovery';
    ok $later->release(0),            'the following measurement releases its own workspace';
};

subtest 'Windows opens workspace markers with explicit handle ownership and sharing' => sub {
    my $marker = File::Temp->new;
    my ( @requests, @adoptions, @releases );
    my $failure = q{};
    local $^O = 'MSWin32';
    no warnings qw(once redefine);
    local $INC{'Win32API/File.pm'}                      = __FILE__;
    local *Win32API::File::GENERIC_READ                 = sub { 1 };
    local *Win32API::File::GENERIC_WRITE                = sub { 2 };
    local *Win32API::File::FILE_SHARE_READ              = sub { 4 };
    local *Win32API::File::FILE_SHARE_WRITE             = sub { 8 };
    local *Win32API::File::FILE_SHARE_DELETE            = sub { 16 };
    local *Win32API::File::FILE_FLAG_OPEN_REPARSE_POINT = sub { 32 };
    local *Win32API::File::CREATE_NEW                   = sub { 3 };
    local *Win32API::File::OPEN_EXISTING                = sub { 4 };
    local *Win32API::File::CreateFileW                  = sub (@arguments) {
        push @requests, \@arguments;
        return $failure eq 'open' ? 0 : 42;
    };
    local *Win32API::File::OsFHandleOpen = sub ( $file, $handle, $mode ) {
        push @adoptions, [ $handle, $mode ];
        return 0 if $failure eq 'adopt';
        return open $file, '<:raw', $marker->filename;
    };
    local *Win32API::File::CloseHandle = sub ($handle) { push @releases, $handle; return 1 };

    my $path = "C:/\x{6e2c}\x{5b9a}/owner";
    my $wide = Encode::encode( 'UTF-16LE', "$path\0" );
    my $open = Test::Mutation::Workspace->can('_owner_handle');
    for my $case ( [ 1, 3, 3, 'rwb' ], [ 0, 1, 4, 'rb' ] ) {
        my ( $create, $access, $mode, $perl_mode ) = @$case;
        my $file = $open->( $path, $create );
        ok defined fileno($file), 'the caller takes ownership of the resulting stream';
        is $requests[-1], [ $wide, $access, 28, [], $mode, 32, [] ],
          'the marker uses the correct access and share modes';
        is $adoptions[-1], [ 42, $perl_mode ], 'the Perl stream has the same access as the native handle';
    }
    is \@releases, [], 'adopted handles leave through their Perl streams';

    $failure = 'open';
    is $open->( $path, 0 ), undef, 'a failed open yields no owner';
    is scalar @adoptions,   2,     'a failed open supplies no handle to adopt';
    $failure = 'adopt';
    is $open->( $path, 1 ), undef, 'failed adoption yields no owner';
    is \@releases,          [42],  'the unadopted handle is released exactly once';
};

local $ENV{TMPDIR} = $project;
my $outside = Test::Mutation::Workspace::acquire($project);
unlike $outside->directory, qr{\A\Q$project\E(?:/|\z)}, 'a temporary parent inside the checkout falls back outside';
$outside->release(0);

subtest 'a temporary directory alias into the checkout is refused' => sub {
    my $inside = "$project/temporary";
    mkdir $inside or die "create $inside: $!";
    my $alias = "$parent/linked-temporary";
    Capability::has( 'directory-symlinks', symlink( $inside, $alias ), 'the account cannot create a directory link' )
      or return;
    local @ENV{qw(TMPDIR TMP TEMP)} = ($alias) x 3;
    my $workspace = Test::Mutation::Workspace::acquire($project);
    my $physical  = Test::Mutation::Tree::physical( $workspace->directory );
    ok !Test::Mutation::Tree::contains( $project, $physical ), 'the run uses a physical directory outside the checkout';
    ok $workspace->release(0),                                 'the acquired workspace can be released';
};

done_testing;
